// SPDX-License-Identifier: BSD-2-Clause-Patent
// The tablet's touch screen as far as the keyboard has to know it, and whether a real keyboard is connected.
#pragma once
#include <stdbool.h>
#include <stdint.h>

/// A finger landed or lifted, at `when` in the seconds of CACurrentMediaTime. `down`: a bit for each finger on the screen now; every bit when that
/// is not certain, as a finger could not be read or more has happened than was heard of yet.
typedef void (*WujiTouchHandler)(bool landed, uint32_t down, double when);

/// Input Monitoring. Asking shows the system's window.
bool WujiTouchAllowed(void);
void WujiTouchAskUser(void);

/// Calls the handler on the main thread until WujiTouchStop. Never asks the user: without the permission, kIOReturnNotPermitted.
int WujiTouchStart(WujiTouchHandler _Nonnull handler);
void WujiTouchStop(void);

/// Only inside the handler, when a finger landed: where, 0 to 1 along the panel's own axes. False while a password is being typed, and when
/// the finger has moved on already.
bool WujiTouchSpot(double *_Nonnull u, double *_Nonnull v);

typedef enum { WujiKeyboardNone, WujiKeyboardReal, WujiKeyboardUnsure } WujiKeyboard;
/// By USB or Bluetooth. shortcut: the receiver of a mouse that also claims to be a keyboard counts as one, tell them apart when somebody has one.
WujiKeyboard WujiKeyboardConnected(void);
