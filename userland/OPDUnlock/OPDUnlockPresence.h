// SPDX-License-Identifier: BSD-2-Clause-Patent
// How the unlock window tells the rest of the system that it is on screen: the state of one Darwin
// notification, renewed every second. Closing, crashing or never loading all look the same to a reader:
// the time stops. Read by WujiTouch --login-window (its keyboard steps aside) and by opd-unlock-guard.sh.
// Plain C: the plugin, WujiTouch's bridging header and the host tests all include it.
#pragma once
#include <stdbool.h>
#include <stdint.h>

#define OPD_PRESENCE_NAME "org.unixnu.opdunlock.visible"
enum { OPDPresenceSeconds = 3 };

/// Wall clock seconds; then whether every display is asleep, so that nobody can see it; then, lowest, whether
/// somebody has tried to unlock.
static inline uint64_t OPDPresenceState(uint64_t epoch, bool asleep, bool tried) {
    return epoch << 2 | (asleep ? 2u : 0u) | (tried ? 1u : 0u);
}

static inline bool OPDPresenceIsFresh(uint64_t state, uint64_t epoch) {
    const uint64_t at = state >> 2;
    return at != 0 && epoch <= at + OPDPresenceSeconds && at <= epoch + OPDPresenceSeconds;
}
