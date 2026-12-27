// SPDX-License-Identifier: BSD-2-Clause-Patent
// macOS: the board's network interface en0, an IOEthernetController of the original IONetworkingFamily
// (compiled against IONetworkingFamily-188 + macOS SDK headers; the build checks both vtables against
// scripts/net-ether-<build>.json).
//
// Why macOS needs en0 before Wi-Fi is up: IOTimeSyncFamily (IOTimeSyncClockManager) creates the system
// TimeSync clock identifier from the MAC address of an IOEthernetInterface or IO80211Interface. Without
// one, IOTimeSyncClockManager::start hits Assert: orderedLookup->getCount() > 0, clocksyncd never gets
// a clock, and WindowServer (QuartzCore's TimeSync clock) waits on clocksyncd forever after evOpen.
//
// Derived from UniXNU-sheng/package/ShengEthernet.cpp; self-contained with zero weak_import symbols so
// XnuPrelink emits no chained-fixup imports.
#include <IOKit/IOLib.h>
#include <IOKit/IODeviceTreeSupport.h>
#include <libkern/c++/OSMetaClass.h>
#include <libkern/OSKextLib.h>
#include <pexpert/pexpert.h>
#include <kern/thread.h>
#include <sys/errno.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-anon-enum-enum-conversion"
#define __PRIVATE_SPI__   // shipped family uses IONetworkController reserved slots 2-5
#include <IOKit/network/IOEthernetController.h>
#include <IOKit/network/IOEthernetInterface.h>
#include <IOKit/network/IONetworkMedium.h>
#include <IOKit/network/IONetworkData.h>
#include <IOKit/network/IONetworkStats.h>
#include <IOKit/network/IOOutputQueue.h>
#pragma clang diagnostic pop

static_assert(sizeof(IOEthernetController) == WUJI_ETHERNET_CONTROLLER_SIZE,
    "IOEthernetController size mismatch vs net-ether fixture");
static_assert(sizeof(IOEthernetInterface) == WUJI_ETHERNET_INTERFACE_SIZE,
    "IOEthernetInterface size mismatch vs net-ether fixture");

extern kmod_info_t g_kernel_kmod_info;
extern "C" void wuji_ethernet_static_init(void) __asm__("__GLOBAL__sub_I_wuji_ethernet.cpp");
extern "C" volatile int wuji_ethernet_state = 0;
extern "C" errno_t ifnet_set_link_quality(ifnet_t interface, int quality);

namespace {

// FNV-1a of /chosen/unique-chip-id (locally administered, unicast).
// Falls back deterministically to 02:57:55:4a:49:01 ("WUJI") if absent or zero.
void radioAddress(uint8_t m[6])
{
	static const uint8_t kFallback[6] = { 0x02, 0x57, 0x55, 0x4a, 0x49, 0x01 };
	IORegistryEntry *chosen = IORegistryEntry::fromPath("/chosen", gIODTPlane);
	OSData *id = chosen ? OSDynamicCast(OSData, chosen->getProperty("unique-chip-id")) : nullptr;
	uint64_t seed = 0;
	if (id && id->getLength() >= sizeof(seed)) {
		memcpy(&seed, id->getBytesNoCopy(), sizeof(seed));
	}
	OSSafeReleaseNULL(chosen);
	if (!seed) {
		memcpy(m, kFallback, sizeof(kFallback));
		return;
	}
	uint64_t h = 0xcbf29ce484222325ull;
	for (unsigned i = 0; i < 8; ++i) {
		h = (h ^ ((seed >> (8 * i)) & 0xff)) * 0x100000001b3ull;
	}
	for (unsigned i = 0; i < 6; ++i) {
		m[i] = (uint8_t)(h >> (8 * i));
	}
	m[0] = (uint8_t)((m[0] & 0xfe) | 0x02);
}

} // namespace

class WujiEthernetInterface : public IOEthernetInterface {
	OSDeclareDefaultStructors(WujiEthernetInterface)
public:
	IOReturn attachToDataLinkLayer(IOOptionBits options, void *parameter) override {
		setInterfaceSubType(IFNET_SUBFAMILY_WIFI);
		const IOReturn result = IOEthernetInterface::attachToDataLinkLayer(options, parameter);
		if (result == kIOReturnSuccess) {
			char name[16];
			snprintf(name, sizeof(name), "%s%u", getNamePrefix(), getUnitNumber());
			setProperty("IOInterfaceName", name);
			IOLog("wuji: eth: data-link attached %s\n", name);
		}
		return result;
	}
};

OSDefineMetaClassAndStructors(WujiEthernetInterface, IOEthernetInterface)

class WujiEthernet : public IOEthernetController {
	OSDeclareDefaultStructors(WujiEthernet)
	IOEthernetInterface *interface = nullptr;
	IORecursiveLock *packetLock = nullptr;
	IORecursiveLock *linkLock = nullptr;
	bool enabled = false;
	bool carrier = true;
	IONetworkStats *packetStats = nullptr;
	const IONetworkMedium *medium = nullptr;
	uint8_t address[6] = {};
public:
	bool start(IOService *provider) override;
	void stop(IOService *provider) override;
	void free() override {
		if (packetLock) {
			IORecursiveLockFree(packetLock);
			packetLock = nullptr;
		}
		if (linkLock) {
			IORecursiveLockFree(linkLock);
			linkLock = nullptr;
		}
		IOEthernetController::free();
	}

	// CRITICAL: avoid IONetworkController waiting for IOBSD while attached to IOResources.
	UInt32 getFeatures() const override { return kIONetworkFeatureNoBSDWait; }

	IONetworkInterface *createInterface() override {
		WujiEthernetInterface *made = OSTypeAlloc(WujiEthernetInterface);
		if (made && !made->init(this)) {
			OSSafeReleaseNULL(made);
		}
		return made;
	}

	IOReturn getHardwareAddress(IOEthernetAddress *out) override {
		if (!out) {
			return kIOReturnBadArgument;
		}
		memcpy(out->bytes, address, sizeof(address));
		return kIOReturnSuccess;
	}

	bool configureInterface(IONetworkInterface *net) override {
		return IOEthernetController::configureInterface(net) &&
		       net->configureOutputPullModel(0) == kIOReturnSuccess;
	}

	IOReturn enable(IONetworkInterface *) override { return updateLink(true, true); }
	IOReturn disable(IONetworkInterface *) override { return updateLink(true, false); }

	IOReturn updateLink(bool administrative, bool value) {
		IORecursiveLockLock(linkLock);
		if (administrative) {
			enabled = value;
		} else {
			carrier = value;
		}
		IOReturn status = kIOReturnNotAttached;
		ifnet_t ifp = nullptr;
		bool active = false;
		if (interface) {
			ifp = interface->getIfnet();
			if (enabled && carrier) {
				status = interface->startOutputThread();
				if (status == kIOReturnSuccess) {
					setLinkStatus(kIONetworkLinkValid | kIONetworkLinkActive, medium,
					    1000ULL * 1000 * 1000);
					active = true;
				}
			} else {
				status = interface->stopOutputThread();
				interface->flushOutputQueue();
				setLinkStatus(kIONetworkLinkValid, nullptr);
			}
		}
		if (ifp) {
			(void)ifnet_set_link_quality(ifp, active ? 100 : -2);
		}
		IORecursiveLockUnlock(linkLock);
		return status;
	}

	IOReturn outputStart(IONetworkInterface *net, IOOptionBits) override {
		mbuf_t packets = nullptr;
		const IOReturn status = net->dequeueOutputPackets(32u, &packets, nullptr, nullptr, nullptr);
		if (status != kIOReturnSuccess) {
			return status;
		}
		unsigned errors = 0;
		while (packets) {
			mbuf_t packet = packets;
			packets = mbuf_nextpkt(packet);
			mbuf_setnextpkt(packet, nullptr);
			freePacket(packet);
			++errors;
		}
		IORecursiveLockLock(packetLock);
		if (packetStats) {
			packetStats->outputErrors += errors;
		} else if (interface && interface->getIfnet()) {
			ifnet_stat_increment_out(interface->getIfnet(), 0, 0, errors);
		}
		IORecursiveLockUnlock(packetLock);
		return kIOReturnSuccess;
	}

	IOReturn setPromiscuousMode(bool) override { return kIOReturnSuccess; }
	IOReturn setMulticastMode(bool) override { return kIOReturnSuccess; }
	IOReturn setMulticastList(IOEthernetAddress *, UInt32) override { return kIOReturnSuccess; }
};

OSDefineMetaClassAndStructors(WujiEthernet, IOEthernetController)

static WujiEthernet *volatile gController;

bool WujiEthernet::start(IOService *provider)
{
	packetLock = IORecursiveLockAlloc();
	linkLock = IORecursiveLockAlloc();
	if (!packetLock || !linkLock) {
		return false;
	}
	radioAddress(address);
	if (!IOEthernetController::start(provider)) {
		return false;
	}
	OSDictionary *media = OSDictionary::withCapacity(1);
	IONetworkMedium *auto1g = IONetworkMedium::medium(
	    IOMediumType(kIOMediumIEEE80211Auto), 1000ULL * 1000 * 1000);
	bool ok = media && auto1g && IONetworkMedium::addMedium(media, auto1g) &&
	    publishMediumDictionary(media);
	medium = ok ? IONetworkMedium::getMediumWithType(getMediumDictionary(), auto1g->getType()) : nullptr;
	OSSafeReleaseNULL(auto1g);
	OSSafeReleaseNULL(media);
	if (!ok || !medium) {
		return false;
	}
	setProperty("IOBuiltin", true);
	setProperty("IOClassNameOverride", "IO80211Controller");
	if (!attachInterface(reinterpret_cast<IONetworkInterface **>(&interface), false)) {
		return false;
	}
	IONetworkData *data = interface->getNetworkData(kIONetworkStatsKey);
	if (data && data->getSize() == sizeof(IONetworkStats)) {
		packetStats = static_cast<IONetworkStats *>(const_cast<void *>(data->getBuffer()));
	}
	interface->setProperty("IOBuiltin", true);
	interface->setProperty("IOPrimaryInterface", true);
	interface->setProperty("IO80211InterfaceRole", "Infrastructure");
	interface->registerService();
	IOLog("wuji: eth: en0 started mac=%02x:%02x:%02x:%02x:%02x:%02x\n",
	    address[0], address[1], address[2], address[3], address[4], address[5]);
	return true;
}

void WujiEthernet::stop(IOService *provider)
{
	IORecursiveLockLock(linkLock);
	if (interface) {
		interface->stopOutputThread();
		interface->flushOutputQueue();
	}
	IORecursiveLockLock(packetLock);
	IOEthernetInterface *retired = interface;
	interface = nullptr;
	packetStats = nullptr;
	IORecursiveLockUnlock(packetLock);
	IORecursiveLockUnlock(linkLock);
	if (retired) {
		detachInterface(retired);
		retired->release();
	}
	IOEthernetController::stop(provider);
}

namespace {

void worker(void *, wait_result_t)
{
	const OSReturn loaded = OSKextLoadKextWithIdentifier("com.apple.iokit.IONetworkingFamily");
	if (loaded != kOSReturnSuccess && loaded != kOSKextReturnStartStopError) {
		wuji_ethernet_state = -1;
		IOLog("wuji: eth: IONetworkingFamily load failed (0x%x)\n", (unsigned)loaded);
		thread_terminate(current_thread());
	}
	void *handle = OSMetaClass::preModLoad(g_kernel_kmod_info.name);
	if (!handle) {
		wuji_ethernet_state = -2;
		IOLog("wuji: eth: preModLoad failed\n");
		thread_terminate(current_thread());
	}
	wuji_ethernet_static_init();
	if (OSMetaClass::postModLoad(handle)) {
		wuji_ethernet_state = -3;
		IOLog("wuji: eth: postModLoad failed\n");
		thread_terminate(current_thread());
	}
	WujiEthernet *controller = OSTypeAlloc(WujiEthernet);
	IOService *parent = IOService::getResourceService();
	bool attached = false;
	if (!controller || !controller->init(nullptr) || !parent) {
		wuji_ethernet_state = -4;
	} else if (!(attached = controller->attach(parent))) {
		wuji_ethernet_state = -5;
	} else if (!controller->start(parent)) {
		wuji_ethernet_state = -6;
	} else {
		controller->registerService();
		controller->retain();
		gController = controller;
		wuji_ethernet_state = 1;
	}
	if (wuji_ethernet_state != 1) {
		if (attached) {
			controller->detach(parent);
		}
		IOLog("wuji: eth: not started (%d)\n", wuji_ethernet_state);
	}
	OSSafeReleaseNULL(controller);
	thread_terminate(current_thread());
}

} // namespace

extern "C" bool wuji_ethernet_ready(void)
{
	return gController != nullptr;
}

extern "C" void wuji_ethernet_probe(void)
{
	unsigned enabled = 1;
	PE_parse_boot_argn("ethernet", &enabled, sizeof(enabled));
	if (!enabled) {
		IOLog("wuji: eth: disabled by boot-arg\n");
		return;
	}
	thread_t thread = nullptr;
	if (kernel_thread_start(worker, nullptr, &thread) == KERN_SUCCESS) {
		thread_deallocate(thread);
	}
}
