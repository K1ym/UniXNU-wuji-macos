// SPDX-License-Identifier: BSD-2-Clause-Patent
// Turns the tablet's own screen the way the Displays settings do (MonitorPanel), as rotate.js proved on the tablet.

import CoreGraphics
import Foundation

enum WujiRotation {
    /// The tablet's own display, whichever is the main one: the built-in one, else the one with our EDID's vendor "UNX". The rule of wuji-rotated.m.
    static func innerDisplay() -> CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return nil }
        let online = ids.prefix(Int(count))
        return online.first { CGDisplayIsBuiltin($0) != 0 } ?? online.first { CGDisplayVendorNumber($0) == 0x55D8 }
    }

    /// A quarter turn on. False when the tablet's own display cannot be found or turned.
    @MainActor
    static func turnInnerDisplay() -> Bool {
        Bundle(path: "/System/Library/PrivateFrameworks/MonitorPanel.framework")?.load()
        guard let inner = innerDisplay(),
              let manager = (NSClassFromString("MPDisplayMgr") as? NSObject.Type)?.init(),
              manager.responds(to: NSSelectorFromString("displays")),
              let displays = manager.value(forKey: "displays") as? [NSObject],
              let display = displays.first(where: { ($0.value(forKey: "displayID") as? NSNumber)?.uint32Value == inner }),
              display.responds(to: NSSelectorFromString("setOrientation:")),
              let now = (display.value(forKey: "orientation") as? NSNumber)?.intValue else { return false }
        display.setValue(NSNumber(value: (now + 90) % 360), forKey: "orientation")
        return true
    }
}
