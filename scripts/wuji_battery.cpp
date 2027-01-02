// SPDX-License-Identifier: BSD-2-Clause-Patent
// Native macOS 27.3 IOPMPowerSource battery & charging driver for Lenovo Legion Y700 Wuji (SM8850).
// Primary source: SM8850 SOCCP PMIC GLINK ("PMIC_RTR_SOCCP_APPS", Qualcomm qti_ids battmgr)
//   -> real SOC %, IsCharging, ExternalConnected, AppleRawExternalConnected, Voltage (mV),
//      Amperage (mA), Temperature (0.01 C), CycleCount, TimeRemaining, and USB-C AdapterDetails.
// Automatic fallback: PMK8850 SPMI ADC5 Gen4 VPH_PWR voltage estimator if SOCCP GLINK does not
//   report a valid reading within 12 s (never publishes bogus 0% critical shutdown).
#include <IOKit/IOService.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOWorkLoop.h>
#include <IOKit/IOTimerEventSource.h>
#include <IOKit/IOInterruptEventSource.h>
#include <IOKit/IOPlatformExpert.h>
#include <IOKit/pwr_mgt/IOPM.h>
#include <IOKit/pwr_mgt/IOPMPowerSource.h>
#include <libkern/c++/OSBoolean.h>
#include <libkern/c++/OSDictionary.h>
#include <libkern/c++/OSNumber.h>
#include <libkern/c++/OSSymbol.h>
#include <pexpert/pexpert.h>
#include <string.h>
#include "wuji_hw_probes.h"
#include "wuji_soccp.h"
#include "wuji_battmgr.h"

extern "C" bool wuji_spmi_find_periph(uint8_t sid, uint8_t pid, int32_t *apid_out, uint8_t *owner_out);
extern "C" bool wuji_spmi_read_bytes(uint8_t sid, uint8_t pid, uint8_t reg_off, uint8_t *buf, size_t len);
extern "C" bool wuji_spmi_write_bytes(uint8_t sid, uint8_t pid, uint8_t reg_off, const uint8_t *buf, size_t len);
extern "C" __attribute__((format(printf, 1, 2))) void wuji_boot_log(const char *fmt, ...);

namespace {

constexpr uint8_t  kVadcSid        = 0U;
constexpr uint8_t  kVadcPid        = 0x90U;
constexpr uint8_t  kVphTargetSid   = 1U;
constexpr uint8_t  kVphTargetCh    = 0x8EU;
constexpr uint32_t kPollMs         = 30000U;
constexpr uint32_t kReqTimeoutMs   = 2000U;
constexpr uint32_t kFallbackMs     = 12000U;
constexpr uint32_t kDesignMah      = 7600U;
constexpr unsigned kRxRingSlots    = 16U;
constexpr uint32_t kRxMaxMsg       = 256U;

volatile int32_t  gBatStage    = 0;     /* 0=off, 1=probing, 2=vadc-fallback, 4=soccp-live */
volatile int32_t  gLastPct     = -1;
volatile int32_t  gLastMv      = 0;
volatile int32_t  gLastMa      = 0;
volatile int32_t  gLastTemp    = 0;
volatile int32_t  gLastExt     = 0;
volatile int32_t  gLastChg     = 0;
volatile int32_t  gLastWatts   = 0;
volatile int32_t  gLastCycles  = 0;
volatile uint32_t gSoccpCycles = 0U;
volatile uint32_t gSoccpNotifs = 0U;
volatile uint32_t gSoccpErrs   = 0U;
volatile uint32_t gVadcOk      = 0U;
volatile uint32_t gVadcErr     = 0U;

static bool vadcReadVphMv(uint32_t *mvOut) {
	int32_t apid = -1;
	uint8_t owner = 0xFFU;
	if (!wuji_spmi_find_periph(kVadcSid, kVadcPid, &apid, &owner) || owner != 0U) {
		return false;
	}
	/* Exact register handshake disassembled from stock SM8850 qcom-spmi-adc5-gen3.ko:
	 * wait SDAM_READY (0x45)==1 && TRIG_SET (0xE5)==0 (<= 30 ms). */
	uint8_t r45 = 0xFFU, rE5 = 0xFFU;
	bool ready = false;
	for (unsigned i = 0U; i < 150U; ++i) {
		if (wuji_spmi_read_bytes(kVadcSid, kVadcPid, 0x45U, &r45, 1U) &&
		    wuji_spmi_read_bytes(kVadcSid, kVadcPid, 0xE5U, &rE5, 1U) &&
		    r45 == 0x01U && rE5 == 0x00U) {
			ready = true;
			break;
		}
		IODelay(200);
	}
	if (!ready) return false;
	uint8_t cfg[7];
	if (!wuji_spmi_read_bytes(kVadcSid, kVadcPid, 0x4FU, cfg, sizeof(cfg))) return false;
	cfg[0] = static_cast<uint8_t>(kVphTargetSid & 0x1FU);     /* 0x4F: bus_id=0, SID=1 (PMH0101) */
	cfg[1] = 0x80U;                                           /* 0x50: enable */
	cfg[2] = 0x01U;                                           /* 0x51: single channel */
	cfg[3] = static_cast<uint8_t>((cfg[3] & ~0x3CU) | 0x28U); /* 0x52: cal=2 (ABS), decim=2 (840) */
	cfg[4] = static_cast<uint8_t>((cfg[4] & 0x78U) | 0x80U);  /* 0x53: avg=0, bit7=1 */
	cfg[5] = kVphTargetCh;                                    /* 0x54: channel 0x8E */
	cfg[6] = static_cast<uint8_t>(cfg[6] & 0xF0U);            /* 0x55: hw_settle=0 */
	if (!wuji_spmi_write_bytes(kVadcSid, kVadcPid, 0x4FU, cfg, sizeof(cfg))) return false;
	uint8_t trig = 0x01U;
	if (!wuji_spmi_write_bytes(kVadcSid, kVadcPid, 0xE5U, &trig, 1U)) return false;

	bool done = false;
	uint8_t last_st = 0U;
	for (unsigned i = 0U; i < 750U; ++i) {
		if (wuji_spmi_read_bytes(kVadcSid, kVadcPid, 0x4AU, &last_st, 1U) && (last_st & 0x01U)) {
			done = true;
			break;
		}
		IODelay(200);
	}
	uint8_t raw[2] = { 0U, 0U };
	bool read_ok = done && wuji_spmi_read_bytes(kVadcSid, kVadcPid, 0x5CU, raw, 2U);
	uint8_t one = 0x01U, zero = 0x00U;
	(void)wuji_spmi_write_bytes(kVadcSid, kVadcPid, 0x4BU, &one, 1U);
	(void)wuji_spmi_write_bytes(kVadcSid, kVadcPid, 0x50U, &zero, 1U);
	(void)wuji_spmi_write_bytes(kVadcSid, kVadcPid, 0xE5U, &one, 1U);
	if (!read_ok) return false;
	uint16_t code = static_cast<uint16_t>(static_cast<uint16_t>(raw[0]) | (static_cast<uint16_t>(raw[1]) << 8));
	if (code == 0x8000U) return false;
	uint32_t mv = wuji_adc5_gen4_code_to_vph_mv(code);
	if (mv < 2800U || mv > 4600U) return false;
	*mvOut = mv;
	return true;
}

}  // namespace

class WujiBattery : public IOPMPowerSource {
	OSDeclareDefaultStructors(WujiBattery)
	IOWorkLoop             *wl = nullptr;
	IOTimerEventSource     *pollTimer = nullptr;
	IOTimerEventSource     *reqTimer = nullptr;
	IOTimerEventSource     *fallbackTimer = nullptr;
	IOInterruptEventSource *rxEvent = nullptr;
	WujiSoccpChannel       *chan = nullptr;
	ShengBattmgr            bm = {};
	bool                    published = false;
	bool                    soccpLive = false;
	bool                    loggedVolt = false;
	bool                    loggedExt = false;
	bool                    loggedStatus = false;
	volatile int            chanUp = 0;
	int32_t                 chargeAvgMa = 0;
	bool                    draining = false;

	struct RxSlot {
		uint32_t len;
		uint8_t  data[kRxMaxMsg];
	};
	RxSlot           *rxRing = nullptr;
	volatile uint32_t rxHead = 0U;
	volatile uint32_t rxTail = 0U;

	void setFlagProp(const char *name, bool val) {
		const OSSymbol *sym = OSSymbol::withCString(name);
		if (sym) {
			setPSProperty(sym, val ? kOSBooleanTrue : kOSBooleanFalse);
			sym->release();
		}
	}
	void setNumProp(const char *name, int64_t val) {
		const OSSymbol *sym = OSSymbol::withCString(name);
		OSNumber *num = OSNumber::withNumber(static_cast<unsigned long long>(val), 32);
		if (sym && num) setPSProperty(sym, num);
		OSSafeReleaseNULL(num);
		OSSafeReleaseNULL(sym);
	}

	static void soccpStateThunk(void *ctx, int up) {
		auto *self = static_cast<WujiBattery *>(ctx);
		__atomic_store_n(&self->chanUp, up, __ATOMIC_RELEASE);
		if (self->rxEvent) self->rxEvent->interruptOccurred(nullptr, nullptr, 0);
	}

	static void soccpRecvThunk(void *ctx, const uint8_t *data, uint32_t len) {
		auto *self = static_cast<WujiBattery *>(ctx);
		if (!self->rxRing || !data || len == 0U || len > kRxMaxMsg) return;
		uint32_t tail = __atomic_load_n(&self->rxTail, __ATOMIC_RELAXED);
		uint32_t next = (tail + 1U) % kRxRingSlots;
		if (next == __atomic_load_n(&self->rxHead, __ATOMIC_ACQUIRE)) return;
		self->rxRing[tail].len = len;
		memcpy(self->rxRing[tail].data, data, len);
		__atomic_store_n(&self->rxTail, next, __ATOMIC_RELEASE);
		if (self->rxEvent) self->rxEvent->interruptOccurred(nullptr, nullptr, 0);
	}

	void pumpNextRequest() {
		if (!chan || !__atomic_load_n(&chanUp, __ATOMIC_ACQUIRE)) return;
		if (bm.in_flight || bm.limit_in_flight || bm.keyboard_in_flight >= 0) return;
		if (!bm.sdp_limit_ua) bm.limit_due = 0;
		uint8_t msg[SHENG_BATTMGR_REQUEST_BYTES];
		uint32_t n = sheng_battmgr_next(&bm, msg);
		if (n > 0U) {
			if (wuji_soccp_send(chan, msg, static_cast<uint32_t>(n)) == 0) {
				if (reqTimer) reqTimer->setTimeoutMS(kReqTimeoutMs);
			} else {
				sheng_battmgr_timeout(&bm);
			}
		} else {
			if (reqTimer) reqTimer->cancelTimeout();
		}
	}

	void publishSoccpSnapshot(bool forcePublish = false) {
		ShengBatterySnapshot s = {};
		sheng_battmgr_snapshot(&bm, &s);
		if ((bm.valid >> BmCurrent) & 1U) {
			chargeAvgMa = (chargeAvgMa * 3 + s.current_ma) / 4;
		}
		draining = draining ? (chargeAvgMa < 50) : (chargeAvgMa < -150);
		s.charging = s.charging && !draining;

		setBatteryInstalled(s.present != 0);
		if (s.external_known) {
			setExternalConnected(s.external != 0);
			setExternalChargeCapable(s.external != 0);
			setFlagProp("AppleRawExternalConnected", s.external != 0);
		}
		if (s.external_known && s.status_known) {
			setIsCharging(s.charging != 0);
			setFlagProp("FullyCharged", s.fully_charged != 0);
		}
		setAtCriticalLevel(s.critical != 0);
		setCurrentCapacity(static_cast<unsigned>(s.percent));
		setMaxCapacity(100U);
		setVoltage(static_cast<unsigned>(s.voltage_mv > 0 ? s.voltage_mv : 0));
		setAmperage(s.current_ma);
		if (s.cycles > 0) setCycleCount(static_cast<unsigned>(s.cycles));
		setTimeRemaining(s.charging
		    ? (s.time_to_full_min >= 0 ? s.time_to_full_min : 0xFFFF)
		    : (s.time_to_empty_min >= 0 ? s.time_to_empty_min : 0xFFFF));

		setNumProp("InstantAmperage", s.current_ma);
		if (s.temperature_valid) setNumProp("Temperature", s.temperature);
		if (s.raw_mah > 0) setNumProp("AppleRawCurrentCapacity", s.raw_mah);
		if (s.full_mah > 0) {
			setNumProp("AppleRawMaxCapacity", s.full_mah);
			setNumProp("NominalChargeCapacity", s.full_mah);
		}
		setNumProp("DesignCapacity", s.design_mah > 0 ? s.design_mah : (int)kDesignMah);

		OSDictionary *adapter = OSDictionary::withCapacity(5);
		if (adapter) {
			OSNumber *fam = OSNumber::withNumber(static_cast<unsigned long long>(s.adapter_family), 32);
			if (fam) { adapter->setObject(kIOPMPSAdapterDetailsFamilyKey, fam); fam->release(); }
			if (s.external) {
				OSNumber *w  = OSNumber::withNumber(static_cast<unsigned long long>(s.adapter_watts), 32);
				OSNumber *mv = OSNumber::withNumber(static_cast<unsigned long long>(s.adapter_mv), 32);
				OSNumber *ma = OSNumber::withNumber(static_cast<unsigned long long>(s.adapter_ma), 32);
				if (w)  { adapter->setObject(kIOPMPSAdapterDetailsWattsKey, w); w->release(); }
				if (mv) { adapter->setObject(kIOPMPSAdapterDetailsVoltage, mv); mv->release(); }
				if (ma) { adapter->setObject(kIOPMPSAdapterDetailsAmperageKey, ma); ma->release(); }
			}
			const OSSymbol *key = OSSymbol::withCString(kIOPMPSAdapterDetailsKey);
			if (key) { setPSProperty(key, adapter); key->release(); }
			adapter->release();
		}

		gLastPct     = s.percent;
		gLastMv      = s.voltage_mv;
		gLastMa      = s.current_ma;
		gLastTemp    = s.temperature_valid ? s.temperature : 0;
		gLastExt     = s.external;
		gLastChg     = s.charging;
		gLastWatts   = s.adapter_watts;
		gLastCycles  = s.cycles;
		gSoccpCycles = bm.cycles_done;
		gSoccpNotifs = bm.notifications;
		gSoccpErrs   = bm.errors + bm.timeouts;

		if (!published && !forcePublish &&
		    !(s.charge_known && (s.voltage_mv > 0 || bm.cycles_done >= 1U))) {
			return;
		}
		soccpLive = true;
		gBatStage = 4;
		if (fallbackTimer) fallbackTimer->cancelTimeout();
		if (!published) {
			published = true;
			loggedVolt = (s.voltage_mv > 0);
			loggedExt = (s.external_known != 0);
			loggedStatus = (s.status_known != 0);
			registerService();
			wuji_boot_log("wuji: battery: SOCCP published %d%% %dmV %dmA ext=%d chg=%d %dW%s\r\n",
			              s.percent, s.voltage_mv, s.current_ma, s.external, s.charging, s.adapter_watts,
			              forcePublish ? " (cap-only fallback)" : "");
		} else {
			bool newlyRich = false;
			if (!loggedVolt && s.voltage_mv > 0) { loggedVolt = true; newlyRich = true; }
			if (!loggedExt && s.external_known) { loggedExt = true; newlyRich = true; }
			if (!loggedStatus && s.status_known) { loggedStatus = true; newlyRich = true; }
			if (newlyRich) {
				wuji_boot_log("wuji: battery: SOCCP update %d%% %dmV %dmA ext=%d chg=%d %dW\r\n",
				              s.percent, s.voltage_mv, s.current_ma, s.external, s.charging, s.adapter_watts);
			}
		}
		updateStatus();
	}

	void handleRxWork() {
		static int prevUp = 0;
		int up = __atomic_load_n(&chanUp, __ATOMIC_ACQUIRE);
		if (up != prevUp) {
			prevUp = up;
			if (up) {
				uint8_t enable[SHENG_BATTMGR_ENABLE_BYTES];
				uint32_t enLen = sheng_battmgr_enable_request(enable);
				if (chan && enLen > 0U) {
					(void)wuji_soccp_send(chan, enable, enLen);
				}
				sheng_battmgr_refresh(&bm, 1);
				pumpNextRequest();
			} else if (reqTimer) {
				reqTimer->cancelTimeout();
			}
		}
		bool wantPublish = false;
		while (rxRing) {
			uint32_t head = __atomic_load_n(&rxHead, __ATOMIC_RELAXED);
			uint32_t tail = __atomic_load_n(&rxTail, __ATOMIC_ACQUIRE);
			if (head == tail) break;
			uint32_t len = rxRing[head].len;
			uint8_t local[kRxMaxMsg];
			memcpy(local, rxRing[head].data, len);
			__atomic_store_n(&rxHead, (head + 1U) % kRxRingSlots, __ATOMIC_RELEASE);

			uint32_t beforeCycles = bm.cycles_done;
			int ev = sheng_battmgr_receive(&bm, local, len);
			if (bm.cycles_done != beforeCycles || ev > 0) {
				wantPublish = true;
			}
			pumpNextRequest();
		}
		if (wantPublish) {
			publishSoccpSnapshot();
		}
	}

	void onReqTimeout() {
		uint32_t beforeCycles = bm.cycles_done;
		sheng_battmgr_timeout(&bm);
		if (bm.cycles_done != beforeCycles) {
			publishSoccpSnapshot();
		}
		pumpNextRequest();
	}

	void onPollTimer() {
		if (__atomic_load_n(&chanUp, __ATOMIC_ACQUIRE)) {
			sheng_battmgr_refresh(&bm, (bm.cycles_done % 20U) == 0U ? 1 : 0);
			pumpNextRequest();
		} else if (!soccpLive) {
			pollVadcFallback();
		}
		if (pollTimer) pollTimer->setTimeoutMS(kPollMs);
	}

	void pollVadcFallback() {
		if (soccpLive) return;
		uint32_t mv = 0U;
		if (!vadcReadVphMv(&mv)) {
			gVadcErr++;
			return;
		}
		gVadcOk++;
		uint32_t pct = wuji_vbat_mv_to_percent(mv);
		setBatteryInstalled(true);
		setExternalConnected(false);
		setExternalChargeCapable(false);
		setIsCharging(false);
		setAtCriticalLevel(pct <= 2U);
		setCurrentCapacity(pct);
		setMaxCapacity(100U);
		setVoltage(mv);
		setAmperage(-500);
		setTimeRemaining(0xFFFF);
		setNumProp("Temperature", 3000);
		setNumProp("DesignCapacity", kDesignMah);
		setNumProp("AppleRawCurrentCapacity", (kDesignMah * pct) / 100U);
		setNumProp("AppleRawMaxCapacity", kDesignMah);
		setNumProp("NominalChargeCapacity", kDesignMah);

		gLastPct = (int32_t)pct;
		gLastMv  = (int32_t)mv;
		gLastMa  = -500;
		gBatStage = 2;
		if (!published) {
			published = true;
			registerService();
			wuji_boot_log("wuji: battery: VADC fallback published %u%% (%u mV)\r\n", pct, mv);
		}
		updateStatus();
	}

	static void onRxStatic(OSObject *owner, IOInterruptEventSource *, int) {
		static_cast<WujiBattery *>(owner)->handleRxWork();
	}
	static void onPollStatic(OSObject *owner, IOTimerEventSource *) {
		static_cast<WujiBattery *>(owner)->onPollTimer();
	}
	static void onReqStatic(OSObject *owner, IOTimerEventSource *) {
		static_cast<WujiBattery *>(owner)->onReqTimeout();
	}
	void onFallbackTimer() {
		if (soccpLive) return;
		ShengBatterySnapshot s = {};
		sheng_battmgr_snapshot(&bm, &s);
		if (s.charge_known) {
			publishSoccpSnapshot(true);
			return;
		}
		pollVadcFallback();
	}
	static void onFallbackStatic(OSObject *owner, IOTimerEventSource *) {
		static_cast<WujiBattery *>(owner)->onFallbackTimer();
	}

public:
	bool start(IOService *provider) override {
		if (!IOPMPowerSource::start(provider)) return false;
		gBatStage = 1;
		rxRing = static_cast<RxSlot *>(IOMallocZeroData(sizeof(RxSlot) * kRxRingSlots));
		if (!rxRing) return false;

		sheng_battmgr_init(&bm);
		unsigned qti = 1U;
		PE_parse_boot_argn("wuji-battery-qti", &qti, sizeof(qti));
		bm.qti_ids = (qti != 0U) ? 1U : 0U;

		unsigned sdpMa = 0U;
		PE_parse_boot_argn("usb-sdp-ma", &sdpMa, sizeof(sdpMa));
		if (sdpMa > 0U && sdpMa <= 3000U) {
			bm.sdp_limit_ua = sdpMa * 1000U;
		}

		wl = IOWorkLoop::workLoop();
		if (!wl) return false;
		rxEvent = IOInterruptEventSource::interruptEventSource(this, onRxStatic);
		pollTimer = IOTimerEventSource::timerEventSource(this, onPollStatic);
		reqTimer = IOTimerEventSource::timerEventSource(this, onReqStatic);
		fallbackTimer = IOTimerEventSource::timerEventSource(this, onFallbackStatic);
		if (!rxEvent || !pollTimer || !reqTimer || !fallbackTimer) return false;

		wl->addEventSource(rxEvent);
		wl->addEventSource(pollTimer);
		wl->addEventSource(reqTimer);
		wl->addEventSource(fallbackTimer);
		rxEvent->enable();

		unsigned soccpMode = 2U;
		PE_parse_boot_argn("wuji-battery", &soccpMode, sizeof(soccpMode));
		if (soccpMode >= 2U) {
			wuji_soccp_probe(soccpMode);
			const WujiSoccpClient cb = { soccpStateThunk, soccpRecvThunk };
			chan = wuji_soccp_channel("PMIC_RTR_SOCCP_APPS", 512U, 8U, 0, &cb, this);
		}
		pollTimer->setTimeoutMS(kPollMs);
		fallbackTimer->setTimeoutMS(kFallbackMs);
		return true;
	}
};

OSDefineMetaClassAndStructors(WujiBattery, IOPMPowerSource)

extern "C" void
wuji_battery_start(void)
{
	unsigned enabled = 1U;
	PE_parse_boot_argn("battery", &enabled, sizeof(enabled));
	if (!enabled) return;

	IOPlatformExpert *pe = IOService::getPlatform();
	if (!pe) return;
	WujiBattery *bat = OSTypeAlloc(WujiBattery);
	if (!bat) return;
	if (!bat->init() || !bat->attach(pe) || !bat->start(pe)) {
		bat->detach(pe);
		bat->release();
		return;
	}
	bat->release();
}

extern "C" size_t
wuji_battery_format_diag(char *buf, size_t cap)
{
	if (!buf || cap < 32U) return 0U;
	char sbuf[160] = {};
	(void)wuji_soccp_format_diag(sbuf, sizeof(sbuf));
	int r = snprintf(buf, cap,
	    "BAT st=%d pct=%d%% mv=%d ma=%d temp=%d.%02dC ext=%d chg=%d w=%dW cyc=%d soccp(c=%u n=%u e=%u) vadc(%u/%u) | %s",
	    (int)gBatStage, (int)gLastPct, (int)gLastMv, (int)gLastMa,
	    (int)(gLastTemp / 100), (int)(gLastTemp >= 0 ? (gLastTemp % 100) : ((-gLastTemp) % 100)),
	    (int)gLastExt, (int)gLastChg, (int)gLastWatts, (int)gLastCycles,
	    (unsigned)gSoccpCycles, (unsigned)gSoccpNotifs, (unsigned)gSoccpErrs,
	    (unsigned)gVadcOk, (unsigned)gVadcErr, sbuf);
	return (r > 0) ? ((size_t)r < cap ? (size_t)r : cap - 1U) : 0U;
}
