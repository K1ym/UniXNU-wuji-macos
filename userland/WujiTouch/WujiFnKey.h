// SPDX-License-Identifier: BSD-2-Clause-Patent
// The keyboard's FN key: when FN must go up again; and which key switches the input source.
// Plain C with nothing of the system in it: work/t241/host/fn_test.c tries the orders on Linux.
#pragma once
#include <stdbool.h>

#define WujiFnTapped 0.06     // FN is down for so long at least, however short the tap
#define WujiFnLongest 120.0   // and at most, for a finger that never seems to leave: twice the minute a spoken passage takes
#define WujiFnRetry 0.2       // between tries, when the system did not take the release

/// What FN counts as after a report of it, and the seconds until it must be let go of (again).
typedef struct { bool down; double seconds; } WujiFnState;

/// A report that failed may have arrived all the same: FN then counts as down, and a press goes up at once.
static inline WujiFnState WujiFnSent(bool press, bool taken, double seconds) {
    return (WujiFnState){press || !taken, !press ? WujiFnRetry : taken ? seconds : 0};
}

/// The finger leaves, or another key is next, `held` seconds after FN went down: how much longer FN stays down.
static inline double WujiFnStill(double held) { return held < WujiFnTapped ? WujiFnTapped - held : 0; }

typedef enum { WujiSwitchByName, WujiSwitchByGlobe, WujiSwitchToLast, WujiSwitchToNext } WujiSwitch;

/// Which key switches the input source, or none: by its name then. `job` is what the system has Globe set to, AppleFnUsageType: 0 nothing, 1 switching,
/// 2 emoji, 3 dictation; -1 when that cannot be read, and then Globe is tried until it once has changed nothing (`globeFailed`).
/// `last`, `next`: the system's shortcuts are on, Control+Space to the source used before and Control+Option+Space to the next in the menu. One that is off
/// would type into the document. The first only goes back and forth between two.
static inline WujiSwitch WujiHowToSwitch(int job, bool globeFailed, bool last, bool next, int sources) {
    const WujiSwitch key = next ? WujiSwitchToNext : last && sources <= 2 ? WujiSwitchToLast : WujiSwitchByName;
    return job == 1 || (job < 0 && !globeFailed) ? WujiSwitchByGlobe : key;
}
