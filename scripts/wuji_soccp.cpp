// SPDX-License-Identifier: BSD-2-Clause-Patent
// SM8850 (TB324ZC / qcom,canoe) SOCCP SMEM + SMP2P + GLINK transport for battery/charging.
// Derived from yishisanren/wuji WujiSoccp.cpp (BSD-2-Clause-Patent), adapted to attach cleanly
// to the bootloader-started SOCCP without weak_import or symbol collisions with wuji_adsp_pas.cpp.
#include <IOKit/IOLib.h>
#include <IOKit/IOLocks.h>
#include <IOKit/IODeviceMemory.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <kern/clock.h>
#include <kern/sched_prim.h>
#include <kern/thread.h>
#include <mach/mach_time.h>
#include <pexpert/pexpert.h>
#include <string.h>
#include <sys/errno.h>

extern "C" {
#include "wuji_qcom_glink.h"
#include "wuji_qcom_scm.h"
#include "wuji_qcom_smem.h"
#include "wuji_qcom_smp2p.h"
#include "wuji_soccp.h"
IOReturn armcpu_spi_attach(uint32_t intid, bool edge, void (*handler)(void *), void *context,
                      uint32_t *target_out, uint64_t *count_out);
__attribute__((format(printf, 1, 2))) void wuji_boot_log(const char *fmt, ...);
}

extern "C" {
volatile int32_t wuji_soccp_stats[16];
}

struct SoccpQueuedMsg {
	uint32_t length;
	uint8_t  data[WUJI_SOCCP_MAX_MESSAGE];
};

struct WujiSoccpChannel {
	char              name[QCOM_GLINK_NAME];
	uint32_t          intent_size;
	uint32_t          intent_count;
	int               initiator;
	WujiSoccpClient   client;
	void             *context;
	uint8_t          *storage;
	QcomGlinkChannel *glink;
	SoccpQueuedMsg   *queue;
	uint32_t          qhead;
	uint32_t          qcount;
};

namespace {

enum Stage {
	StMapped    = 1,
	StSurveyed  = 2,
	StDoorbells = 3,
	StSmp2p     = 4,
	StPing      = 5,
	StGlink     = 6,
	StChannel   = 7,
};

constexpr uint64_t kSmem         = 0x81D00000ULL;
constexpr uint64_t kSmemSize     = 0x00200000ULL;
constexpr uint64_t kMutex        = 0x01F43000ULL;
constexpr uint64_t kIpcc         = 0x01106000ULL;
constexpr uint32_t kRemotePid    = 19U;
constexpr uint32_t kItemIn       = 617U;
constexpr uint32_t kItemOut      = 616U;
constexpr uint32_t kClient       = 13U;
constexpr uint32_t kItemGlinkDesc = 478U;
constexpr uint32_t kItemGlinkTx   = 479U;
constexpr uint32_t kItemGlinkRx   = 480U;
constexpr uint32_t kGlinkFifo     = 0x4000U;
constexpr uint32_t kSpiIpcc       = 246U;
constexpr uint32_t kFatal         = (1U << 0);
constexpr uint32_t kReady         = (1U << 1);
constexpr uint32_t kPing          = (1U << 8);
constexpr uint32_t kEvSmp2p       = 1U;
constexpr uint32_t kEvGlink       = 2U;
constexpr uint32_t kEvSend        = 16U;
constexpr unsigned kClients       = 2U;
constexpr unsigned kQueue         = 8U;
constexpr uint32_t kOpenByMs      = 5000U;
constexpr uint32_t kFastPollMs    = 2U;
constexpr uint32_t kSlowPollMs    = 25U;
constexpr uint32_t kFastForMs     = 30000U;

struct Window {
	IOMemoryMap      *map;
	volatile uint8_t *va;
};

bool mapWindow(Window &w, uint64_t base, uint64_t size, IOOptionBits cache = kIOMapInhibitCache) {
	IODeviceMemory *mem = IODeviceMemory::withRange(base, size);
	w.map = mem ? mem->map(kIOMapAnywhere | cache) : nullptr;
	if (mem) mem->release();
	w.va = w.map ? reinterpret_cast<volatile uint8_t *>(w.map->getVirtualAddress()) : nullptr;
	return w.va != nullptr;
}

inline uint32_t rd(const Window &w, uint64_t at) {
	uint32_t v = *reinterpret_cast<volatile uint32_t *>(w.va + at);
	__asm__ volatile("dsb ld" ::: "memory");
	return v;
}

inline void wr(const Window &w, uint64_t at, uint32_t val) {
	*reinterpret_cast<volatile uint32_t *>(w.va + at) = val;
	__asm__ volatile("dsb sy" ::: "memory");
}

uint64_t msSince(uint64_t t0) {
	uint64_t ns = 0;
	absolutetime_to_nanoseconds(mach_absolute_time() - t0, &ns);
	return ns / 1000000ULL;
}

Window           gSmemW = {}, gMutex = {}, gIpcc = {};
QcomSmem         gSmem = {};
QcomSmemPartition gPart = {};
QcomSmp2p        gP2p = {};
int              gMasterEntry = -1;
QcomGlink       *gGlink = nullptr;
bool             gGlinkStarted = false;
bool             gAgreedNoted = false;
bool             gIrq = false;
uint64_t         gGlinkAt = 0ULL;
uint64_t         gAttachAt = 0ULL;
unsigned         gMode = 0U;
int              gOpenNow = 0;
volatile uint32_t gPending = 0U;
uint32_t         gSlave = 0U;

WujiSoccpChannel gClients[kClients];
volatile uint32_t gClientCount = 0U;
IOLock          *gClientLock = nullptr;

void stage(int v) { wuji_soccp_stats[0] = v; }
void fail(int s, int e) {
	wuji_soccp_stats[1] = e;
	wuji_soccp_stats[0] = -s;
	wuji_boot_log("wuji: soccp: step %d failed rc=%d\r\n", s, e);
}

void wake(uint32_t bits) {
	__atomic_fetch_or(&gPending, bits, __ATOMIC_RELEASE);
	thread_wakeup((event_t)&gPending);
}

void ipccIrq(void *) {
	if (!gIpcc.va) return;
	uint32_t bits = 0U;
	for (unsigned n = 0U; n < 32U; ++n) {
		const uint32_t id = rd(gIpcc, QCOM_IPCC_RECV_ID);
		if (id == QCOM_IPCC_NONE) break;
		wr(gIpcc, QCOM_IPCC_RECV_CLEAR, id);
		if (id == qcom_ipcc_id(kClient, QCOM_IPCC_SIGNAL_SMP2P)) bits |= kEvSmp2p;
		else if (id == qcom_ipcc_id(kClient, QCOM_IPCC_SIGNAL_GLINK_QMP)) bits |= kEvGlink;
	}
	if (!bits) return;
	wuji_soccp_stats[2] = wuji_soccp_stats[2] + 1;
	wake(bits);
}

uint32_t waitEvents(uint32_t ms) {
	uint32_t bits = __atomic_exchange_n(&gPending, 0U, __ATOMIC_ACQ_REL);
	if (bits) return bits;
	assert_wait_timeout((event_t)&gPending, THREAD_UNINT, ms, kMillisecondScale);
	bits = __atomic_exchange_n(&gPending, 0U, __ATOMIC_ACQ_REL);
	if (bits) {
		clear_wait(current_thread(), THREAD_AWAKENED);
		return bits;
	}
	thread_block(THREAD_CONTINUE_NULL);
	return __atomic_exchange_n(&gPending, 0U, __ATOMIC_ACQ_REL);
}

void ring(uint32_t signal) {
	wr(gIpcc, QCOM_IPCC_SEND, qcom_ipcc_id(kClient, signal));
}
void kickGlink(void *) { ring(QCOM_IPCC_SIGNAL_GLINK_QMP); }
void kickSmp2p(void) { ring(QCOM_IPCC_SIGNAL_SMP2P); }

bool lockSmem(void) {
	for (unsigned i = 0U; i < 1000U; ++i) {
		wr(gMutex, 0, 1U);
		if (rd(gMutex, 0) == 1U) return true;
		IODelay(10);
	}
	return false;
}
void unlockSmem(void) { wr(gMutex, 0, 0U); }

int allocItem(uint16_t id, uint32_t size) {
	if (!lockSmem()) return -16;
	const int rc = qcom_smem_alloc(&gSmem, &gPart, id, size);
	unlockSmem();
	return (rc == QcomSmemExists) ? 0 : rc;
}

volatile uint8_t *findItem(uint16_t id, uint32_t *sizeOut) {
	uint32_t at = 0U, bytes = 0U;
	if (qcom_smem_find(&gSmem, &gPart, id, &at, &bytes) != 0) return nullptr;
	if (sizeOut) *sizeOut = bytes;
	return gSmemW.va + at;
}

unsigned clientCount(void) {
	return __atomic_load_n(&gClientCount, __ATOMIC_ACQUIRE);
}

void clientStateCb(void *ctx, QcomGlinkChannel *, int up) {
	WujiSoccpChannel *c = static_cast<WujiSoccpChannel *>(ctx);
	wuji_boot_log("wuji: soccp: channel %s %s\r\n", c->name, up ? "up" : "down");
	if (up) stage(StChannel);
	if (c->client.state) c->client.state(c->context, up);
}

void clientReceiveCb(void *ctx, QcomGlinkChannel *, const uint8_t *data, uint32_t len) {
	WujiSoccpChannel *c = static_cast<WujiSoccpChannel *>(ctx);
	if (c->client.receive) c->client.receive(c->context, data, len);
}

void applyClients(void) {
	if (!gGlinkStarted || !gGlink) return;
	const QcomGlinkClient glue = { clientStateCb, clientReceiveCb };
	IOLockLock(gClientLock);
	for (unsigned i = 0U; i < gClientCount; ++i) {
		WujiSoccpChannel &c = gClients[i];
		if (!c.glink) {
			c.glink = qcom_glink_channel(gGlink, c.name, c.intent_size, c.intent_count,
			                             c.storage, &glue, &c, c.initiator || gOpenNow);
		}
	}
	IOLockUnlock(gClientLock);
}

void forceOpens(void) {
	if (!gGlink || !gGlink->version_agreed || msSince(gGlinkAt) < kOpenByMs) return;
	for (unsigned i = 0U, n = clientCount(); i < n; ++i) {
		QcomGlinkChannel *g = gClients[i].glink;
		if (!g || g->initiator || g->remote_open || g->up) continue;
		g->initiator = 1U;
		g->open_sent = 0U;
		wuji_soccp_stats[13] = wuji_soccp_stats[13] + 1;
		wuji_boot_log("wuji: soccp: opening %s proactively\r\n", g->name);
	}
}

void pumpSends(void) {
	if (!gGlink) return;
	for (unsigned i = 0U, n = clientCount(); i < n; ++i) {
		WujiSoccpChannel &c = gClients[i];
		if (!c.glink || !c.glink->up) continue;
		for (;;) {
			IOLockLock(gClientLock);
			if (c.qcount == 0U) {
				IOLockUnlock(gClientLock);
				break;
			}
			const uint32_t head = c.qhead;
			int rc = qcom_glink_send(gGlink, c.glink, c.queue[head].data, c.queue[head].length);
			if (rc == QcomGlinkOk) {
				c.qhead = (head + 1U) % kQueue;
				c.qcount--;
				IOLockUnlock(gClientLock);
			} else {
				IOLockUnlock(gClientLock);
				break;
			}
		}
	}
}

void serviceSmp2p(void) {
	if (!gP2p.in) {
		uint32_t sz = 0U;
		volatile uint8_t *in = findItem(kItemIn, &sz);
		if (in && sz >= QCOM_SMP2P_ITEM_BYTES &&
		    qcom_smp2p_check_in(reinterpret_cast<volatile uint32_t *>(in), 0U, kRemotePid) == 0) {
			gP2p.in = reinterpret_cast<volatile uint32_t *>(in);
		}
	}
	uint32_t val = 0U, chg = 0U;
	if (qcom_smp2p_service(&gP2p, "slave-kernel", &val, &chg)) {
		kickSmp2p();
	}
	if (gP2p.in) {
		int idx = qcom_smp2p_find_in(&gP2p, "slave-kernel");
		if (idx >= 0) {
			gSlave = qcom_smp2p_in_value(&gP2p, idx);
			wuji_soccp_stats[4] = (int32_t)gSlave;
		}
	}
}

void serviceGlink(void) {
	if (!gGlinkStarted || !gGlink) return;
	if (!gGlink->rx.data) {
		uint32_t rsz = 0U;
		volatile uint8_t *rx = findItem(kItemGlinkRx, &rsz);
		if (rx && rsz >= 256U) {
			qcom_glink_set_rx(gGlink, rx, rsz);
		}
	}
	applyClients();
	forceOpens();
	(void)qcom_glink_poll(gGlink);
	if (gGlink->version_agreed && !gAgreedNoted) {
		gAgreedNoted = true;
		wuji_boot_log("wuji: soccp: GLINK version agreed\r\n");
	}
	pumpSends();
	wuji_soccp_stats[6] = (int32_t)gGlink->rx_messages;
	wuji_soccp_stats[7] = (int32_t)gGlink->tx_messages;
	wuji_soccp_stats[8] = (int32_t)gGlink->rx_data;
	wuji_soccp_stats[11] = (int32_t)(gGlink->version_agreed | (gGlink->broken << 15));
}

void service(uint32_t bits) {
	if (bits & kEvSmp2p) serviceSmp2p();
	if (bits & (kEvGlink | kEvSend)) serviceGlink();
}

uint32_t timedOut(void) {
	if (!gIrq) return 0U;
	const int32_t before = wuji_soccp_stats[2];
	ipccIrq(nullptr);
	if (wuji_soccp_stats[2] != before) {
		gIrq = false;
		wuji_soccp_stats[14] = -2;
		wuji_boot_log("wuji: soccp: doorbell without IRQ, switching to poll\r\n");
	}
	return __atomic_exchange_n(&gPending, 0U, __ATOMIC_ACQ_REL);
}

bool startGlink(void) {
	uint32_t oldSz = 0U, was[4] = { 0U, 0U, 0U, 0U };
	volatile uint8_t *old = findItem(kItemGlinkDesc, &oldSz);
	const bool hadOld = (old != nullptr && oldSz >= 16U);
	if (hadOld) {
		for (unsigned i = 0U; i < 4U; ++i) {
			was[i] = reinterpret_cast<const volatile uint32_t *>(old)[i];
		}
	}

	int rc = allocItem(kItemGlinkDesc, 32U);
	uint32_t dsz = 0U;
	volatile uint32_t *desc = rc ? nullptr : reinterpret_cast<volatile uint32_t *>(findItem(kItemGlinkDesc, &dsz));
	if (!desc || dsz < 32U) { fail(StGlink, rc ? rc : -10); return false; }

	rc = allocItem(kItemGlinkTx, kGlinkFifo);
	uint32_t tsz = 0U;
	volatile uint8_t *tx = rc ? nullptr : findItem(kItemGlinkTx, &tsz);
	if (!tx || tsz < kGlinkFifo) { fail(StGlink, rc ? rc : -11); return false; }

	/* SMEM GLINK descriptor layout: desc[0]=tx_tail, desc[1]=tx_head, desc[2]=rx_tail, desc[3]=rx_head. */
	const QcomGlinkFifo txF = { &desc[1], &desc[0], tx, tsz };
	const QcomGlinkFifo rxF = { &desc[3], &desc[2], nullptr, 0U };
	gGlink = static_cast<QcomGlink *>(IOMallocZeroData(sizeof(QcomGlink)));
	if (!gGlink) { fail(StGlink, -12); return false; }

	qcom_glink_init(gGlink, txF, rxF, kickGlink, nullptr);
	if (hadOld) {
		const bool keep = was[2] < kGlinkFifo && !(was[2] & 7U);
		desc[1] = desc[0];
		desc[2] = keep ? was[2] : desc[3];
		__asm__ volatile("dsb sy" ::: "memory");
		wuji_boot_log("wuji: soccp: GLINK resumed (%s): ours %u/%u theirs %u/%u\r\n",
		              keep ? "keep" : "skip", desc[0], desc[1], desc[2], desc[3]);
	}
	gGlinkStarted = true;
	gGlinkAt = mach_absolute_time();
	stage(StGlink);
	applyClients();
	serviceGlink();
	return true;
}

void attachIrqs(void) {
	int rc = -1;
	unsigned useIrq = 1U;
	PE_parse_boot_argn("wuji-soccp-irq", &useIrq, sizeof(useIrq));
	if (useIrq != 0U) {
		for (unsigned tries = 0U; tries < 60U; ++tries) {
			rc = armcpu_spi_attach(32U + kSpiIpcc, false, ipccIrq, nullptr, nullptr, nullptr);
			if (rc != kIOReturnNotReady) break;
			IOSleep(100);
		}
	}
	wr(gIpcc, QCOM_IPCC_RECV_ENABLE, qcom_ipcc_id(kClient, QCOM_IPCC_SIGNAL_SMP2P));
	wr(gIpcc, QCOM_IPCC_RECV_ENABLE, qcom_ipcc_id(kClient, QCOM_IPCC_SIGNAL_GLINK_QMP));
	gIrq = (rc == 0);
	wuji_soccp_stats[14] = gIrq ? 1 : (rc == -1 ? 0 : rc);
	wuji_boot_log("wuji: soccp: doorbells %s (attach=0x%x)\r\n", gIrq ? "irq" : "poll", (unsigned)rc);
}

void soccpThread(void *, wait_result_t) {
	IOSleep(2000);
	if (!mapWindow(gSmemW, kSmem, kSmemSize) ||
	    !mapWindow(gMutex, kMutex, 0x1000ULL) ||
	    !mapWindow(gIpcc, kIpcc, 0x1000ULL)) {
		fail(StMapped, -1);
		thread_terminate(current_thread());
	}
	stage(StMapped);

	gSmem.base = gSmemW.va;
	gSmem.size = (uint32_t)kSmemSize;
	int prc = qcom_smem_partition(&gSmem, QCOM_SMEM_HOST_APPS, kRemotePid, &gPart);
	if (prc != 0) {
		fail(StSurveyed, prc);
		thread_terminate(current_thread());
	}
	stage(StSurveyed);
	if (gMode < 2U) {
		thread_terminate(current_thread());
	}

	gAttachAt = mach_absolute_time();
	attachIrqs();
	stage(StDoorbells);

	int rc = allocItem(kItemOut, QCOM_SMP2P_ITEM_BYTES);
	uint32_t osz = 0U;
	volatile uint8_t *out = rc ? nullptr : findItem(kItemOut, &osz);
	if (!out || osz < QCOM_SMP2P_ITEM_BYTES) {
		fail(StSmp2p, rc ? rc : -5);
		thread_terminate(current_thread());
	}
	qcom_smp2p_init_out(&gP2p, reinterpret_cast<volatile uint32_t *>(out), 0U, kRemotePid);
	gMasterEntry = qcom_smp2p_add_entry(&gP2p, "master-kernel");
	kickSmp2p();
	stage(StSmp2p);
	serviceSmp2p();
	wuji_boot_log("wuji: soccp: slave-kernel=0x%x (%s)\r\n",
	              gSlave, (gSlave & kFatal) ? "FATAL" : (gSlave & kReady) ? "ready" : "waiting");

	if (gMasterEntry >= 0 && (gSlave & kReady) && !(gSlave & kFatal)) {
		if (qcom_smp2p_update(&gP2p, gMasterEntry, ~0U, kPing)) kickSmp2p();
		IOSleep(20);
		serviceSmp2p();
		if (qcom_smp2p_update(&gP2p, gMasterEntry, kPing, 0U)) kickSmp2p();
		stage(StPing);
	}

	if (!startGlink()) {
		thread_terminate(current_thread());
	}

	for (;;) {
		bool pending = qcom_glink_owes(gGlink);
		bool waiting = false;
		for (unsigned i = 0U, n = clientCount(); i < n; ++i) {
			IOLockLock(gClientLock);
			if (gClients[i].qcount != 0U) pending = true;
			IOLockUnlock(gClientLock);
			if (!gClients[i].glink || !gClients[i].glink->up) waiting = true;
		}
		uint32_t ms = (pending || waiting) ? 500U : 30000U;
		if (!gIrq) {
			ipccIrq(nullptr);
			ms = (msSince(gAttachAt) < kFastForMs) ? kFastPollMs : kSlowPollMs;
		}
		uint32_t bits = waitEvents(ms);
		if (!bits) bits = timedOut() | kEvSmp2p | kEvGlink;
		service(bits | ((pending || waiting) ? kEvSend : 0U));
	}
}

}  // namespace

extern "C" WujiSoccpChannel *
wuji_soccp_channel(const char *name, uint32_t intent_size, uint32_t intent_count,
                   int initiator, const WujiSoccpClient *client, void *ctx)
{
	if (!gClientLock || !name || !client || !intent_size || !intent_count ||
	    intent_count > QCOM_GLINK_MAX_LOCAL_INTENTS) {
		return nullptr;
	}
	uint8_t *storage = static_cast<uint8_t *>(IOMallocData((vm_size_t)intent_size * intent_count));
	SoccpQueuedMsg *q = static_cast<SoccpQueuedMsg *>(
	    IOMallocZeroData(sizeof(SoccpQueuedMsg) * kQueue));
	IOLockLock(gClientLock);
	WujiSoccpChannel *c = (gClientCount < kClients && storage && q) ? &gClients[gClientCount] : nullptr;
	if (c) {
		bzero(c, sizeof(*c));
		strlcpy(c->name, name, sizeof(c->name));
		c->intent_size  = intent_size;
		c->intent_count = intent_count;
		c->initiator    = initiator;
		c->client       = *client;
		c->context      = ctx;
		c->storage      = storage;
		c->queue        = q;
		__atomic_store_n(&gClientCount, gClientCount + 1U, __ATOMIC_RELEASE);
	}
	IOLockUnlock(gClientLock);
	if (!c) {
		if (storage) IOFreeData(storage, (vm_size_t)intent_size * intent_count);
		if (q) IOFreeData(q, sizeof(SoccpQueuedMsg) * kQueue);
		return nullptr;
	}
	wake(kEvSend);
	return c;
}

extern "C" int
wuji_soccp_send(WujiSoccpChannel *c, const void *data, uint32_t length)
{
	if (!c || !data || !length || !gClientLock) return -2;
	if (length > WUJI_SOCCP_MAX_MESSAGE) return -1;
	IOLockLock(gClientLock);
	if (c->qcount >= kQueue) {
		IOLockUnlock(gClientLock);
		return -1;
	}
	const uint32_t idx = (c->qhead + c->qcount) % kQueue;
	memcpy(c->queue[idx].data, data, length);
	c->queue[idx].length = length;
	c->qcount++;
	IOLockUnlock(gClientLock);
	wake(kEvSend);
	return 0;
}

extern "C" void
wuji_soccp_probe(unsigned mode)
{
	if (!mode || wuji_soccp_stats[0] != 0) return;
	gMode = mode;
	PE_parse_boot_argn("wuji-soccp-open", &gOpenNow, sizeof(gOpenNow));
	gClientLock = IOLockAlloc();
	thread_t th = nullptr;
	if (!gClientLock || kernel_thread_start(soccpThread, nullptr, &th) != KERN_SUCCESS) {
		fail(StMapped, -7);
		return;
	}
	thread_deallocate(th);
}

extern "C" size_t
wuji_soccp_format_diag(char *buf, size_t cap)
{
	if (!buf || cap < 32U) return 0U;
	int r = snprintf(buf, cap,
	    "SOCCP st=%d err=%d slave=0x%x irq=%d db=%d glink(rx=%d tx=%d data=%d flags=0x%x)",
	    (int)wuji_soccp_stats[0], (int)wuji_soccp_stats[1],
	    (unsigned)wuji_soccp_stats[4], (int)wuji_soccp_stats[14],
	    (int)wuji_soccp_stats[2], (int)wuji_soccp_stats[6],
	    (int)wuji_soccp_stats[7], (int)wuji_soccp_stats[8],
	    (unsigned)wuji_soccp_stats[11]);
	return (r > 0) ? ((size_t)r < cap ? (size_t)r : cap - 1U) : 0U;
}
