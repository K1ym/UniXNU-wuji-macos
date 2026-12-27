// SPDX-License-Identifier: BSD-2-Clause-Patent
// Brings the keyboard up when a finger taps into a text field, and puts it away again when the focus leaves. When to do what is decided in
// WujiAutoKeyboard.h; the touch screen is in WujiTouchScreen.c. What makes something a text field is from the upstream OPDFocusMonitor.swift.
//
// A tap's place is read once, as the finger lands, compared once with what is there, and forgotten. No text, title or place is read or logged.
// Whatever does not fit together ends this one tap: a second tap costs little, a keyboard typing into the wrong window a lot.

import AppKit
@preconcurrency import ApplicationServices
import Carbon
import os

/// A text field in some program.
private struct WujiField: @unchecked Sendable {
    let path: [AXUIElement]   // from what the finger touched up to the field itself
    let window: AXUIElement
    let pid: pid_t            // of the program the window belongs to: a web page's fields are in another process than the browser
    let isPassword: Bool
}

/// Where a finger landed: on the panel, 0 to 1, and the desktop above it.
private struct WujiSpot: Sendable {
    let u, v: Double
    let way: Int32
    let desktop: CGRect

    /// In the coordinates of the accessibility calls: points, from the top left of the main display.
    func point(way: Int32) -> CGPoint {
        var x = 0.0, y = 0.0
        WujiPanelPoint(way, u, v, &x, &y)
        return CGPoint(x: desktop.minX + x * desktop.width, y: desktop.minY + y * desktop.height)
    }
}

/// Leave to ask other programs something: about one tap, about the keyboard's field, or as long as the listening goes on. The main thread takes it
/// back when that is over, and then not one more question goes out, however far the asking has come.
private final class WujiLeave: Sendable {
    private let isOver = OSAllocatedUnfairLock(initialState: false)
    private let until: Double

    init(until: Double = .infinity) { self.until = until }
    func end() { isOver.withLock { $0 = true } }
    var counts: Bool { !isOver.withLock { $0 } && CACurrentMediaTime() < until }
}

/// What has the focus, if anything has: only to be compared. `maySwitch`: it has said what it is, and that is no password field.
private struct WujiFocused: @unchecked Sendable {
    let element: AXUIElement?
    let maySwitch: Bool
}

/// One visit to another program, never on the main thread. An answer may take 0.1 s (set in WujiAutoKeyboard.init), all of them together 0.4 s;
/// the first that does not come ends the visit, and so does the end of its leave.
private final class WujiVisit {
    private let leave: WujiLeave
    private let end = CACurrentMediaTime() + 0.4
    private let system = AXUIElementCreateSystemWide()
    private(set) var last = AXError.success   // the latest answer
    var hung: Bool { last == .cannotComplete }

    init(_ leave: WujiLeave) { self.leave = leave }

    struct Seen {
        let role: String
        let kind: WujiKind
        let isField: Bool   // that takes text now
        let parent, window: AXUIElement?
    }

    private static let asked = [kAXRoleAttribute, kAXSubroleAttribute, kAXEnabledAttribute, kAXParentAttribute, kAXWindowAttribute]

    private func ask(_ question: () -> AXError) -> Bool {
        last = !hung && leave.counts && CACurrentMediaTime() < end ? question() : .cannotComplete
        return last == .success
    }

    private func copy(_ attribute: String, of element: AXUIElement) -> AnyObject? {
        var value: CFTypeRef?
        return ask({ AXUIElementCopyAttributeValue(element, attribute as CFString, &value) }) ? value : nil
    }

    private static func element(_ value: AnyObject?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func pid(of element: AXUIElement) -> pid_t {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success ? pid : 0
    }

    /// Among several answers an error stands in the place of its value.
    private static func isCertain(_ value: AnyObject) -> Bool {
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return true }
        var error = AXError.failure
        return AXValueGetValue(value as! AXValue, .axError, &error) && (error == .noValue || error == .attributeUnsupported)
    }

    /// Nil when it does not even say what it is.
    func see(_ element: AXUIElement) -> Seen? {
        var answers: CFArray?
        guard ask({ AXUIElementCopyMultipleAttributeValues(element, Self.asked as CFArray, AXCopyMultipleAttributeOptions(), &answers) }),
              let values = answers as? [AnyObject], values.count == Self.asked.count, let role = values[0] as? String else { return nil }
        var kind = WujiKindOf(role, values[1] as? String ?? "")
        if kind == WujiTextField && !Self.isCertain(values[1]) { kind = kindAgain(element, role) }
        let isEnabled = values[2] as? Bool ?? true
        return Seen(role: role, kind: kind, isField: isEnabled && (kind == WujiTextField || kind == WujiPassword),
                    parent: Self.element(values[3]), window: Self.element(values[4]))
    }

    private nonisolated(unsafe) static var unread: [pid_t: Int] = [:]   // only on WujiAutoKeyboard's queue

    /// A text field's subrole, which may be all that tells of a password, could not be read. Once more after a moment, then it is an ordinary field:
    /// some programs may never say, and those are not waited for any more. For their passwords there is the system's secure input.
    private func kindAgain(_ element: AXUIElement, _ role: String) -> WujiKind {
        let pid = Self.pid(of: element), times = Self.unread[pid, default: 0]
        if times < 3 {
            Thread.sleep(forTimeInterval: 0.1)
            let subrole = copy(kAXSubroleAttribute, of: element) as? String ?? ""
            if [.success, .noValue, .attributeUnsupported].contains(last) { return WujiKindOf(role, subrole) }
        }
        Self.unread[pid] = times + 1
        if times & (times + 1) == 0 { NSLog("wuji-touch: auto: program %d does not say what kind of field it has, %d times", pid, times + 1) }   // 1, 2, 4, 8 and so on
        return WujiTextField
    }

    func hit(_ point: CGPoint) -> AXUIElement? {
        var element: AXUIElement?
        return ask({ AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &element) }) ? element : nil
    }

    /// Where typing goes. `front`: the program to ask when the system does not say.
    func focus(front: pid_t) -> AXUIElement? {
        if let element = Self.element(copy(kAXFocusedUIElementAttribute, of: system)) { return element }
        guard !hung, front != 0, front != getpid() else { return nil }
        return Self.element(copy(kAXFocusedUIElementAttribute, of: AXUIElementCreateApplication(front)))
    }

    /// Some programs name no focus, but the field itself knows. Only for when `focus` finds none: what the system says goes first.
    func isFocused(_ field: WujiField) -> Bool {
        field.path.last.map { copy(kAXFocusedAttribute, of: $0) as? Bool == true } ?? false
    }

    func frame(of element: AXUIElement) -> CGRect? {
        guard let position = copy(kAXPositionAttribute, of: element), let size = copy(kAXSizeAttribute, of: element),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &rect.origin), AXValueGetValue(size as! AXValue, .cgSize, &rect.size) else { return nil }
        return rect
    }

    func showAll(_ pid: pid_t) -> Bool {
        ask({ AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), "AXManualAccessibility" as CFString, kCFBooleanTrue) })
    }

    func listen(_ observer: WujiObserver, to name: String, of element: AXUIElement) -> Bool {
        ask({ AXObserverAddNotification(observer.observer, element, name as CFString, UnsafeMutableRawPointer(bitPattern: observer.number)) })
    }
}

/// The questions to other programs. Only on WujiAutoKeyboard's queue, one after the other.
private final class WujiFinder: @unchecked Sendable {
    private var shown: Set<pid_t> = []   // programs that have agreed to show what is in their windows
    private var ear: WujiObserver?, earPid: pid_t = 0   // listens to the program in front

    /// The text field under the finger, and what was there, in the roles' names, for the log.
    func field(under spot: WujiSpot, front: pid_t, leave: WujiLeave) -> (field: WujiField?, note: String) {
        if front == earPid && leave.counts { hear(front, leave) }   // a tap that waited may be of the program before
        let visit = WujiVisit(leave)
        guard let hit = visit.hit(spot.point(way: spot.way)) else { return (nil, visit.hung ? "no answer" : "nothing") }
        guard WujiVisit.pid(of: hit) != getpid() else { return (nil, "own") }
        var up = climb(from: hit, visit)
        if up.end == .unknown {   // a program that is still starting: the same element once more, but the place is not looked at again
            guard leave.counts else { return (nil, up.note) }
            Thread.sleep(forTimeInterval: 0.2)
            let first = up.note
            up = climb(from: hit, WujiVisit(leave))
            return (up.field, "\(first) no answer, then \(up.note)")
        }
        if up.end != .nothing { return (up.field, up.note) }

        // Not every program knows what is where. The field that has the focus already may still be the one, by its window and frame.
        if let focus = visit.focus(front: front), WujiVisit.pid(of: focus) != getpid(), let seen = visit.see(focus), seen.isField, let frame = visit.frame(of: focus) {
            let ways = (Int32(0)..<8).filter { frame.contains(spot.point(way: $0)) }
            up.note += " focus \(seen.role), in it with ways \(ways)"
            if ways.contains(spot.way), let window = up.window, let its = seen.window, CFEqual(window, its) { return (Self.made([focus], window, seen), up.note) }
        }
        if showAll(WujiVisit.pid(of: up.window ?? hit), visit) { up.note += ", asked to show all" }
        return (nil, up.note)
    }

    private enum End { case field, control, nothing, unknown }

    /// From what the finger touched to a text field, a control or the window, whichever comes first. A field whose window is not certain is none.
    private func climb(from hit: AXUIElement, _ visit: WujiVisit) -> (field: WujiField?, end: End, window: AXUIElement?, note: String) {
        var path: [AXUIElement] = [], roles: [String] = [], window: AXUIElement?
        var note: String { roles.joined(separator: "<") }
        var next: AXUIElement? = hit
        while path.count < 6, let element = next {
            guard let seen = visit.see(element) else { return (nil, .unknown, window, note) }
            roles.append(seen.role)
            if let window, let its = seen.window, !CFEqual(window, its) { return (nil, .control, nil, note + " in two windows") }
            window = window ?? seen.window
            if seen.kind == WujiControl { return (nil, .control, window, note) }
            if seen.kind == WujiWindow {
                if seen.role != "AXApplication" { window = window ?? element }
                break
            }
            path.append(element)
            if seen.isField {
                guard let window else { return (nil, .control, nil, note + " in no window") }
                return (Self.made(path, window, seen), .field, window, note)
            }
            next = seen.parent
        }
        return (nil, .nothing, window, note)
    }

    private static func made(_ path: [AXUIElement], _ window: AXUIElement, _ seen: WujiVisit.Seen) -> WujiField {
        WujiField(path: path, window: window, pid: WujiVisit.pid(of: window), isPassword: seen.kind == WujiPassword)
    }

    /// Electron shows what is in its windows only when asked to, and two seconds later. Asked again meanwhile it starts to wait anew, so once a program
    /// has agreed it is left alone. The others do not know the question.
    @discardableResult
    func showAll(_ pid: pid_t, _ visit: WujiVisit) -> Bool {
        guard pid != getpid(), !shown.contains(pid), visit.showAll(pid) else { return false }
        shown.insert(pid)
        return true
    }

    func ended(_ pid: pid_t) { shown.remove(pid) }

    /// Has this program tell where the focus goes. What it has not agreed to, for it was still starting, is asked for again at the next tap.
    func hear(_ pid: pid_t, _ leave: WujiLeave) {
        guard pid != getpid() else { return }
        ear = observer(of: pid, nil, with: pid == earPid ? ear : nil, number: 0, leave: leave)
        ear?.start()
        earPid = pid
    }

    /// The field that was tapped, if the focus is in this very one of this very window. The focus is only ever in the program that gets the keys, so that
    /// one is right then too. No field: whichever of the program in front has it.
    private func focused(_ tapped: WujiField?, front: pid_t, _ leave: WujiLeave) -> WujiField? {
        let visit = WujiVisit(leave)
        guard let focus = visit.focus(front: front) else { return tapped.flatMap { !visit.hung && front == $0.pid && visit.isFocused($0) ? $0 : nil } }
        guard WujiVisit.pid(of: focus) != getpid(), let seen = visit.see(focus), seen.isField, let its = seen.window else { return nil }
        guard let tapped else { return WujiVisit.pid(of: its) == front ? Self.made([focus], its, seen) : nil }
        let isIt = tapped.path.contains(where: { CFEqual($0, focus) }) || seen.parent.map({ CFEqual($0, tapped.path[tapped.path.count - 1]) }) == true
        return isIt && CFEqual(its, tapped.window) ? Self.made(tapped.path, its, seen) : nil
    }

    /// The field that has the focus, as above, and who tells when it goes. That is arranged first and the focus looked at again, so nothing is missed.
    func settled(in tapped: WujiField?, front: pid_t, with old: WujiObserver?, number: Int, leave: WujiLeave) -> (field: WujiField?, observer: WujiObserver?) {
        guard let field = focused(tapped, front: front, leave) else { return (nil, nil) }
        let observer = self.observer(of: field.pid, field.window, with: old, number: number, leave: leave)
        return (focused(field, front: front, leave), observer)
    }

    /// Stays: in any text field of that window. `isPassword`: of the one that has it now.
    func focus(since field: WujiField, front: pid_t, leave: WujiLeave) -> (focus: WujiFocus, isPassword: Bool) {
        let visit = WujiVisit(leave)
        func elsewhere(_ focus: WujiFocus) -> (WujiFocus, Bool) { (visit.hung ? WujiFocusUnknown : focus, false) }
        guard let focus = visit.focus(front: front) else {
            guard !visit.hung, front == field.pid, visit.isFocused(field) else { return elsewhere(WujiFocusGone) }
            return (WujiFocusStays, field.isPassword)
        }
        guard WujiVisit.pid(of: focus) != getpid() else { return elsewhere(WujiFocusMoved) }
        guard let seen = visit.see(focus) else { return elsewhere(WujiFocusGone) }
        guard WujiVisit.pid(of: seen.window ?? focus) == field.pid else { return elsewhere(WujiFocusAway) }
        if let now = seen.window, !CFEqual(now, field.window) { return elsewhere(WujiFocusMoved) }
        guard seen.isField else { return elsewhere(WujiFocusGone) }
        return (WujiFocusStays, seen.kind == WujiPassword)
    }

    /// Whatever has the focus, in any program. Nothing has it only when that is what was said.
    func focused(front: pid_t, leave: WujiLeave) -> WujiFocused {
        let visit = WujiVisit(leave)
        guard let element = visit.focus(front: front) else { return WujiFocused(element: nil, maySwitch: visit.last == .noValue) }
        return WujiFocused(element: element, maySwitch: visit.see(element).map { $0.kind != WujiPassword } ?? false)
    }

    /// Whether that is for a password. Nil: it does not say.
    func isPassword(front: pid_t) -> Bool? {
        let visit = WujiVisit(WujiLeave())
        guard let element = visit.focus(front: front) else { return visit.last == .noValue ? false : nil }
        return visit.see(element).map { $0.kind == WujiPassword }
    }

    /// `old`, or a new one with this number, asking for what the program has not agreed to yet. What it has agreed to stays.
    func observer(of pid: pid_t, _ window: AXUIElement?, with old: WujiObserver?, number: Int, leave: WujiLeave) -> WujiObserver? {
        var created: AXObserver?
        if old == nil {
            guard AXObserverCreate(pid, { _, element, name, refcon in
                let about = Int(bitPattern: refcon)
                MainActor.assumeIsolated { WujiAutoKeyboard.current?.heard(about, name as String, element) }
            }, &created) == .success else { return nil }
        }
        guard let made = old ?? created.map({ WujiObserver($0, number) }) else { return nil }
        let visit = WujiVisit(leave), program = AXUIElementCreateApplication(pid)
        let wanted: [(String, AXUIElement?)] = [(kAXFocusedUIElementChangedNotification, program), (kAXFocusedWindowChangedNotification, program), (kAXUIElementDestroyedNotification, window)]
        for (name, element) in wanted where !made.hears(name) {
            if let element, visit.listen(made, to: name, of: element) { made.record(name) }
        }
        return made
    }
}

/// Listens to a program, and maybe one of its windows, as long as somebody keeps it.
private final class WujiObserver: @unchecked Sendable {
    let observer: AXObserver
    let number: Int                  // comes back with everything it hears
    // Registration is retried on the AX queue while callbacks run on the main thread.
    private let agreed = OSAllocatedUnfairLock(initialState: Set<String>())
    func hears(_ name: String) -> Bool { agreed.withLock { $0.contains(name) } }
    func record(_ name: String) { _ = agreed.withLock { $0.insert(name) } }

    init(_ observer: AXObserver, _ number: Int) {
        self.observer = observer
        self.number = number
    }
    func start() { CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }   // what it has heard until then waits
    deinit { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
}

@MainActor
final class WujiAutoKeyboard: NSObject {
    fileprivate static weak var current: WujiAutoKeyboard?
    private static let prefKey = "KbdAutoShow"
    private static let logKey = "KbdAutoLog"   // defaults write org.unixnu.wuji-touch KbdAutoLog -bool YES: what each tap was on
    private static let restartedKey = "KbdAutoRestarted"

    private let keyboard: OPDKeyboardController
    private let queue = DispatchQueue(label: "org.unixnu.wuji-touch.fields", qos: .userInitiated)
    private let finder = WujiFinder()
    private var rules = WujiAuto(), revision = 0
    private func answer(_ password: Bool) {
        WujiAutoSecret(&rules, password)
        keyboard.isForPassword = password
    }
    private let trustedAtStart = AXIsProcessTrusted()
    private var listening: WujiLeave?      // while the touch screen is listened to
    private var isListening: Bool { listening != nil }
    private var lastResult: Int32 = 0
    private var tapTimer: Timer?, halfTap: Double?
    private var previous = (all: UInt32(0), other: UInt32(0))
    private var reopenPassword = false
    private var dismissed: AXUIElement?
    private var isPutAway = false          // by the user, and since then neither up nor locked
    private var showsItself = false        // show and hide are called from here
    private var tapLeave: WujiLeave?       // of the latest tap, until it is over
    private var aimed: WujiField?          // under that tap
    private var holder: (field: WujiField, leave: WujiLeave)?   // the field the keyboard is up for; what is said about an earlier one comes too late
    private var isBusy = false             // one question at a time, and the newest of those that wait
    private var waiting: (() -> Void)?
    private var observer: WujiObserver? { didSet { observer?.start() } }
    private var observers = 0
    private var tally: [String: Int] = [:]
    private var slowCheck: Timer?
    private var checkIsDue = false
    private var askedForAccessibility = false
    private var reopenAfterLock = false

    /// Certainly unlocked and on the display. Anything else stops the listening.
    var isUnlocked = false {
        didSet {
            if oldValue && !isUnlocked {
                if rules.shown == WujiByTap { reopenAfterLock = true; reopenPassword = rules.secret }
                rules.touching = false
                rest()
            }
            refresh()
            rest()
        }
    }
    private var isDark = false { didSet { rest() } }

    init(keyboard: OPDKeyboardController) {
        self.keyboard = keyboard
        super.init()
        Self.current = self
        keyboard.nine.isAtRest = true
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.1)   // for every element of this process
        keyboard.onVisibilityChanged = { [weak self, changed = keyboard.onVisibilityChanged] visible in
            changed?(visible)
            self?.watchTaps()
        }
        keyboard.onAsked = { [weak self] shown in
            guard let self, !self.showsItself else { return }
            self.reopenAfterLock = false
            self.dismissed = shown ? nil : self.holder?.field.path.last
            self.isPutAway = !shown
            WujiAutoByHand(&self.rules, shown)
            self.drop()
            self.unwatch()
            if shown { self.invalidateFocus(showing: true); self.prepare(self.front) }
            else { self.revision &+= 1; self.answer(false) }
        }
        keyboard.onTouched = { [weak self] fn in
            guard let self else { return }
            if fn { WujiAutoFn(&self.rules, IsSecureEventInputEnabled()) } else { self.touched(byKey: true) }
        }
        keyboard.askFocus = { [weak self] answered in
            if let self { self.tellFocus(answered) } else { answered(nil, true) }
        }
        keyboard.nine.onPollPassword = { [weak self] in if let self, !self.isBusy, self.keyboard.isVisible, !self.keyboard.nine.isAtRest { self.lookForPassword() } }
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(programActivated), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        workspace.addObserver(self, selector: #selector(programEnded), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        workspace.addObserver(self, selector: #selector(wentDark), name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(woke), name: NSWorkspace.screensDidWakeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(screenChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    // MARK: - The menu item

    private var isOn: Bool { UserDefaults.standard.object(forKey: Self.prefKey) as? Bool ?? true }

    private var missing: WujiNeeds {
        WujiAutoNeeds(AXIsProcessTrusted(), WujiTouchAllowed(), trustedAtStart, UserDefaults.standard.bool(forKey: Self.restartedKey))
    }

    func add(to menu: NSMenu) {
        refresh()
        let item = menu.addItem(withTitle: "自动弹出键盘", action: #selector(chosen), keyEquivalent: "")
        item.target = self
        switch missing {
        case WujiNeedsAccessibility: item.title = "自动弹出键盘：需要授权“辅助功能”"
        case WujiNeedsInputMonitoring: item.title = "自动弹出键盘：需要授权“输入监控”"
        case WujiNeedsRestart: item.title = "自动弹出键盘：已授权，等屏幕键盘重启"
        default:
            item.state = isOn ? .on : .off
            ask({ _ in WujiKeyboardConnected() }) { found in
                if found == WujiKeyboardReal { item.title = "自动弹出键盘（已接实体键盘，暂不弹出）" }
            }
        }
    }

    /// The system's own window comes only from here, and for Accessibility once a run.
    @objc private func chosen() {
        switch missing {
        case WujiNeedsAccessibility:
            if !askedForAccessibility {
                askedForAccessibility = true
                _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            }
            openSettings("Privacy_Accessibility")
        case WujiNeedsInputMonitoring:
            queue.async { WujiTouchAskUser() }
            openSettings("Privacy_ListenEvent")
        case WujiNeedsRestart:
            refresh()
        default:
            UserDefaults.standard.set(!isOn, forKey: Self.prefKey)
            refresh()
        }
    }

    private func openSettings(_ page: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + page) { NSWorkspace.shared.open(url) }
    }

    // MARK: - Listening

    private func refresh() {
        defer { watchTaps() }
        let missing = self.missing
        if missing == WujiNeedsRestart { return restart() }
        if missing == WujiNeedsNothing, UserDefaults.standard.bool(forKey: Self.restartedKey) { UserDefaults.standard.removeObject(forKey: Self.restartedKey) }
        let wanted = isUnlocked && isOn && missing == WujiNeedsNothing
        guard wanted != isListening else { return }
        guard wanted else {
            listening?.end()
            listening = nil
            WujiTouchStop()
            dismissed = nil
            isPutAway = false
            forget()
            rules.tapped = 0
            if rules.shown == WujiByTap { put(up: false, animated: false) }
            NSLog("wuji-touch: auto: off")
            return
        }
        let result = WujiTouchStart { landed, down, when in
            MainActor.assumeIsolated { WujiAutoKeyboard.current?.finger(landed, down, when) }
        }
        if result == 0 {
            listening = WujiLeave()
            prepare(front)
        }
        if isListening || result != lastResult { NSLog("wuji-touch: auto: on, touch screen 0x%x", UInt32(bitPattern: result)) }
        lastResult = result
    }

    /// Ends this process; launchd starts it again at once. Written down first, so that it is done only once whatever comes of it. Not while something
    /// is held or the screen is locked: the next look at the permissions does it then.
    private func restart() {
        guard isUnlocked, isOn, !keyboard.keyView.isTyping else { return }
        UserDefaults.standard.set(true, forKey: Self.restartedKey)
        guard UserDefaults.standard.synchronize() else { return }
        NSLog("wuji-touch: auto: starting again to use the new permission")
        NSApp.terminate(nil)
    }

    /// Before anybody taps: what is in an Electron window takes two seconds to show, and a program that has just started takes long over its first answer.
    private func prepare(_ pid: pid_t) {
        guard let leave = listening ?? (rules.shown == WujiByHand ? WujiLeave() : nil) else { return }
        let rev = revision
        askNow({ finder -> Void in finder.showAll(pid, WujiVisit(leave)); finder.hear(pid, leave) }) { [weak self] _ in
            guard let self, rev == self.revision, pid == self.front else { return }
            if self.rules.shown == WujiByHand { self.lookForPassword() } else { self.focusMoved() }
        }
    }

    @objc private func programActivated(_ note: Notification) {
        stopCounting()
        invalidateFocus()
        if !isListening { refresh() }   // back from the settings, perhaps
        guard let program = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        prepare(program.processIdentifier)
        noVoiceForPasswords()
        follow(WujiAutoFront(&rules, program.processIdentifier), "another program")
    }

    @objc private func programEnded(_ note: Notification) {
        guard let program = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        let pid = program.processIdentifier
        queue.async { [finder] in finder.ended(pid) }
        follow(WujiAutoEnded(&rules, pid), "the program ended")
    }

    /// Turned, resized or dark: the place of a tap means nothing any more.
    @objc private func screenChanged() { forget() }
    @objc private func wentDark() {
        isDark = true
        forget()
    }
    @objc private func woke() { isDark = false }

    /// Dark, locked or in the background nobody is asked anything again and again, all night perhaps. Afterwards once, and on if there still is something to wait for.
    private func rest() {
        let isAtRest = isDark || !isUnlocked
        guard isAtRest != keyboard.nine.isAtRest else { return }
        revision &+= 1
        keyboard.nine.isAtRest = isAtRest
        watchTaps()
        if isAtRest { stopLooking() } else {
            // The first question on wake must queue even if a pre-sleep lookup is still finishing.
            if keyboard.isVisible { lookForPassword() }
            if holder != nil { keepLooking(); checkSlowly() }
            if reopenAfterLock { reopenIfTextField() }
        }
    }

    private func reopenIfTextField(moved: Bool = false) {
        guard isListening, !keyboard.nine.isAtRest, rules.shown == WujiHidden, !rules.touching else { return }
        let front = self.front; observers += 1; let next = observers, leave = WujiLeave(until: CACurrentMediaTime() + 0.5)
        let rev = revision
        askNow({ ($0.settled(in: nil, front: front, with: nil, number: next, leave: leave), WujiKeyboardConnected() != WujiKeyboardNone) }) { [weak self] ans in
            guard let self, self.revision == rev, moved || self.reopenAfterLock, self.isListening, self.rules.shown == WujiHidden, !ans.1, front == self.front, let field = ans.0.field else { return }
            let password = field.isPassword || IsSecureEventInputEnabled()
            guard !password || moved || self.reopenPassword else { return }
            (self.rules.holder, self.rules.shown, self.rules.gone) = (field.pid, WujiByTap, 0)
            self.answer(password)
            self.put(up: true); if self.keyboard.isVisible { self.watch(field, ans.0.observer) } else { self.put(up: false) }
        }
    }

    /// Nobody may tell when the focus leaves, and a notification may get lost.
    private func keepLooking() {
        guard slowCheck == nil, !keyboard.nine.isAtRest else { return }
        slowCheck = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            MainActor.assumeIsolated { WujiAutoKeyboard.current?.lookAgain() }
        }
    }
    private func stopLooking() {
        slowCheck?.invalidate()
        slowCheck = nil
    }
    private func lookAgain() { if rules.shown == WujiByHand { lookForPassword() } else { checkSlowly() } }

    // MARK: - A tap

    private var front: pid_t { NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0 }

    private func later(_ delay: Double, _ work: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { work() } }
    }

    /// The tap is over, one way or the other: nothing of it is kept, and nobody is asked about it any more.
    private func drop() {
        aimed = nil
        tapLeave?.end()
        tapLeave = nil
    }

    private func forget() {
        WujiAutoForget(&rules)
        drop()
    }

    /// Asks other programs something, off the main thread, after what is being asked already and before what still waits. Always answered.
    private func askNow<Answer>(_ question: @escaping @Sendable (WujiFinder) -> Answer, answered: @escaping @MainActor (Answer) -> Void) {
        queue.async { [finder] in
            let answer = question(finder)
            DispatchQueue.main.async { MainActor.assumeIsolated { answered(answer) } }
        }
    }

    /// One at a time; a question still waiting gives way to a newer one.
    private func ask<Answer>(_ question: @escaping @Sendable (WujiFinder) -> Answer, answered: @escaping @MainActor (Answer) -> Void) {
        let run: () -> Void = {
            self.askNow(question) { answer in
                answered(answer)
                self.isBusy = false
                if let next = self.waiting {
                    self.waiting = nil
                    self.isBusy = true
                    next()
                }
            }
        }
        if isBusy {
            waiting = run
        } else {
            isBusy = true
            run()
        }
    }

    private func log(_ text: @autoclosure () -> String) {
        if UserDefaults.standard.bool(forKey: Self.logKey) { NSLog("wuji-touch: auto: %@", text()) }
    }

    /// Every finger that lands is counted, and every tap that is given up, with the reason: so the log tells where one that did nothing got lost.
    private func count(_ what: String) {
        tally[what, default: 0] += 1
        log("\(what): \(tally[what, default: 0])")
    }

    private func finger(_ landed: Bool, _ down: UInt32, _ when: Double) {
        let before = rules.tap, step = WujiAutoFinger(&rules, landed, down, when)
        if landed || rules.tap == WujiNoTap { drop() }
        if landed { count("landed") }
        if step == WujiAim { aim() } else if rules.tap == WujiNoTap, landed || before != WujiNoTap { count(rules.shown == WujiByHand ? "up by hand" : "not a short tap") }
        if step == WujiLook { look(after: 0.08) }
    }

    // A tap on this tablet advances the session total by two, with no mouse-button event.
    // Only counts are available here. Ignore intervals with keyboard, media-key or pointer events.
    private func inputCounts() -> (all: UInt32, other: UInt32) {
        func count(_ type: CGEventType) -> UInt32 { CGEventSource.counterForEventType(.combinedSessionState, eventType: type) }
        let other: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, CGEventType(rawValue: UInt32(NX_SYSDEFINED))!,
                                    .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel,
                                    .leftMouseDown, .rightMouseDown, .otherMouseDown]
        return (count(CGEventType(rawValue: UInt32.max)!), other.reduce(0) { $0 &+ count($1) })
    }

    private var canCount: Bool { isListening && !keyboard.nine.isAtRest && !keyboard.isVisible && AXIsProcessTrusted() && WujiTouchAllowed() }
    private func stopCounting() {
        tapTimer?.invalidate()
        tapTimer = nil
    }
    private func watchTaps() {
        guard canCount else { return stopCounting() }
        if !IsSecureEventInputEnabled() {
            guard tapTimer != nil else { return }
            stopCounting()
            // Leaving a password field can turn secure input off 0.2 s before the tap is counted.
            let number = rules.number, pid = front
            later(0.28) { [weak self] in
                guard let self, self.canCount, self.tapTimer == nil, self.rules.number == number, self.front == pid else { return }
                self.checkTap()
            }
        } else if tapTimer == nil {
            previous = inputCounts()
            halfTap = nil
            tapTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self else { return timer.invalidate() }
                    if self.canCount && IsSecureEventInputEnabled() { self.checkTap() } else { self.watchTaps() }
                }
            }
        }
    }
    private func checkTap() {
        let now = CACurrentMediaTime(), seen = inputCounts(), delta = seen.all &- previous.all
        let unclassified = seen.other == previous.other
        if unclassified && delta == 1 {
            if halfTap == nil { halfTap = now }
            if now - (halfTap ?? now) < WujiLongestTap { return }
        }
        previous = seen
        halfTap = nil
        guard unclassified, delta == 2, rules.tap == WujiNoTap, !(isPutAway && IsSecureEventInputEnabled()) else { return }
        rules.touching = false
        rules.tapped = now
        count("secure tap")
        focusMoved()
    }

    private func giveUp(_ why: String) {
        count(why)
        forget()
    }

    private func aim() {
        if keyboard.keyView.isTyping { return giveUp("on the keys") }
        guard let spot = spotNow() else { return giveUp("place not known") }
        if isOnOwnWindow(spot.point(way: spot.way)) { return giveUp("on our own window") }
        rules.tapped = rules.pressed
        touched(byKey: false)
        let number = rules.number, front = self.front, landed = rules.pressed, began = CACurrentMediaTime()
        let leave = WujiLeave(until: landed + WujiLongestWait)
        tapLeave = leave
        ask({ $0.field(under: spot, front: front, leave: leave) }) { [weak self] found in
            guard let self else { return }
            guard number == self.rules.number else { return self.count("over before the answer") }
            let now = CACurrentMediaTime(), times = "heard after \(Int((began - landed) * 1000)) ms, answered after \(Int((now - began) * 1000)) ms"
            self.log("tap \(number) on \(found.note), field \(found.field != nil), " + times)
            guard WujiAutoCounts(&self.rules, number, now) else { return self.giveUp("too late") }
            let step = WujiAutoAimed(&self.rules, number, found.field?.pid ?? 0, found.field?.isPassword ?? false, now)
            if self.rules.program != 0 { self.aimed = found.field } else { self.drop() }
            if step == WujiLook { self.look(after: 0.08) }
        }
        later(landed + WujiLongestTap + 0.1 - began) { [weak self] in
            guard let self, number == self.rules.number else { return }
            if WujiAutoOverdue(&self.rules, number, IsSecureEventInputEnabled()) == WujiLook { self.look(after: 0) }
            if self.rules.tap == WujiNoTap {
                self.count("not a short tap")
                self.drop()
            }
        }
        later(landed + WujiLongestWait - began) { [weak self] in
            if let self, number == self.rules.number { self.forget() }
        }
    }

    /// Anything but FN. The keyboard may be up for a field that has not had the focus for a while, so that is looked at now, and after a key a moment
    /// later: the focus may still be on its way back from the window that was spoken to.
    private func touched(byKey: Bool) {
        let step = WujiAutoTouched(&rules, byKey)
        if step == WujiLook { check(after: byKey ? 0.3 : 0) }
        follow(step, "a key after another program came to the front")
    }

    /// For switching the input source.
    private func tellFocus(_ answered: @escaping @MainActor (CFTypeRef?, Bool) -> Void) {
        let front = self.front
        guard AXIsProcessTrusted(), isUnlocked, front != getpid() else { return answered(nil, true) }
        let leave = WujiLeave(until: CACurrentMediaTime() + 0.3)
        askNow({ $0.focused(front: front, leave: leave) }) { answered($0.element, $0.maySwitch) }
    }

    /// Where a password is asked for, FN does not keep the keyboard up.
    private func noVoiceForPasswords() {
        if rules.voice, IsSecureEventInputEnabled() { touched(byKey: false) }
    }

    private func spotNow() -> WujiSpot? {
        var u = 0.0, v = 0.0
        guard WujiTouchSpot(&u, &v), let inner = WujiRotation.innerDisplay() else { return nil }
        let shown = OPDKeyboardController.shownDisplay(inner)
        let desktop = CGDisplayBounds(shown)
        guard !desktop.isEmpty else { return nil }
        if shown != inner {   // another shape leaves black borders, and then the panel's edges are not the desktop's
            let panel = CGDisplayScreenSize(inner)
            let ours = max(panel.width, panel.height) / min(panel.width, panel.height)
            let theirs = max(desktop.width, desktop.height) / min(desktop.width, desktop.height)
            guard abs(ours - theirs) < 0.03 else { return nil }
        }
        return WujiSpot(u: u, v: v, way: WujiPanelWay(CGDisplayRotation(inner)), desktop: desktop)
    }

    /// The keyboard, its menus, the edge button: no question to anybody, and none to ourselves.
    private func isOnOwnWindow(_ point: CGPoint) -> Bool {
        let cocoa = NSPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y)
        return NSApp.windows.contains { $0.isVisible && !$0.ignoresMouseEvents && $0.frame.contains(cocoa) }
    }

    /// Before the keyboard's own observer has heard of it the keyboard may still be up.
    private func invalidateFocus(showing: Bool = false) {
        if !showing { watchTaps() }
        revision &+= 1
        keyboard.focusMoved()
        if (showing || keyboard.isVisible) && !keyboard.nine.isAtRest { lookForPassword() }
        if reopenAfterLock { reopenIfTextField() }
    }

    private func focusMoved() {
        watchTaps()
        if rules.shown == WujiByHand { return }
        let step = isListening ? WujiAutoMoved(&rules, front, CACurrentMediaTime()) : WujiNothing
        if step == WujiLater { later(0.1) { [weak self] in self?.focusMoved() } }
        guard step == WujiLook else { return }
        drop()
        tapLeave = WujiLeave(until: rules.tapped + WujiLongestMove)
        look(after: 0)
    }

    /// Brought up by hand the keyboard stays, wherever the focus goes. Only whether it is for a password is still to be known.
    private func lookForPassword() {
        let front = self.front, rev = revision
        askNow({ $0.isPassword(front: front) }) { [weak self] found in
            guard let self, rev == self.revision, self.keyboard.isVisible, !self.keyboard.nine.isAtRest else { return }
            if let found, front == self.front { self.answer(found) }
            if self.rules.shown == WujiByHand { if self.rules.secret { self.keepLooking() } else { self.stopLooking() } }
        }
    }

    private func look(after delay: Double) {
        let number = rules.number, field = aimed
        guard let leave = tapLeave else { return }
        later(delay) { [weak self] in
            guard let self, number == self.rules.number else { return }
            let front = self.front, inSameWindow = self.holder.map { CFEqual($0.field.window, (field ?? $0.field).window) } ?? false
            let old = inSameWindow ? self.observer : nil
            self.observers += 1
            let next = self.observers, rev = self.revision
            self.ask({ (now: $0.settled(in: field, front: front, with: old, number: next, leave: leave), keys: WujiKeyboardConnected() != WujiKeyboardNone) }) { [weak self] answer in
                guard let self else { return }
                guard number == self.rules.number else { return self.count("over before the answer") }
                guard rev == self.revision else { return self.look(after: 0) }
                self.looked(number, front == self.front ? answer.now.field : nil, answer.now.observer, answer.keys)
            }
        }
    }

    private func looked(_ number: UInt32, _ field: WujiField?, _ observer: WujiObserver?, _ keys: Bool) {
        let step = WujiAutoLooked(&rules, number, field != nil, keys, CACurrentMediaTime())
        if rules.tap == WujiNoTap { drop() }
        log("look \(number): focus \(field != nil), real keyboard \(keys)")
        if step == WujiLater { look(after: 0.4) }
        guard let field, step == WujiShow || step == WujiTakeOver else { return }
        answer(field.isPassword || IsSecureEventInputEnabled())
        if step == WujiShow {
            put(up: true)
            guard keyboard.isVisible else {   // the tablet's screen is not there; it must not come up later by itself
                return put(up: false)
            }
        }
        watch(field, observer)
    }

    private func put(up: Bool, animated: Bool = true) {
        showsItself = true
        if up { dismissed = nil; isPutAway = false; reopenAfterLock = false }
        if up { keyboard.show(animated: animated) } else { keyboard.hide(animated: animated) }
        showsItself = false
        if !up {
            WujiAutoPutAway(&rules)
            answer(false)
            unwatch()
        }
    }

    // MARK: - Until the focus leaves

    private func watch(_ field: WujiField, _ observer: WujiObserver?) {
        unwatch()
        holder = (field, WujiLeave())
        self.observer = observer
        keepLooking()
    }

    private func unwatch() {
        holder?.leave.end()
        holder = nil
        stopLooking()
        observer = nil
    }

    /// Only while the keyboard is up by itself, also while keys are held: a notification may get lost, or the program may not have agreed to it yet.
    private func checkSlowly() {
        guard !isBusy, let (field, leave) = holder else { return }
        observers += 1
        let old = observer, next = observers
        ask({ $0.observer(of: field.pid, field.window, with: old, number: next, leave: leave) }) { [weak self] made in
            guard let self, self.holder?.leave === leave else { return }
            self.observer = made
            self.check(after: 0)
        }
    }

    /// From the program that has the field. A window that is gone or no longer the one in front needs no question, and the keys no moment more.
    fileprivate func heard(_ number: Int, _ name: String, _ element: AXUIElement) {
        if number == 0 {
            if name == kAXFocusedUIElementChangedNotification, let dismissed, !CFEqual(element, dismissed) { isPutAway = false }
            if holder?.field.pid != front || observer?.hears(name) != true { invalidateFocus() }
            return later(0) { [weak self] in self?.focusMoved() }
        }
        guard number == observer?.number, let window = holder?.field.window else { return }
        invalidateFocus()   // the program may have refused `ear`. Not the one here, which looks for a field and may bring the keyboard up
        if name == kAXUIElementDestroyedNotification {
            left(aimed.map { !CFEqual($0.window, window) } ?? false, "the window closed")
        } else if name == kAXFocusedWindowChangedNotification, !CFEqual(element, window) {
            // Moving out of a password can change windows without any touch notification.
            let moved = rules.secret && rules.tap == WujiNoTap && front == rules.holder
            left(aimed.map { CFEqual($0.window, element) } ?? false, "another window")
            if moved { reopenIfTextField(moved: true) }
        } else {
            check(after: 0.1)
        }
    }

    /// The keyboard's window. `forTap`: certainly for the one with the field that was just tapped, so that is still to be looked at.
    private func left(_ forTap: Bool, _ why: String) { follow(WujiAutoFocus(&rules, forTap ? WujiFocusTaken : WujiFocusMoved, false), why) }

    private func check(after delay: Double) {
        guard holder != nil, !checkIsDue else { return }
        checkIsDue = true
        later(delay) { [weak self] in
            guard let self else { return }
            self.checkIsDue = false
            guard let (field, leave) = self.holder else { return }
            guard self.rules.tap == WujiNoTap else { return self.check(after: 0.2) }   // the tap's own questions go first, for 1.5 s at most
            self.noVoiceForPasswords()
            let front = self.front, voice = self.rules.voice, keys = self.keyboard.keyView, unsent = keys.hasUnsentKeys
            let rev = self.revision
            self.ask({ $0.focus(since: field, front: front, leave: leave) }) { [weak self] found in
                guard let self, rev == self.revision, front == self.front, self.holder?.leave === leave else { return }
                guard voice == self.rules.voice else { return self.check(after: 0.3) }   // from before the first key after FN, or before FN
                if found.focus == WujiFocusStays { self.answer(found.isPassword) }
                let moved = self.rules.secret && found.focus == WujiFocusMoved
                let step = WujiAutoSeen(&self.rules, found.focus, keys.isTyping, unsent || keys.hasUnsentKeys)
                if step == WujiLater { self.check(after: 0.2) }
                self.follow(step, "focus \(found.focus.rawValue)")
                if moved && step == WujiHide { self.reopenIfTextField(moved: true) }
            }
        }
    }

    private func follow(_ step: WujiStep, _ why: String) {
        if rules.tap == WujiNoTap { drop() }
        guard step == WujiHide else { return }
        log("away: " + why)
        put(up: false)   // which lets go of every key first
    }
}
