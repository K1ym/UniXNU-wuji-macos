// SPDX-License-Identifier: BSD-2-Clause-Patent
// macOS 27.3 (26C5035r) pure-integer stub for wuji_accel_service.h.
// Full IOHIDEventService accel/gyro/orientation services are iPadOS-only for now;
// this keeps wuji_hid_input, wuji_hw_probes_io, wuji_input_hw, wuji_sns_imu, and
// wuji_usb_cdc linked cleanly without FP/SIMD or IOHIDEventService dependencies.
#include <stddef.h>
#include <stdint.h>

#include <libkern/libkern.h>

#include "wuji_accel_service.h"

namespace {
volatile int32_t gOrient = WUJI_ORIENT_PORTRAIT;
volatile int32_t gLiveMode = 1;
}

extern "C" {

void wuji_accel_static_init_macos_stub(void) __asm__("__GLOBAL__sub_I_wuji_accel_service.cpp");
void
wuji_accel_static_init_macos_stub(void)
{
}

void
wuji_accel_start(void)
{
}

int
wuji_accel_set_orientation(int orient)
{
	if (!wuji_accel_orient_valid(orient)) {
		return -22;
	}
	__atomic_store_n(&gLiveMode, 0, __ATOMIC_RELEASE);
	__atomic_store_n(&gOrient, (int32_t)orient, __ATOMIC_RELEASE);
	return 0;
}

int
wuji_accel_cycle_orientation(void)
{
	int cur = __atomic_load_n(&gOrient, __ATOMIC_ACQUIRE);
	int next = wuji_accel_next_orient(cur);
	__atomic_store_n(&gLiveMode, 0, __ATOMIC_RELEASE);
	__atomic_store_n(&gOrient, (int32_t)next, __ATOMIC_RELEASE);
	return next;
}

int
wuji_accel_get_orientation(void)
{
	return (int)__atomic_load_n(&gOrient, __ATOMIC_ACQUIRE);
}

size_t
wuji_accel_format_status(char *buf, size_t cap)
{
	if (!buf || cap == 0U) {
		return 0U;
	}
	int ori = (int)__atomic_load_n(&gOrient, __ATOMIC_ACQUIRE);
	int n = snprintf(buf, cap, "rot: stub(macos27) ori=%d(%s)", ori, wuji_accel_orient_name(ori));
	if (n <= 0) {
		buf[0] = '\0';
		return 0U;
	}
	return (size_t)n >= cap ? (cap - 1U) : (size_t)n;
}

void
wuji_accel_set_live_sample_mg(int32_t x_mg, int32_t y_mg, int32_t z_mg)
{
	(void)x_mg;
	(void)y_mg;
	(void)z_mg;
}

void
wuji_accel_feed_live_mg(int32_t gx, int32_t gy, int32_t gz)
{
	(void)gx;
	(void)gy;
	(void)gz;
}

void
wuji_accel_push_live_fixed16(int32_t fx, int32_t fy, int32_t fz, uint64_t ts)
{
	(void)fx;
	(void)fy;
	(void)fz;
	(void)ts;
}

void
wuji_accel_set_live_orient(int orient)
{
	if (__atomic_load_n(&gLiveMode, __ATOMIC_ACQUIRE) != 0 && wuji_accel_orient_valid(orient)) {
		__atomic_store_n(&gOrient, (int32_t)orient, __ATOMIC_RELEASE);
	}
}

void
wuji_accel_set_live_mode(bool on)
{
	__atomic_store_n(&gLiveMode, on ? 1 : 0, __ATOMIC_RELEASE);
}

bool
wuji_accel_is_live_mode(void)
{
	return __atomic_load_n(&gLiveMode, __ATOMIC_ACQUIRE) != 0;
}

void
wuji_accel_set_rate_cb(WujiSensorRateCb cb, void *ctx)
{
	(void)cb;
	(void)ctx;
}

void
wuji_gyro_push_live_fixed16(int32_t gx, int32_t gy, int32_t gz, uint64_t ts)
{
	(void)gx;
	(void)gy;
	(void)gz;
	(void)ts;
}

void
wuji_gyro_set_rate_cb(WujiSensorRateCb cb, void *ctx)
{
	(void)cb;
	(void)ctx;
}

size_t
wuji_gyro_format_status(char *buf, size_t cap)
{
	if (!buf || cap == 0U) {
		return 0U;
	}
	int n = snprintf(buf, cap, "gyro: stub(macos27)");
	if (n <= 0) {
		buf[0] = '\0';
		return 0U;
	}
	return (size_t)n >= cap ? (cap - 1U) : (size_t)n;
}

}
