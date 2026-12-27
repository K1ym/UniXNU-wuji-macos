// SPDX-License-Identifier: BSD-2-Clause-Patent
// When the keyboard comes up and goes away by itself: the rules, and how the panel lies under the desktop. Plain C, so that all of it is tested
// without a Mac (host/auto_test.c); WujiAutoKeyboard.swift asks the system and does what comes out here.
#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

typedef enum { WujiHidden, WujiByHand, WujiByTap } WujiShown;
typedef enum { WujiNoTap, WujiPressed, WujiLifted } WujiTap;
/// Aim: find out what is under the finger. Look: is the focus there now? TakeOver: the keyboard is up already, for another field than before.
typedef enum { WujiNothing, WujiAim, WujiLook, WujiLater, WujiShow, WujiTakeOver, WujiHide } WujiStep;
/// Of the keyboard's field. Gone: the focus is on something that takes no text. Moved: its window has closed, or the focus is in another window, and
/// the latest tap ends with that. Away: the same, in another program. Taken: the tap is known to be on a field of another window than the one that is lost.
typedef enum { WujiFocusStays, WujiFocusGone, WujiFocusMoved, WujiFocusUnknown, WujiFocusTaken, WujiFocusAway } WujiFocus;

typedef struct {
    WujiShown shown;
    int32_t holder;        // the program whose field the keyboard came up for
    WujiTap tap;
    uint32_t number;       // of the latest tap; an answer about another one comes too late
    int32_t program;       // whose text field the tap was on, 0 when that is not known
    bool password;         // ... a field for a password
    bool looked;           // once, and the focus was not there yet
    int gone;              // looks in a row that found the focus gone
    bool secret;           // the keyboard's field is one for a password
    bool voice;            // FN was the last thing touched, and the keyboard came up by itself, for no password
    bool away;             // the system has told that another program came to the front, and the keyboard stayed for `voice`
    bool followed;         // a key came after FN, and the focus has not been seen in the keyboard's window since that was out
    double pressed;        // when, in seconds, by the touch screen's own event
    double tapped;         // when the latest finger landed; 0 unless it is alone, outside the keyboard and lifts soon
    bool touching;
} WujiAuto;

/// Finger down to finger up, to the last answer that still counts, and to the last move of the focus that is the tap's doing.
static const double WujiLongestTap = 0.5, WujiLongestWait = 1.5, WujiLongestMove = 2.5;

static inline void WujiAutoForget(WujiAuto *a) {
    a->tap = WujiNoTap;
    a->password = a->looked = false;
    a->program = 0;
    a->number++;
}

static inline void WujiAutoPutAway(WujiAuto *a) {
    a->shown = WujiHidden;
    a->secret = a->voice = a->away = a->followed = false;
}

/// Whether an answer about this tap still counts.
static inline bool WujiAutoCounts(WujiAuto *a, uint32_t number, double now) {
    if (number != a->number || a->tap == WujiNoTap) return false;
    if (now >= a->pressed && now - a->pressed <= WujiLongestWait) return true;
    WujiAutoForget(a);
    return false;
}

/// A finger went down (`landed`) or up, as WujiTouchScreen.h tells it. A second finger spoils the tap, also a late one or one that is only
/// suspected, and what is left when one lifts starts nothing. With the lift lost, the next finger that lands alone is a new tap.
static inline WujiStep WujiAutoFinger(WujiAuto *a, bool landed, uint32_t down, double when) {
    a->touching = down;
    if (down || when - a->tapped > WujiLongestTap) a->tapped = 0;
    if (down & (down - 1)) {
        WujiAutoForget(a);
    } else if (down) {
        if (!landed) return WujiNothing;
        WujiAutoForget(a);
        if (a->shown == WujiByHand) return WujiNothing;
        a->tap = WujiPressed;
        a->pressed = when;
        return WujiAim;
    } else if (a->tap == WujiPressed) {
        if (when - a->pressed > WujiLongestTap) {
            WujiAutoForget(a);
            return WujiNothing;
        }
        a->tap = WujiLifted;
        return a->program ? WujiLook : WujiNothing;
    }
    return WujiNothing;
}

/// What was under the finger: a text field of this program, or none (0).
static inline WujiStep WujiAutoAimed(WujiAuto *a, uint32_t number, int32_t program, bool password, double now) {
    if (!WujiAutoCounts(a, number, now)) return WujiNothing;
    if (!program) {
        WujiAutoForget(a);
        return WujiNothing;
    }
    a->program = program;
    a->password = password;
    return a->tap == WujiLifted ? WujiLook : WujiNothing;
}

/// The longest tap is over. Still pressed: a long press, unless it was on a password field and the system now keeps the fingers from us.
static inline WujiStep WujiAutoOverdue(WujiAuto *a, uint32_t number, bool secureInput) {
    if (number != a->number || a->tap != WujiPressed) return WujiNothing;
    if (!a->password || !secureInput) {
        WujiAutoForget(a);
        return WujiNothing;
    }
    a->touching = false;   // The missing lift is accounted for, including on the next change of window.
    a->tap = WujiLifted;
    return WujiLook;
}

/// Whether the focus is where the finger was. `keys`: a real keyboard is connected, or that is not certain.
static inline WujiStep WujiAutoLooked(WujiAuto *a, uint32_t number, bool there, bool keys, double now) {
    if (!WujiAutoCounts(a, number, now) || a->tap != WujiLifted || !a->program) return WujiNothing;
    if (!there && !a->looked) {
        a->looked = true;
        return WujiLater;
    }
    const int32_t program = a->program;
    const bool password = a->password;
    WujiAutoForget(a);
    if (!there || (keys && a->shown == WujiHidden)) return WujiNothing;
    a->holder = program;
    a->secret = password;
    a->voice = a->away = a->followed = false;
    const bool up = a->shown == WujiByTap;
    a->shown = WujiByTap;
    a->gone = 0;
    return up ? WujiTakeOver : WujiShow;
}

/// The focus has moved in the program in front, or that has only now come there. Soon after a tap this is the tap's doing, though its field was not
/// known or not the one that got the focus, and then it goes on like a tap on whatever field has the focus.
static inline WujiStep WujiAutoMoved(WujiAuto *a, int32_t front, double now) {
    if (a->shown != WujiHidden || now - a->tapped > WujiLongestMove) return WujiNothing;
    if (a->touching) return WujiLater;
    WujiAutoForget(a);
    a->tap = WujiLifted;
    a->pressed = now;
    a->program = front;
    return WujiLook;
}

/// FN went down. It calls up a program to speak to, whose window may take the focus and give it back only when FN is pressed again. So until something else
/// is touched the keyboard stays wherever the focus goes. `secureInput`: somebody asks for a password.
static inline void WujiAutoFn(WujiAuto *a, bool secureInput) { a->voice = a->shown == WujiByTap && !a->secret && !secureInput; }

/// Something else is touched: a `key`, or anything outside the keyboard. A key goes out at once, wherever the focus is, as from any keyboard. Only when the
/// front program is known to be another one it does not, and the keyboard goes, as it would have without FN.
static inline WujiStep WujiAutoTouched(WujiAuto *a, bool key) {
    if (key) a->tapped = 0;
    if (key && a->away) {
        WujiAutoPutAway(a);
        return WujiHide;
    }
    const WujiStep step = a->voice ? WujiLook : WujiNothing;
    if (a->voice) a->followed = key;
    a->voice = false;
    return step;
}

/// Whether what has the focus in the keyboard's window now is for a password. FN does not keep the keyboard up there.
static inline void WujiAutoSecret(WujiAuto *a, bool secret) {
    a->secret = secret;
    if (secret) a->voice = false;
}

/// Only what a tap brought up goes away by itself. Keys still being typed are never lost to a focus that is only gone, which may also be on its
/// way into the next field. To another program or window they must not go, so that waits for nothing, not even for a tap that brings the keyboard
/// up again there.
static inline WujiStep WujiAutoFocus(WujiAuto *a, WujiFocus focus, bool typing) {
    if (a->voice && (focus == WujiFocusGone || focus == WujiFocusAway)) return WujiNothing;
    if (focus == WujiFocusMoved || focus == WujiFocusAway) WujiAutoForget(a);
    if (a->shown != WujiByTap || focus == WujiFocusUnknown) return WujiNothing;
    if (focus == WujiFocusStays) {
        a->gone = 0;
        return WujiNothing;
    }
    if (focus == WujiFocusGone && (a->tap != WujiNoTap || typing || ++a->gone < 2)) return WujiLater;
    WujiAutoPutAway(a);
    return WujiHide;
}

/// What a look has found. The keys that follow FN go wherever the cursor is, and most only as the finger lifts. With `unsent` ones, now or as the look began,
/// nothing is settled, for the focus may still go or come back: it is looked at again until they are out. What the system itself tells of waits for nothing.
static inline WujiStep WujiAutoSeen(WujiAuto *a, WujiFocus focus, bool typing, bool unsent) {
    if (focus == WujiFocusStays) a->gone = 0;
    if (a->followed && unsent && (focus == WujiFocusStays || focus == WujiFocusMoved || focus == WujiFocusAway)) return WujiLater;
    if (focus == WujiFocusStays) a->followed = false;
    return WujiAutoFocus(a, focus, typing);
}

/// This program is in front now. A tap on a field of another one is off, and so is the keyboard of another one.
static inline WujiStep WujiAutoFront(WujiAuto *a, int32_t program) {
    if (a->program && a->program != program) WujiAutoForget(a);
    a->away = a->shown == WujiByTap && program != a->holder;
    return a->away && !a->voice ? WujiAutoFocus(a, WujiFocusTaken, false) : WujiNothing;
}

/// This program has ended.
static inline WujiStep WujiAutoEnded(WujiAuto *a, int32_t program) {
    if (a->program == program) WujiAutoForget(a);
    return program == a->holder ? WujiAutoFocus(a, WujiFocusTaken, false) : WujiNothing;
}

/// The user, or the unlock settings, showed or hid the keyboard.
static inline void WujiAutoByHand(WujiAuto *a, bool shown) {
    WujiAutoForget(a);
    WujiAutoPutAway(a);
    a->tapped = 0;
    if (shown) a->shown = WujiByHand;
}

typedef enum { WujiOther, WujiTextField, WujiPassword, WujiControl, WujiWindow } WujiKind;

static inline bool WujiIsOneOf(const char *name, const char *const *names) {
    while (*names && strcmp(name, *names)) names++;
    return *names != NULL;
}

/// What an element is, by its role and subrole. A text field is only what is made for editing. A group, a scroll area or a whole page is none,
/// whatever it lets others set: all of an Electron window looks like that until the program is asked to show what is in it. Safari and Chromium
/// both call an editable part of a page AXTextArea.
static inline WujiKind WujiKindOf(const char *role, const char *subrole) {
    static const char *const fields[] = {"AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXTextView", NULL};
    static const char *const controls[] = {"AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXMenuItem", "AXMenuBarItem",
                                           "AXSlider", "AXColorWell", "AXDisclosureTriangle", NULL};
    static const char *const windows[] = {"AXApplication", "AXWindow", "AXSheet", "AXDrawer", NULL};
    if (!strcmp(role, "AXSecureTextField")) return WujiPassword;
    if (WujiIsOneOf(role, fields)) return strcmp(subrole, "AXSecureTextField") ? WujiTextField : WujiPassword;
    return WujiIsOneOf(role, controls) ? WujiControl : WujiIsOneOf(role, windows) ? WujiWindow : WujiOther;
}

typedef enum { WujiNeedsNothing, WujiNeedsAccessibility, WujiNeedsRestart, WujiNeedsInputMonitoring } WujiNeeds;

/// `trusted`: Accessibility is on. `listens`: the system lets this process hear the touch screen. That comes with Accessibility, but a process that
/// was running before (`trustedAtStart` false) is refused until it starts again. Once is enough (`restarted`); refused after that, it is up to the user.
static inline WujiNeeds WujiAutoNeeds(bool trusted, bool listens, bool trustedAtStart, bool restarted) {
    if (!trusted) return WujiNeedsAccessibility;
    if (listens) return WujiNeedsNothing;
    return trustedAtStart || restarted ? WujiNeedsInputMonitoring : WujiNeedsRestart;
}

/// How the panel lies under the desktop when it is turned by so many degrees (CGDisplayRotation): bit 2 swaps the axes, then bit 0 turns x round
/// and bit 1 y. The same numbers as "way" in work/t136/probe. 90 is from scripts/macos/tap.sh, whose taps hit on the tablet; 270 is with the
/// panel's right side up, as the accelerometer has it when wuji-rotated turns there. The five taps of the probe have not been run yet.
static inline int WujiPanelWay(double degrees) {
    static const int ways[4] = {0, 5, 3, 6};
    return ways[(int)(degrees / 90 + 0.5) & 3];
}

/// From the panel to the desktop, both 0 to 1 from the top left.
static inline void WujiPanelPoint(int way, double u, double v, double *x, double *y) {
    *x = way & 4 ? v : u;
    *y = way & 4 ? u : v;
    if (way & 1) *x = 1 - *x;
    if (way & 2) *y = 1 - *y;
}
