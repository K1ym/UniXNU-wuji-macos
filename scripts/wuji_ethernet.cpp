// SPDX-License-Identifier: BSD-2-Clause-Patent
// macOS: the board's network interface en0, an IOEthernetController of the original IONetworkingFamily
// (compiled against IONetworkingFamily-188 + macOS SDK headers; the build checks both vtables against
// scripts/net-ether-<build>.json).
//
// Bridges wuji_wifi_net.cpp onto en0 (matching UniXNU-sheng/package/ShengEthernet.cpp):
//   - Before Wi-Fi attaches, en0 provides a deterministic MAC address for IOTimeSyncClockManager
//     and drops outbound frames with ENOBUFS.
//   - Once wuji_ethernet_wifi_attach() is called, outputPacket() forwards mbufs directly to
//     WCN7860/Ath12kWifi (returning Darwin errno, never kIOReturnOutputDropped == EPERM),
//     performCommand() forwards SIOCGA80211/SIOCSA80211 ioctls, and WujiWifiUserClient (IOServiceOpen
//     type 0) serves Apple80211 kernel-buffer requests for airportd/CoreWLAN.
//   - Self-contained with ZERO weak_import symbols so XnuPrelink emits no chained-fixup imports.
#include <IOKit/IOLib.h>
#include <IOKit/IODeviceTreeSupport.h>
#include <IOKit/IOUserClient.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <libkern/c++/OSMetaClass.h>
#include <libkern/OSKextLib.h>
#include <pexpert/pexpert.h>
#include <kern/thread.h>
#include <net/kpi_interface.h>
#include <sys/errno.h>
#include <sys/systm.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-anon-enum-enum-conversion"
#define __PRIVATE_SPI__   // shipped family uses IONetworkController reserved slots 2-5
#include <IOKit/network/IOEthernetController.h>
#include <IOKit/network/IOEthernetInterface.h>
#include <IOKit/network/IONetworkMedium.h>
#include <IOKit/network/IOOutputQueue.h>
#pragma clang diagnostic pop

static_assert(sizeof(IOEthernetController) == WUJI_ETHERNET_CONTROLLER_SIZE,
    "IOEthernetController size mismatch vs net-ether fixture");
static_assert(sizeof(IOEthernetInterface) == WUJI_ETHERNET_INTERFACE_SIZE,
    "IOEthernetInterface size mismatch vs net-ether fixture");

extern kmod_info_t g_kernel_kmod_info;
extern "C" void wuji_ethernet_static_init(void) __asm__("__GLOBAL__sub_I_wuji_ethernet.cpp");
extern "C" volatile int wuji_ethernet_state = 0;

static constexpr unsigned long kWujiSiocSA80211 = 0x802869c8UL;
static constexpr unsigned long kWujiSiocGA80211 = 0xc02869c9UL;

static int (*volatile gWifiOutput)(mbuf_t) = nullptr;
static int (*volatile gWifiRequest)(unsigned long, void *) = nullptr;
static int (*volatile gWifiKernelRequest)(unsigned long, void *, void *, uint32_t) = nullptr;
static volatile bool gWifiLink = false;

namespace {

extern "C" void wuji_wifi_derive_mac(const uint8_t *seed, size_t seed_len, uint8_t mac_out[6]);

// Align en0 hardware address with WCN7860 firmware MAC:
// 1. Prefer /chosen/mac-address-wifi0 (6 bytes, non-zero) published by wuji_wifi_stage2.
// 2. Fallback to wuji_wifi_derive_mac() (salted "wuji-wcn7860-mac0" FNV-1a over unique-chip-id).
bool radioAddress(uint8_t m[6])
{
	uint8_t seed[32];
	size_t seedLen = 0;
	memset(seed, 0, sizeof(seed));
	IORegistryEntry *chosen = IORegistryEntry::fromPath("/chosen", gIODTPlane);
	if (chosen) {
		OSData *dtMac = OSDynamicCast(OSData, chosen->getProperty("mac-address-wifi0"));
		if (dtMac && dtMac->getLength() == 6U && dtMac->getBytesNoCopy()) {
			uint8_t tmp[6];
			memcpy(tmp, dtMac->getBytesNoCopy(), sizeof(tmp));
			if ((tmp[0] | tmp[1] | tmp[2] | tmp[3] | tmp[4] | tmp[5]) != 0U) {
				memcpy(m, tmp, sizeof(tmp));
				OSSafeReleaseNULL(chosen);
				return true;
			}
		}
		OSData *id = OSDynamicCast(OSData, chosen->getProperty("unique-chip-id"));
		if (id && id->getLength() > 0U && id->getBytesNoCopy()) {
			unsigned n = id->getLength();
			if (n > sizeof(seed)) n = sizeof(seed);
			memcpy(seed, id->getBytesNoCopy(), n);
			seedLen = n;
		}
		OSSafeReleaseNULL(chosen);
	}
	wuji_wifi_derive_mac(seed, seedLen, m);
	return false;
}

} // namespace

// Apple80211 IOUserClient on en0 (IOServiceOpen type 0), matching UniXNU-sheng ShengWifiUserClient:
//   selector 0: Apple80211 request { u32 cmd, u32 data_len, u8 data[0x3c00], apple80211req[40] }
//   selector 1: 1 byte (requests go through this connection)
//   selector 5: 0 (events go through KEV socket on en0)
//   selector 7: 0 (not a DriverKit driver)
class WujiWifiUserClient : public IOUserClient {
	OSDeclareDefaultStructors(WujiWifiUserClient)
	static constexpr uint32_t kInputSize = 0x3c30U;
	static constexpr uint32_t kRequestAt = 0x3c08U;
	static constexpr uint32_t kDataAt    = 8U;
	static constexpr uint32_t kDataMax   = 0x3c00U;
	bool administrator = false;
public:
	bool initWithTask(task_t owningTask, void *securityID, UInt32 type) override {
		if (!IOUserClient::initWithTask(owningTask, securityID, type)) {
			return false;
		}
		administrator = clientHasPrivilege(securityID, kIOClientPrivilegeAdministrator) == kIOReturnSuccess;
		return true;
	}
	IOReturn clientClose() override {
		terminate();
		return kIOReturnSuccess;
	}
	static IOReturn answerByte(IOExternalMethodArguments *args, uint8_t value) {
		if (!args->structureOutput || args->structureOutputSize < 1) {
			return kIOReturnBadArgument;
		}
		*static_cast<uint8_t *>(args->structureOutput) = value;
		args->structureOutputSize = 1;
		return kIOReturnSuccess;
	}
	IOReturn request(IOExternalMethodArguments *args) {
		int (*handler)(unsigned long, void *, void *, uint32_t) = gWifiKernelRequest;
		if (!handler) {
			return ENXIO;
		}
		uint8_t *input = static_cast<uint8_t *>(IOMallocData(kInputSize));
		if (!input) {
			return kIOReturnNoMemory;
		}
		IOReturn result = kIOReturnBadArgument;
		bool have = false;
		if (IOMemoryDescriptor *in = args->structureInputDescriptor) {
			if (in->getLength() == kInputSize && in->prepare() == kIOReturnSuccess) {
				have = in->readBytes(0, input, kInputSize) == kInputSize;
				in->complete();
			}
		} else if (args->structureInput && args->structureInputSize == kInputSize) {
			memcpy(input, args->structureInput, kInputSize);
			have = true;
		}
		if (have) {
			uint32_t code = 0, sent = 0, length = 0;
			memcpy(&code, input, 4);
			memcpy(&sent, input + 4, 4);
			memcpy(&length, input + kRequestAt + 24, 4);
			const bool set = (code == static_cast<uint32_t>(kWujiSiocSA80211));
			const uint32_t room = args->structureOutputDescriptor
			    ? static_cast<uint32_t>(args->structureOutputDescriptorSize)
			    : static_cast<uint32_t>(args->structureOutputSize);
			if (!length) {
				if (set) {
					length = sent;
				} else if (sent) {
					length = sent < room ? sent : room;
				} else if (room > 4) {
					length = room < kDataMax ? room : static_cast<uint32_t>(kDataMax);
				}
				memcpy(input + kRequestAt + 24, &length, 4);
			}
			if ((set || code == static_cast<uint32_t>(kWujiSiocGA80211)) &&
			    length <= kDataMax && sent <= kDataMax) {
				if (set && !administrator) {
					result = kIOReturnNotPrivileged;
				} else {
					if (sent < length) {
						memset(input + kDataAt + sent, 0, length - sent);
					}
					result = static_cast<IOReturn>(
					    handler(code, input + kRequestAt, input + kDataAt, length));
					if (!result && !set) {
						uint32_t value = 0;
						memcpy(&value, input + kRequestAt + 20, 4);
						memcpy(&length, input + kRequestAt + 24, 4);
						if (length > kDataMax) {
							length = kDataMax;
						}
						const void *from = length ? static_cast<const void *>(input + kDataAt) : &value;
						const uint32_t bytes = length ? length : 4;
						if (IOMemoryDescriptor *out = args->structureOutputDescriptor) {
							const uint32_t n = bytes < args->structureOutputDescriptorSize
							    ? bytes : static_cast<uint32_t>(args->structureOutputDescriptorSize);
							if (out->prepare() != kIOReturnSuccess) {
								result = kIOReturnVMError;
							} else {
								if (out->writeBytes(0, from, n) != n) {
									result = kIOReturnVMError;
								} else {
									args->structureOutputDescriptorSize = n;
								}
								out->complete();
							}
						} else if (args->structureOutput) {
							const uint32_t n = bytes < args->structureOutputSize
							    ? bytes : static_cast<uint32_t>(args->structureOutputSize);
							memcpy(args->structureOutput, from, n);
							args->structureOutputSize = n;
						}
					}
				}
			}
		}
		IOFreeData(input, kInputSize);
		return result;
	}
	IOReturn externalMethod(uint32_t selector, IOExternalMethodArguments *args,
	                        IOExternalMethodDispatch *, OSObject *, void *) override {
		switch (selector) {
		case 0: return request(args);
		case 1: return answerByte(args, 1);
		case 5: return answerByte(args, 0);
		case 7: return answerByte(args, 0);
		default: return kIOReturnUnsupported;
		}
	}
};

OSDefineMetaClassAndStructors(WujiWifiUserClient, IOUserClient)

class WujiEthernetInterface : public IOEthernetInterface {
	OSDeclareDefaultStructors(WujiEthernetInterface)
public:
	SInt32 performCommand(IONetworkController *controller, unsigned long cmd,
	                      void *arg0, void *arg1) override {
		if (cmd == kWujiSiocSA80211 || cmd == kWujiSiocGA80211) {
			int (*req)(unsigned long, void *) = gWifiRequest;
			if (!req || !arg1) {
				return ENXIO;
			}
			return req(cmd, arg1);
		}
		return IOEthernetInterface::performCommand(controller, cmd, arg0, arg1);
	}
	IOReturn newUserClient(task_t owningTask, void *securityID, UInt32 type,
	                       IOUserClient **handler) override {
		if (type != 0) {
			return IOEthernetInterface::newUserClient(owningTask, securityID, type, handler);
		}
		if (!gWifiKernelRequest) {
			return kIOReturnNotReady;
		}
		WujiWifiUserClient *client = OSTypeAlloc(WujiWifiUserClient);
		if (!client || !client->initWithTask(owningTask, securityID, type)) {
			OSSafeReleaseNULL(client);
			return kIOReturnNoMemory;
		}
		if (!client->attach(this)) {
			client->release();
			return kIOReturnError;
		}
		if (!client->start(this)) {
			client->detach(this);
			client->release();
			return kIOReturnError;
		}
		*handler = client;
		return kIOReturnSuccess;
	}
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
	const IONetworkMedium *medium = nullptr;
	uint8_t address[6] = {};
public:
	bool enabled = false;
	uint64_t linkSpeedBps = 1000ULL * 1000 * 1000;

	bool start(IOService *provider) override;
	void stop(IOService *provider) override;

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

	IOReturn enable(IONetworkInterface *) override {
		enabled = true;
		link(!gWifiOutput || gWifiLink);
		return kIOReturnSuccess;
	}

	IOReturn disable(IONetworkInterface *) override {
		enabled = false;
		setLinkStatus(kIONetworkLinkValid, nullptr);
		return kIOReturnSuccess;
	}

	// IONetworkController::createOutputQueue() returns NULL, so IONetworkInterface::if_output
	// returns outputPacket()'s value directly as BSD errno_t. Return Darwin errno (0/ENOBUFS/EINVAL),
	// never kIOReturnOutputDropped (1 == EPERM).
	UInt32 outputPacket(mbuf_t packet, void *) override {
		int (*output)(mbuf_t) = gWifiOutput;
		if (output) {
			return static_cast<UInt32>(output(packet));
		}
		freePacket(packet);
		return ENOBUFS;
	}

	void link(bool up) {
		if (up) {
			setLinkStatus(kIONetworkLinkValid | kIONetworkLinkActive, medium, linkSpeedBps);
		} else {
			setLinkStatus(kIONetworkLinkValid, nullptr);
		}
	}

	void updateSpeed(uint64_t bps) {
		const uint64_t clamped = bps > 1000ULL * 1000 * 1000 ? bps : 1000ULL * 1000 * 1000;
		if (clamped == linkSpeedBps) {
			return;
		}
		linkSpeedBps = clamped;
		if (enabled && gWifiLink) {
			setLinkStatus(kIONetworkLinkValid | kIONetworkLinkActive, medium, linkSpeedBps);
		}
	}

	ifnet_t bsdIfnet() const { return interface ? interface->getIfnet() : nullptr; }

	IOReturn setPromiscuousMode(bool) override { return kIOReturnSuccess; }
	IOReturn setMulticastMode(bool) override { return kIOReturnSuccess; }
	IOReturn setMulticastList(IOEthernetAddress *, UInt32) override { return kIOReturnSuccess; }
};

OSDefineMetaClassAndStructors(WujiEthernet, IOEthernetController)

static WujiEthernet *volatile gController = nullptr;

bool WujiEthernet::start(IOService *provider)
{
	const bool macFromDt = radioAddress(address);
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
	if (!ok || !medium || !setSelectedMedium(medium)) {
		return false;
	}
	setProperty("IOBuiltin", true);
	setProperty("IOClassNameOverride", "IO80211Controller");
	if (!attachInterface(reinterpret_cast<IONetworkInterface **>(&interface), false)) {
		return false;
	}
	interface->setProperty("IOBuiltin", true);
	interface->setProperty("IOPrimaryInterface", true);
	interface->setProperty("IO80211InterfaceRole", "Infrastructure");
	interface->setProperty("NativeSandboxGrantProcess",
	    "airportd,sharingd,wifivelocityd,wifip2pd,rapportd");
	interface->registerService();
	IOLog("wuji: en0: radioAddress=%02x:%02x:%02x:%02x:%02x:%02x (dt=%u)\r\n",
	    address[0], address[1], address[2], address[3], address[4], address[5], macFromDt ? 1U : 0U);
	return true;
}

void WujiEthernet::stop(IOService *provider)
{
	IOEthernetInterface *retired = interface;
	interface = nullptr;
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

extern "C" bool wuji_ethernet_wifi_attach(
    int (*output)(mbuf_t),
    int (*request)(unsigned long, void *),
    int (*kernelRequest)(unsigned long, void *, void *, uint32_t))
{
	WujiEthernet *controller = gController;
	if (!controller || !output) {
		return false;
	}
	gWifiLink = false;
	gWifiRequest = request;
	gWifiKernelRequest = kernelRequest;
	gWifiOutput = output;
	if (controller->enabled) {
		controller->link(false);
	}
	return true;
}

extern "C" void wuji_ethernet_wifi_detach(void)
{
	WujiEthernet *controller = gController;
	gWifiOutput = nullptr;
	gWifiRequest = nullptr;
	gWifiKernelRequest = nullptr;
	gWifiLink = false;
	if (controller && controller->enabled) {
		controller->link(false);
	}
}

extern "C" void wuji_ethernet_wifi_link(bool up)
{
	WujiEthernet *controller = gController;
	gWifiLink = up;
	if (controller && controller->enabled) {
		controller->link(up);
	}
}

extern "C" void wuji_ethernet_wifi_speed(uint64_t bps)
{
	WujiEthernet *controller = gController;
	if (controller) {
		controller->updateSpeed(bps);
	}
}

extern "C" ifnet_t wuji_ethernet_ifnet(void)
{
	WujiEthernet *controller = gController;
	return controller ? controller->bsdIfnet() : nullptr;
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
