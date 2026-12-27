// SPDX-License-Identifier: BSD-2-Clause-Patent
// Only the tip switches of the built-in touch screen are ever queued to this process. A position is read when WujiTouchSpot asks for it, once.
#include "WujiTouchScreen.h"
#include <Carbon/Carbon.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/hid/IOHIDKeys.h>
#include <IOKit/hid/IOHIDManager.h>
#include <IOKit/hidsystem/IOHIDLib.h>
#include <mach/mach_time.h>

enum { kDesktopPage = 0x01, kKeyboard = 0x06, kX = 0x30, kY = 0x31, kDigitizerPage = 0x0D, kTouchScreen = 0x04, kTip = 0x42, kMostFingers = 32 };

typedef struct {
    IOHIDElementRef tip, x, y;
} Finger;

static IOHIDManagerRef manager;
static WujiTouchHandler handler;
static IOHIDDeviceRef screen;
static CFArrayRef elements;   // of the screen; keeps those in `finger`
static Finger finger[kMostFingers];
static int fingers;
static uint32_t down;           // a bit for each finger that was on the screen at the last event
static IOHIDValueRef landing;   // while the handler runs

static CFMutableDictionaryRef usage(CFMutableDictionaryRef into, CFStringRef pageKey, int page, CFStringRef usageKey, int use) {
    const CFNumberRef a = CFNumberCreate(NULL, kCFNumberIntType, &page), b = CFNumberCreate(NULL, kCFNumberIntType, &use);
    CFDictionarySetValue(into, pageKey, a);
    CFDictionarySetValue(into, usageKey, b);
    CFRelease(a);
    CFRelease(b);
    return into;
}

static CFMutableDictionaryRef empty(void) {
    return CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
}

static bool is(IOHIDElementRef element, uint32_t page, uint32_t use) {
    return IOHIDElementGetUsagePage(element) == page && IOHIDElementGetUsage(element) == use;
}

static bool same(IOHIDElementRef a, IOHIDElementRef b) { return IOHIDElementGetCookie(a) == IOHIDElementGetCookie(b); }

/// What an element holds now, and since when.
static bool holds(IOHIDElementRef element, CFIndex *value, uint64_t *since) {
    IOHIDValueRef now = NULL;
    if (IOHIDDeviceGetValue(screen, element, &now) != kIOReturnSuccess || !now) return false;
    *value = IOHIDValueGetIntegerValue(now);
    *since = IOHIDValueGetTimeStamp(now);
    return true;
}

static void forget(void) {
    if (elements) CFRelease(elements);
    elements = NULL;
    screen = NULL;
    fingers = 0;
    down = 0;
}

static void came(void *context, IOReturn result, void *sender, IOHIDDeviceRef device) {
    (void)context, (void)result, (void)sender;
    const CFTypeRef builtIn = IOHIDDeviceGetProperty(device, CFSTR("Built-In"));
    if (!builtIn || !CFEqual(builtIn, kCFBooleanTrue)) return;   // another screen's touches are not on ours
    forget();
    screen = device;
    elements = IOHIDDeviceCopyMatchingElements(device, NULL, kIOHIDOptionsTypeNone);
    for (CFIndex i = 0; elements && i < CFArrayGetCount(elements) && fingers < kMostFingers; i++) {
        Finger f = {(IOHIDElementRef)CFArrayGetValueAtIndex(elements, i), NULL, NULL};
        if (!is(f.tip, kDigitizerPage, kTip)) continue;
        const IOHIDElementRef parent = IOHIDElementGetParent(f.tip);
        const CFArrayRef parts = parent ? IOHIDElementGetChildren(parent) : NULL;
        for (CFIndex k = 0; parts && k < CFArrayGetCount(parts); k++) {
            const IOHIDElementRef part = (IOHIDElementRef)CFArrayGetValueAtIndex(parts, k);
            if (is(part, kDesktopPage, kX)) f.x = part;
            if (is(part, kDesktopPage, kY)) f.y = part;
        }
        if (f.x && f.y) finger[fingers++] = f;
    }
}

static void went(void *context, IOReturn result, void *sender, IOHIDDeviceRef device) {
    (void)context, (void)result, (void)sender;
    if (device == screen) forget();
}

static void changed(void *context, IOReturn result, void *sender, IOHIDValueRef value) {
    (void)context, (void)result, (void)sender;
    const IOHIDElementRef tip = IOHIDValueGetElement(value);
    if (!screen || IOHIDElementGetDevice(tip) != screen || !is(tip, kDigitizerPage, kTip)) return;
    uint32_t mine = 0, now = 0;
    bool sure = true;
    for (int i = 0; i < fingers; i++) {
        CFIndex touches;
        uint64_t since;
        if (same(finger[i].tip, tip)) mine = 1u << i;
        if (!holds(finger[i].tip, &touches, &since)) sure = false;
        else if (touches) now |= 1u << i;
    }
    const bool landed = IOHIDValueGetIntegerValue(value) != 0;
    // Only this finger may be another than at the last event. If not, more events are waiting, or some were lost.
    sure = sure && mine && now == (landed ? down | mine : down & ~mine);
    down = now;
    static mach_timebase_info_data_t base;
    if (!base.denom) mach_timebase_info(&base);
    landing = landed ? value : NULL;
    handler(landed, sure ? now : UINT32_MAX, (double)IOHIDValueGetTimeStamp(value) * base.numer / base.denom / 1e9);
    landing = NULL;
}

bool WujiTouchSpot(double *u, double *v) {
    if (!landing) return false;
    const IOHIDElementRef tip = IOHIDValueGetElement(landing);
    const uint64_t landed = IOHIDValueGetTimeStamp(landing);
    int i = 0;
    while (i < fingers && !same(finger[i].tip, tip)) i++;
    if (i == fingers) return false;
    CFIndex held;
    uint64_t since;
    // Changed after the landing: moved on, or the place in the report is another finger's by now. An axis that did not change keeps its old time.
    if (!holds(tip, &held, &since) || !held || since > landed) return false;
    const IOHIDElementRef axis[2] = {finger[i].x, finger[i].y};
    double place[2];
    for (int k = 0; k < 2; k++) {
        const CFIndex most = IOHIDElementGetLogicalMax(axis[k]);
        // Asking and reading are two steps, so secure input can still come on in between. What was read is dropped then, below.
        if (IsSecureEventInputEnabled() || !holds(axis[k], &held, &since) || since > landed || most <= 0) return false;
        place[k] = (double)held / (double)most;
    }
    if (IsSecureEventInputEnabled()) return false;
    *u = place[0];
    *v = place[1];
    return true;
}

bool WujiTouchAllowed(void) { return IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted; }
void WujiTouchAskUser(void) { IOHIDRequestAccess(kIOHIDRequestTypeListenEvent); }

int WujiTouchStart(WujiTouchHandler h) {
    WujiTouchStop();
    // Opening the device would make the system ask the user by itself.
    if (!WujiTouchAllowed()) return kIOReturnNotPermitted;
    handler = h;
    manager = IOHIDManagerCreate(NULL, kIOHIDOptionsTypeNone);
    if (!manager) return kIOReturnNoMemory;
    const CFMutableDictionaryRef device = usage(empty(), CFSTR(kIOHIDDeviceUsagePageKey), kDigitizerPage, CFSTR(kIOHIDDeviceUsageKey), kTouchScreen);
    const CFMutableDictionaryRef tips = usage(empty(), CFSTR(kIOHIDElementUsagePageKey), kDigitizerPage, CFSTR(kIOHIDElementUsageKey), kTip);
    IOHIDManagerSetDeviceMatching(manager, device);
    IOHIDManagerSetInputValueMatching(manager, tips);   // before the callback, or every movement would be queued to us
    CFRelease(device);
    CFRelease(tips);
    IOHIDManagerRegisterDeviceMatchingCallback(manager, came, NULL);
    IOHIDManagerRegisterDeviceRemovalCallback(manager, went, NULL);
    IOHIDManagerRegisterInputValueCallback(manager, changed, NULL);
    IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), kCFRunLoopCommonModes);
    const IOReturn result = IOHIDManagerOpen(manager, kIOHIDOptionsTypeNone);
    if (result != kIOReturnSuccess) WujiTouchStop();
    return result;
}

void WujiTouchStop(void) {
    if (!manager) return;
    IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), kCFRunLoopCommonModes);
    IOHIDManagerClose(manager, kIOHIDOptionsTypeNone);
    CFRelease(manager);
    manager = NULL;
    forget();
}

WujiKeyboard WujiKeyboardConnected(void) {
    io_iterator_t all = IO_OBJECT_NULL;
    const CFMutableDictionaryRef keyboards = IOServiceMatching(kIOHIDDeviceKey);
    if (!keyboards) return WujiKeyboardUnsure;
    usage(keyboards, CFSTR(kIOHIDDeviceUsagePageKey), kDesktopPage, CFSTR(kIOHIDDeviceUsageKey), kKeyboard);
    if (IOServiceGetMatchingServices(kIOMainPortDefault, keyboards, &all) != KERN_SUCCESS) return WujiKeyboardUnsure;   // which releases the dictionary
    WujiKeyboard found = WujiKeyboardNone;
    for (io_service_t one; (one = IOIteratorNext(all)); IOObjectRelease(one)) {
        // The tablet's own buttons are "SPI" or "Virtual", our own keyboard says nothing.
        const CFTypeRef transport = IORegistryEntryCreateCFProperty(one, CFSTR(kIOHIDTransportKey), NULL, 0);
        if (!transport) continue;
        if (CFGetTypeID(transport) == CFStringGetTypeID() &&
            (CFEqual(transport, CFSTR("USB")) || CFStringHasPrefix((CFStringRef)transport, CFSTR("Bluetooth")))) found = WujiKeyboardReal;   // "BluetoothLowEnergy" too
        CFRelease(transport);
    }
    if (found == WujiKeyboardNone && !IOIteratorIsValid(all)) found = WujiKeyboardUnsure;   // something was plugged in or out meanwhile
    IOObjectRelease(all);
    return found;
}
