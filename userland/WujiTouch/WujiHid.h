// SPDX-License-Identifier: BSD-2-Clause-Patent
// Swift bridging header. notify.h, the PIN screen's sign of life, the mobile network's menu, the keyboard that comes up by itself, the FN key; and IOKit exports these two without a public header; vkbd-test.c uses the same pair.
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <notify.h>
#include <time.h>
#import "../OPDInputMethod/OPDRimeBridge.h"
#include "../OPDUnlock/OPDUnlockPresence.h"
#include "WujiAutoKeyboard.h"
#include "WujiCellMenu.h"
#include "WujiFnKey.h"
#include "WujiTouchScreen.h"

CF_ASSUME_NONNULL_BEGIN
CF_IMPLICIT_BRIDGING_ENABLED
typedef struct CF_BRIDGED_TYPE(id) __IOHIDUserDevice *IOHIDUserDeviceRef;
extern IOHIDUserDeviceRef _Nullable IOHIDUserDeviceCreateWithOptions(CFAllocatorRef _Nullable, CFDictionaryRef, IOOptionBits);
extern IOReturn IOHIDUserDeviceHandleReport(IOHIDUserDeviceRef, const uint8_t *report, CFIndex length);
CF_IMPLICIT_BRIDGING_DISABLED
CF_ASSUME_NONNULL_END
