// SPDX-License-Identifier: BSD-2-Clause-Patent
// Turns key states into HID reports. Replaces OPDHidBridge.mm: the reports go to a user-space
// virtual keyboard, not to a kernel control device. The class keeps its name for the key view.

import Foundation

final class OPDTouchBridge: @unchecked Sendable {   // every stored variable is touched on `queue` only
    typealias Transport = ([UInt8]) -> IOReturn

    static let keyboardReportID: UInt8 = 1
    static let consumerReportID: UInt8 = 2
    static let fnReportID: UInt8 = 3
    static let watchdogSec = 3.0
    private static let retrySec = 0.2
    private static let consumerHoldSec = 0.018

    private let queue = DispatchQueue(label: "org.unixnu.wuji-touch.hid", qos: .userInteractive)
    private let open: () -> Transport?
    private var transport: Transport?
    private var keysDown = false
    private var consumerDown = false
    private var timer: DispatchSourceTimer?
    private var fnDown = false
    private var fnSince = DispatchTime.now()
    private var fnTimer: DispatchSourceTimer?
    private var fnSent = 0, fnFailed = 0
    private var signals: [DispatchSourceSignal] = []

    init(open: @escaping () -> Transport?) {
        self.open = open
    }

    /// Makes the virtual keyboard if there is none yet, and releases whatever an earlier run left down.
    @discardableResult
    func connect() -> Bool {
        queue.sync {
            if transport == nil {
                transport = open()
                if transport == nil {
                    NSLog("wuji-touch: the virtual keyboard was refused")
                } else {
                    keysDown = true
                    consumerDown = true
                    releaseAll()
                    fnDown = true
                    liftFn()
                }
            }
            return transport != nil
        }
    }

    /// The whole keyboard state. Anything held is let go after `watchdogSec` without another call.
    @discardableResult
    func sendKeyStateMods(_ mods: UInt8, keys: [UInt8]) -> Bool {
        queue.sync {
            if mods == 0 && keys.isEmpty { return releaseAll() }
            guard endFn() else { return false }   // with FN down it would be another key
            keysDown = true
            let six = Array((keys + [UInt8](repeating: 0, count: 6)).prefix(6))
            guard send([Self.keyboardReportID, mods, 0] + six) else {
                releaseAll()   // the state is unknown now
                return false
            }
            arm(after: Self.watchdogSec)
            return true
        }
    }

    @discardableResult
    func sendConsumerTap(_ usage: UInt16) -> Bool {
        queue.sync {
            guard endFn(), releaseConsumer() else { return false }
            consumerDown = true
            let pressed = send([Self.consumerReportID, UInt8(usage & 0xff), UInt8(usage >> 8)])
            queue.asyncAfter(deadline: .now() + (pressed ? Self.consumerHoldSec : 0)) { [self] in
                if !releaseConsumer() { arm(after: Self.retrySec) }
            }
            return pressed
        }
    }

    @discardableResult
    func clearAllKeys() -> Bool {
        queue.sync {
            let fnIsUp = liftFn()
            return releaseAll() && fnIsUp
        }
    }

    /// FN goes down, and up again after `seconds` by itself, whatever becomes of the finger, the screen or the main thread.
    /// Not while a key is down: the two together would be another key.
    @discardableResult
    func pressFn(for seconds: Double = WujiFnLongest) -> Bool {
        guard connect() else { return false }
        return queue.sync {
            let pressed = !keysDown && releaseConsumer() && endFn() && sendFn(true, for: seconds)
            if pressed { fnSent += 1 } else { fnFailed += 1 }
            if pressed { fnSince = .now() }
            NSLog("wuji-touch: fn sent %d, failed %d", fnSent, fnFailed)
            return pressed
        }
    }

    /// The finger has left FN. After a very short tap FN stays down a moment longer.
    func releaseFn() {
        queue.sync {
            guard fnDown else { return }
            let more = fnStill
            if more > 0 { liftFn(after: more) } else { liftFn() }
        }
    }

    /// Releases the keys before launchd's SIGTERM ends the process, even while the main thread is busy.
    func releaseKeysOnExitSignals() {
        for number in [SIGTERM, SIGINT, SIGHUP] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler { [self] in
                releaseForGood()
                _exit(0)
            }
            source.resume()
            signals.append(source)
        }
    }

    /// Before the process ends in any other way.
    func releaseBeforeExit() { queue.sync { releaseForGood() } }

    // MARK: - On `queue`

    /// No timer gets its turn after this, so what the system does not take is sent again here, for half a second at most.
    private func releaseForGood() {
        guard transport != nil else { return }
        for _ in 0..<10 {
            let fnIsUp = liftFn()
            if releaseAll() && fnIsUp { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
        NSLog("wuji-touch: ending with keys down: %d, globe: %d, fn: %d; the system did not take the release, see above", keysDown ? 1 : 0, consumerDown ? 1 : 0, fnDown ? 1 : 0)
    }

    private func send(_ report: [UInt8]) -> Bool {
        guard let transport else { return false }
        let result = transport(report)
        if result != kIOReturnSuccess {
            NSLog("wuji-touch: report %d failed: 0x%x", Int(report[0]), UInt32(bitPattern: result))
        }
        return result == kIOReturnSuccess
    }

    private func releaseConsumer() -> Bool {
        if consumerDown && send([Self.consumerReportID, 0, 0]) { consumerDown = false }
        return !consumerDown
    }

    private var fnStill: Double { WujiFnStill(Double(DispatchTime.now().uptimeNanoseconds - fnSince.uptimeNanoseconds) / 1e9) }

    /// FN goes up because another key is next: not before a tap has had its shortest time.
    /// shortcut: the caller waits here, the main thread too, for 0.06 s at most; a queue of its own if anything longer is ever to be waited for.
    private func endFn() -> Bool {
        if fnDown { Thread.sleep(forTimeInterval: fnStill) }
        return liftFn()
    }

    /// True when FN is up; if not, the timer tries again.
    @discardableResult
    private func liftFn() -> Bool { !fnDown || sendFn(false) }

    private func sendFn(_ press: Bool, for seconds: Double = 0) -> Bool {
        let taken = send([Self.fnReportID, press ? 1 : 0])
        let now = WujiFnSent(press, taken, seconds)
        fnDown = now.down
        fnTimer?.cancel()
        fnTimer = nil
        if now.down { liftFn(after: now.seconds) }
        return taken
    }

    private func liftFn(after seconds: Double) {
        fnTimer?.cancel()
        let next = DispatchSource.makeTimerSource(queue: queue)
        next.schedule(deadline: .now() + seconds)
        next.setEventHandler { [weak self] in self?.liftFn() }
        next.resume()
        fnTimer = next
    }

    @discardableResult
    private func releaseAll() -> Bool {
        timer?.cancel()
        timer = nil
        guard transport != nil else { return false }
        if keysDown && send([Self.keyboardReportID] + [UInt8](repeating: 0, count: 8)) { keysDown = false }
        if releaseConsumer() && !keysDown { return true }
        arm(after: Self.retrySec)   // a lost release would leave the key repeating: keep trying
        return false
    }

    private func arm(after seconds: Double) {
        timer?.cancel()
        let next = DispatchSource.makeTimerSource(queue: queue)
        next.schedule(deadline: .now() + seconds)
        next.setEventHandler { [weak self] in self?.releaseAll() }
        next.resume()
        timer = next
    }
}
