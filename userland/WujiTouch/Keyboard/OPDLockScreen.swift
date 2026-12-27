// SPDX-License-Identifier: BSD-2-Clause-Patent
// Puts windows above the lock screen, in a window server space of our own. The calls are private
// (SkyLight); their arguments are as in the open source SkyLightWindow, boring.notch and CGSInternal.

import AppKit

enum OPDLockScreen {
    /// The level Notification Center has on the lock screen; the lock screen itself is at 300.
    private static let spaceLevel: Int32 = 400

    /// Makes the space and returns what moves a window into it. Nil, with a line in the log, when the system has no such calls.
    @MainActor
    static func makeWindowPlacer() -> (@MainActor (NSWindow) -> Void)? {
        guard let sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW),
              let connectionSymbol = dlsym(sky, "SLSMainConnectionID"),
              let createSymbol = dlsym(sky, "SLSSpaceCreate"),
              let levelSymbol = dlsym(sky, "SLSSpaceSetAbsoluteLevel"),
              let showSymbol = dlsym(sky, "SLSShowSpaces"),
              let moveSymbol = dlsym(sky, "SLSSpaceAddWindowsAndRemoveFromSpaces") else {
            NSLog("wuji-touch: no keyboard on the lock screen, SkyLight lacks a function")
            return nil
        }
        let mainConnection = unsafeBitCast(connectionSymbol, to: (@convention(c) () -> Int32).self)
        let createSpace = unsafeBitCast(createSymbol, to: (@convention(c) (Int32, Int, CFDictionary?) -> UInt64).self)
        let setLevel = unsafeBitCast(levelSymbol, to: (@convention(c) (Int32, UInt64, Int32) -> Int32).self)
        let showSpaces = unsafeBitCast(showSymbol, to: (@convention(c) (Int32, CFArray) -> Void).self)
        let moveWindows = unsafeBitCast(moveSymbol, to: (@convention(c) (Int32, UInt64, CFArray, Int32) -> Int32).self)

        let connection = mainConnection()
        let space = createSpace(connection, 1, nil)   // with 1, Finder draws no desktop icons in it
        guard space != 0 else {
            NSLog("wuji-touch: no keyboard on the lock screen, the space was refused")
            return nil
        }
        let levelResult = setLevel(connection, space, spaceLevel)
        showSpaces(connection, [NSNumber(value: space)] as CFArray)
        NSLog("wuji-touch: lock screen space made, level result %d", levelResult)

        return { window in
            let result = moveWindows(connection, space, [NSNumber(value: window.windowNumber)] as CFArray, 7)   // 7: out of every other space
            if result != 0 { NSLog("wuji-touch: a window stayed below the lock screen: %d", result) }
        }
    }

    /// Whether this lock goes on to the login window, where the PIN screen is. Once a lock: the switch takes seconds, and asking again meanwhile stacks login windows.
    struct Handover {
        private(set) var done = false
        mutating func begin(pinScreenOn: Bool, locked: Bool, onConsole: Bool) -> Bool {
            guard pinScreenOn, locked, onConsole, !done else { return false }
            done = true
            return true
        }
        mutating func unlocked() { done = false }
    }

    static func isLocked(_ session: [String: Any]? = CGSessionCopyCurrentDictionary() as? [String: Any]) -> Bool {
        session?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    /// False once another session has the display. Unknown counts as true, as in the original.
    static func isOnConsole(_ session: [String: Any]? = CGSessionCopyCurrentDictionary() as? [String: Any]) -> Bool {
        session?[kCGSessionOnConsoleKey as String] as? Bool ?? true
    }

    /// What this session can say about itself. Away: another one has the display, and nothing of ours is to be seen. Unknown is not unlocked.
    enum Sight { case locked, unlocked, away, unknown }

    static func sight(_ session: [String: Any]? = CGSessionCopyCurrentDictionary() as? [String: Any]) -> Sight {
        guard let session else { return .unknown }
        return !isOnConsole(session) ? .away : isLocked(session) ? .locked : .unlocked
    }

    /// The docked frame moved up: the password field, name and picture are in the lowest 200 pt, the clock near the top.
    static func keyboardFrame(docked: NSRect, visible vf: NSRect) -> NSRect {
        var frame = docked
        frame.origin.y = min(docked.minY + 194, vf.maxY - frame.height - 6)
        return frame
    }
}
