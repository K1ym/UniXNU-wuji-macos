// SPDX-License-Identifier: BSD-2-Clause-Patent
// The nine keys for pinyin: a face of the keyboard itself, backed by the in-process engine. Switching faces never touches the system input source.
import AppKit
import ApplicationServices
import QuartzCore

@MainActor
final class WujiNine {
    static let panelID = "org.unixnu.wuji-touch.nine"
    private static let wantsKey = "KbdWantsNine"
    enum State: Equatable { case idle, starting, ready, failed(String) }

    private let sources: OPDInputSourceManager, makeEngine: (() -> WujiNineEngine)?, crashGuard: String?
    private var engine: WujiNineEngine?
    var onChange: () -> Void = {}, onPollPassword: () -> Void = {}, pace = 1.0
    var isAllowed: () -> Bool = { AXIsProcessTrusted() && FileManager.default.fileExists(atPath: "/Library/Application Support/WujiTouch/rime/manifest.json") }

    private(set) var state: State = .idle, snapshot = OPDCandidateSnapshot.empty
    private(set) var wantsNine = false { didSet { if crashGuard != nil && oldValue != wantsNine { UserDefaults.standard.set(wantsNine, forKey: Self.wantsKey) } } }
    private var turn = WujiTurn(), serial: UInt64 = 0, startToken: UInt64 = 0
    private var autoEnter = false, isWatching = false, byLanguageKey = false, restoreWanted = false
    private var checking = false, held: [() -> Void] = [], outstanding: [UInt64] = []
    private(set) var leaving = false
    var onFinished: ((UInt64) -> Void)?

    // One finger can produce several operations. Repeats have their own number but never acquire a new target.
    final class Press {
        var ticket: WujiTicket
        private let cancelled: ((UInt64) -> Void)?
        init(_ ticket: WujiTicket, _ cancelled: ((UInt64) -> Void)?) { self.ticket = ticket; self.cancelled = cancelled }
        deinit { if ticket.number != 0 { cancelled?(ticket.number) } }
    }
    func press() -> Press? {
        guard isOn else { return nil }
        serial &+= 1
        return Press(WujiTicket(number: serial, turn: turn, pid: sources.system.front(),
                                writable: isShown && !isAtRest && !leaving && !sources.system.asksForPassword()), onFinished)
    }

    private var selected: String { sources.system.selectedID() }
    var isLegacySelected: Bool { OPDInputSourceManager.isLegacyNine(selected) }
    var isAvailable: Bool { makeEngine != nil && isAllowed() }
    var isOn: Bool { wantsNine && state == .ready && !isSecret && !isLegacySelected }
    var menuStatus: String? { switch state { case .starting: return "正在启动引擎…"; case .failed(let why): return why; default: return nil } }
    var isShown = false {
        didSet {
            guard oldValue != isShown else { return }
            if !isShown { autoEnter = false; checking = false; advance() }
            else { maybeRestore(); watchSecret() }
        }
    }
    var isSecret = false {
        didSet {
            guard oldValue != isSecret else { return }
            if isSecret { advance(clear: true) } else { maybeRestore() }
            watchSecret(); onChange()
        }
    }
    var isAtRest = false {
        didSet {
            guard oldValue != isAtRest else { return }
            if isAtRest { autoEnter = false; checking = false; advance() }
            else { focusMoved(); maybeRestore(); watchSecret() }
        }
    }

    func focusMoved() {
        guard makeEngine != nil else { return }
        turn.focus &+= 1
        advance()
        checking = !isAtRest
        let focus = turn.focus
        if sources.system.asksForPassword() { isSecret = true }
        after(0.3) { if $0.checking && $0.turn.focus == focus { $0.password(false) } }
    }
    func password(_ secret: Bool) {
        checking = false
        sources.isForPassword = secret
        isSecret = sources.asksForPassword
        let ready = held; held.removeAll()
        if !isSecret && !isAtRest { for send in ready { send() } }
    }
    private func maybeRestore() { if isShown && restoreWanted && !isAtRest && !isSecret && isAvailable { restoreWanted = false; enter() } }

    init(sources: OPDInputSourceManager, makeEngine: (() -> WujiNineEngine)? = nil, crashGuard: String? = nil) {
        self.sources = sources; self.makeEngine = makeEngine; self.crashGuard = crashGuard
        if let path = crashGuard, FileManager.default.fileExists(atPath: path) {
            try? FileManager.default.removeItem(atPath: path); UserDefaults.standard.set(false, forKey: Self.wantsKey)
            state = .failed("上次启动引擎异常退出，点九宫格重试")
        } else if crashGuard != nil && UserDefaults.standard.bool(forKey: Self.wantsKey) { restoreWanted = true }
    }

    private func after(_ s: Double, _ act: @escaping @MainActor (WujiNine) -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + s * pace) { [weak self] in if let self { act(self) } } }
    private func enqueue(_ send: @escaping () -> Void) { if checking { held.append(send) } else { send() } }

    private func advance(clear: Bool = false, ordered: Bool = false) {
        turn.epoch &+= 1
        if ordered { return enqueue { [engine, turn] in engine?.advance(turn, clear: false, ordered: true) } }
        engine?.advance(turn, clear: clear, ordered: false)
        leaving = false
        held.removeAll()
        let cancelled = outstanding; outstanding.removeAll()
        for number in cancelled { onFinished?(number) }
        if clear { snapshot = .empty; autoEnter = false }
    }

    private func guardStart() -> Bool {
        guard let path = crashGuard else { return true }
        do {
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Data("1".utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
            return true
        } catch { return false }
    }
    private func failed(_ why: String) {
        advance(clear: true); state = .failed(why); wantsNine = false; onChange()
    }
    private func showNine() {
        sources.cancelSwitch()
        advance()
        byLanguageKey = false; wantsNine = true; watchSecret(); onChange()
    }

    func enter() {
        guard isAvailable, !isSecret, !isAtRest, state != .starting, !leaving else { return }
        if isLegacySelected { sources.useEnglishNow(); if isLegacySelected { return failed("检测到旧九宫格输入法，已停用新九宫格") } }
        if state == .ready { return showNine() }
        guard guardStart() else { return failed("无法写入启动标记，点九宫格重试") }
        if engine == nil {
            engine = makeEngine?()
            engine?.onSnapshot = { [weak self] ep, snap in
                guard let self, self.turn.epoch == ep else { return }
                self.snapshot = snap; self.onChange()
            }
        }
        state = .starting; autoEnter = true; startToken &+= 1
        let token = startToken
        onChange(); watchSecret()
        after(8) {
            guard $0.state == .starting, $0.startToken == token else { return }
            $0.failed("启动超时（超过 8 秒），点九宫格重试")
        }
        engine?.start(epoch: token) { [weak self] id, err in
            guard let self, self.state == .starting, self.startToken == id else { return }
            if let path = self.crashGuard { try? FileManager.default.removeItem(atPath: path) }
            if let err { return self.failed(err) }
            self.state = .ready
            if self.autoEnter && !self.isSecret && !self.isAtRest && !self.isLegacySelected { self.showNine() }
            else { self.onChange() }
        }
    }

    func leave(_ down: Press? = nil, then: (@MainActor () -> Void)? = nil) {
        autoEnter = false
        let finish = { [weak self] in
            guard let self else { return }
            self.advance(clear: true)
            self.wantsNine = false; self.byLanguageKey = false; self.onChange(); then?()
        }
        if isOn { perform(.endWord, down, then: finish) } else { finish() }
    }

    func languageKey(_ down: Press? = nil, beforeEnter: (@MainActor (@escaping @MainActor () -> Void) -> Void)? = nil) -> Bool {
        if isOn { leave(down) { [weak self] in self?.byLanguageKey = true; self?.sources.useEnglishNow() }; return true }
        guard byLanguageKey, !isSecret, isAvailable, selected == sources.english?.id else { return false }
        byLanguageKey = false
        if let beforeEnter { beforeEnter { [weak self] in self?.enter() } } else { enter() }
        return true
    }

    func chose(_ id: String, then switchIME: @escaping @MainActor () -> Void) {
        byLanguageKey = false
        if id == Self.panelID { if !isOn { enter() }; return }
        if isOn { leave { switchIME() } } else { autoEnter = false; switchIME() }
    }

    func sourceChanged() {
        if (wantsNine || state == .starting) && isLegacySelected {
            advance(clear: true); sources.useEnglishNow()
            if isLegacySelected { wantsNine = false; state = .failed("检测到旧九宫格输入法，已停用新九宫格") }
        }
        if !isOn && byLanguageKey && selected != sources.english?.id { byLanguageKey = false }
        onChange()
    }

    func locked() { isAtRest = true; advance(clear: true); onChange() }
    func unlocked() { isSecret = sources.asksForPassword; watchSecret(); onChange() }
    func shutdown(release: () -> Void = {}) {
        isAtRest = true; startToken &+= 1; release()
        engine?.shutdown()
    }

    func page(_ down: Press?) {
        guard !leaving else { return }
        perform(.endWord, down)
        advance(ordered: true)
    }

    func perform(_ op: WujiNineOp, _ down: Press? = nil, then: (() -> Void)? = nil) {
        guard let finger = down ?? press(), let engine else { return }
        if finger.ticket.number == 0 { serial &+= 1; finger.ticket.number = serial }
        let t = finger.ticket
        finger.ticket.number = 0
        guard t.writable, t.turn == turn, !leaving, isOn, isShown, !isAtRest, !sources.system.asksForPassword() else { onFinished?(t.number); return }
        if then != nil { leaving = true }
        outstanding.append(t.number)
        after(1.6) {
            guard $0.outstanding.first == t.number else { return }
            $0.failed("引擎无响应，已退回 26 键，点九宫格重试")
        }
        enqueue { [weak self] in
            engine.send(op, ticket: t) { [weak self] ok in
                guard let self, let i = self.outstanding.firstIndex(of: t.number) else { return }
                self.outstanding.remove(at: i); self.onFinished?(t.number)
                if let then {
                    self.leaving = false
                    if ok && self.turn == t.turn && self.sources.system.front() == t.pid && !self.sources.asksForPassword { then() }
                }
            }
        }
    }

    private func watchSecret() {
        guard isShown, !isAtRest, wantsNine || state == .starting, !isWatching else { return }
        isWatching = true
        after(0.5) {
            $0.isWatching = false; guard $0.isShown, !$0.isAtRest, $0.wantsNine || $0.state == .starting else { return }
            $0.isSecret = $0.sources.asksForPassword; $0.onPollPassword(); $0.watchSecret()
        }
    }
}

/// The column at the left of the nine keys: marks, the syllables the next digits can stand for, or the kinds of marks.
@MainActor
final class WujiNineColumn: NSView {
    weak var nine: WujiNine?
    private(set) var press: WujiNine.Press?
    var onPick: ((Int) -> Void)?
    var items: [String] = [] {
        didSet {
            guard oldValue != items else { return }
            pressed = nil   // the finger landed on another one
            offset = 0
            needsDisplay = true
        }
    }
    var chosen: Int? { didSet { if oldValue != chosen { needsDisplay = true } } }
    var isDark = true { didSet { needsDisplay = true } }
    var takesTouches = true
    private var pressed: Int?
    private var offset: CGFloat = 0, from: CGFloat = 0, last: CGFloat = 0
    private var isScrolling = false
    private var lastTouch: CFTimeInterval = 0
    private var rowHeight: CGFloat { bounds.height / 4 }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        allowedTouchTypes = [.direct]
        let touch = OPDStripTouchGR()
        touch.onDown = { [weak self] in self?.lastTouch = CACurrentMediaTime(); self?.down($0) }
        touch.onMove = { [weak self] in self?.lastTouch = CACurrentMediaTime(); self?.move($0) }
        touch.onUp = { [weak self] in self?.lastTouch = CACurrentMediaTime(); self?.up($0, cancelled: $1) }
        addGestureRecognizer(touch)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    // A finger also leads to mouse events, a little later.
    private func byMouse(_ event: NSEvent) -> NSPoint? { CACurrentMediaTime() - lastTouch < 0.12 ? nil : convert(event.locationInWindow, from: nil) }
    override func mouseDown(with event: NSEvent) { if let place = byMouse(event) { down(place) } }
    override func mouseDragged(with event: NSEvent) { if let place = byMouse(event) { move(place) } }
    override func mouseUp(with event: NSEvent) { if let place = byMouse(event) { up(place, cancelled: false) } }

    /// The finger on it counts no more.
    func letGo() {
        press = nil
        pressed = nil
        isScrolling = false
        needsDisplay = true
    }

    private func item(at place: NSPoint) -> Int? {
        guard rowHeight > 0, bounds.contains(place) else { return nil }
        let row = Int((place.y + offset) / rowHeight)
        return items.indices.contains(row) ? row : nil
    }
    private func down(_ place: NSPoint) {
        guard takesTouches else { return }
        press = nine?.press()
        (pressed, from, last, isScrolling) = (item(at: place), place.y, place.y, false)
        needsDisplay = true
    }
    private func move(_ place: NSPoint) {
        guard pressed != nil || isScrolling else { return }
        if abs(place.y - from) > 8 { (isScrolling, pressed) = (true, nil) }
        if isScrolling { offset = min(max(offset + last - place.y, 0), max(0, CGFloat(items.count) * rowHeight - bounds.height)) }
        last = place.y
        needsDisplay = true
    }
    private func up(_ place: NSPoint, cancelled: Bool) {
        let chosen = pressed
        defer { letGo() }
        if !cancelled, let chosen, chosen == item(at: place) { onPick?(chosen) }
    }

    override func draw(_ dirtyRect: NSRect) {
        let palette = OPDKeyboardPalette.resolve(isDark: isDark, isFloating: true)
        func color(_ c: OPDRGBA) -> NSColor { NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: c.a) }
        let shape = NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7)
        color(palette.functionKeyBg).setFill()
        shape.fill()
        shape.addClip()
        for (n, text) in items.enumerated() {
            let row = NSRect(x: 0, y: CGFloat(n) * rowHeight - offset, width: bounds.width, height: rowHeight)
            guard row.intersects(bounds) else { continue }
            if n == pressed || n == chosen {
                color(n == pressed ? palette.accentKeyBg : palette.standardKeyBg).setFill()
                row.fill()
            }
            let look: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: chosen == nil ? 16 : 14, weight: n == chosen ? .semibold : .regular), .foregroundColor: color(n == pressed ? palette.accentFg : palette.primaryFg)]
            let size = (text as NSString).size(withAttributes: look)
            (text as NSString).draw(at: NSPoint(x: round(row.midX - size.width / 2), y: round(row.midY - size.height / 2)), withAttributes: look)
        }
    }
}
