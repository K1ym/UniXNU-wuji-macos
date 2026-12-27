// SPDX-License-Identifier: BSD-2-Clause-Patent
// The tap under the finger when a key goes down.

import Foundation

@MainActor
enum WujiKeyTap {
    private static let key = "KbdHaptic"
    static var isOn = UserDefaults.standard.object(forKey: key) as? Bool ?? true { didSet { UserDefaults.standard.set(isOn, forKey: key) } }

    /// The strong one of the three. What the kernel refuses (too soon after the last, display off, about to sleep) is not tried again: a late tap is worse
    /// than none. nil: this kernel has no motor to offer. Never write 0, it turns the motors off until the next start.
    static var tap: (() -> Void)? = {
        var mib = [Int32](repeating: 0, count: 4), n = mib.count
        guard sysctlnametomib("kern.wuji_haptic", &mib, &n) == 0 else { return nil }
        return {
            var strong = UInt8(ascii: "3")
            _ = sysctlbyname("kern.wuji_haptic", nil, nil, &strong, 1)
        }
    }()

    static func play() { if isOn { tap?() } }
}
