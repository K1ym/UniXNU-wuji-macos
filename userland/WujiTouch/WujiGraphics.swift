// SPDX-License-Identifier: BSD-2-Clause-Patent
// The graphics device, asked for before anything is drawn. At login the tablet sometimes gives a program none, and then never for as long as it
// runs: whatever AppKit draws a second time comes out empty, and of the keyboard only the glass is left. Starting over gets one.

import Foundation
import Metal

enum WujiGraphics {
    /// Kept: while one connection is open the next ones of this program get the same addresses, and those are what fails.
    nonisolated(unsafe) private static var device: MTLDevice?
    private static let count = "WUJI_TOUCH_STARTS"

    /// Call first thing in main. After `most` new starts it goes on without, as there may be none at all.
    static func startOverIfNone(most: Int32 = 5) {
        device = MTLCreateSystemDefaultDevice()
        let starts = getenv(count).map { atoi($0) } ?? 0
        if starts > 0 || device == nil { NSLog("wuji-touch: graphics device: %d, started over: %d", device == nil ? 0 : 1, starts) }
        guard device == nil, starts < most, let path = Bundle.main.executablePath else { return }
        setenv(count, "\(starts + 1)", 1)
        execv(path, CommandLine.unsafeArgv)
        NSLog("wuji-touch: could not start over: %d", errno)
    }
}
