// SPDX-License-Identifier: BSD-2-Clause-Patent
// Custom Multi-Touch NSView for the Apple HI-Aligned Virtual Keyboard.
//
// Core architectural guarantees (Phase 0):
//   - Direct multi-touch (NSTouch allowedTouchTypes = [.direct]) + mouse fallback
//   - Driven directly by production OPDKeyStrokeStateMachine (Touch-Up + Rollover,
//     including spacebar -> zero "thec at" key swaps!)
//   - Driven directly by OPDHidStateComposer (transient quick-tap pulses NEVER
//     overwrite held 6KRO keys -> zero ghost double-typing!)
//   - Zero "emit-then-Backspace" hacks for Key Flicks or long-press variants
//   - Key Flicks: 14-18 pt, ±35°, primary glyph shifts up & fades, secondary glyph centers & enlarges
//   - Modifier 3-state (One-Shot / Double-Tap Lock / Physical Chord) + Chord Slide (e.g. Cmd -> C)
//     + subtle corner shortcut hints on C/V/X/Z/A/S when Cmd is engaged
//   - Spacebar 220 ms long-press -> 2D cursor trackpad + 2nd finger tap text selection
//   - Backspace hold acceleration (char -> word) + left-swipe batch word delete (notifies Undo highlight)
//   - Top bar is strictly external (OPDTopBarView)
//   - WCAG 2.1 >= 4.5:1 palette via OPDKeyboardPalette (3 clear visual weight tiers)
//   - 100% native SF Symbols — ZERO Emoji characters

import AppKit
import QuartzCore

struct OPDKeyCell {
    let spec: OPDKeySpec
    let frame: NSRect
}

@MainActor
protocol OPDKeyboardViewDelegate: AnyObject {
    func keyboardViewDidRequestDismiss()
    func keyboardViewDidRequestModeMenu(anchorRectInScreen: NSRect)
    func keyboardViewDidRequestGlobeTap()
    func keyboardViewDidRequestGlobePicker(anchorRectInScreen: NSRect)
    func keyboardViewDidRequestPinchMorph(shrink: Bool)
    func keyboardViewDidBulkDelete()
    func keyboardViewDidShowVariants(_ variants: [OPDKeyVariant], selectedIndex: Int, anchorRectInScreen: NSRect)
    func keyboardViewDidHideVariants()
    func keyboardViewDidShowCallout(text: String, isFlick: Bool, anchorRectInScreen: NSRect)
    func keyboardViewDidHideCallout()
    func keyboardViewDidDragFloating(deltaScreen: NSPoint, ended: Bool)
    /// FN has gone down, or something else is touched, which may put the keyboard away.
    func keyboardViewTouched(fn: Bool)
    /// Another page, or the space bar has begun or ceased to move the cursor.
    func keyboardViewChanged()
    func keyboardViewTypes(_ mark: String)
    func keyboardViewEndsWord()
    func keyboardViewFnWentUp()
    func keyboardViewNineKey(mods: UInt8, usage: UInt8) -> Bool
}

@MainActor
private final class OPDDirectTouchGestureRecognizer: NSGestureRecognizer {
    weak var keyView: OPDMultiTouchKeyView?

    init(keyView: OPDMultiTouchKeyView) {
        self.keyView = keyView
        super.init(target: nil, action: nil)
        allowedTouchTypes = [.direct]
        delaysPrimaryMouseButtonEvents = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    override func touchesBegan(with event: NSEvent) {
        keyView?.handleDirectTouchEvent(event, phase: .began)
        if state == .possible { state = .began }
        else if state == .began || state == .changed { state = .changed }
    }

    override func touchesMoved(with event: NSEvent) {
        keyView?.handleDirectTouchEvent(event, phase: .moved)
        if state == .began || state == .changed { state = .changed }
    }

    override func touchesEnded(with event: NSEvent) {
        keyView?.handleDirectTouchEvent(event, phase: .ended)
        if keyView?.hasActiveDirectContacts == false { state = .ended }
    }

    override func touchesCancelled(with event: NSEvent) {
        keyView?.handleDirectTouchEvent(event, phase: .cancelled)
        if keyView?.hasActiveDirectContacts == false { state = .cancelled }
    }
}

@MainActor
final class OPDMultiTouchKeyView: NSView {
    weak var nine: WujiNine?
    private(set) var press: WujiNine.Press?
    weak var delegate: OPDKeyboardViewDelegate?
    weak var bridge: OPDTouchBridge?

    // Counter for automated tests
    private(set) var keyplaneRebuildCount: Int = 0

    // Pre-rendered static Retina keyplane bitmap cache
    private var cachedKeyplaneImage: CGImage?
    private var cachedKeyplaneSig: String = ""

    private func invalidateKeyplaneCache() {
        cachedKeyplaneImage = nil
        cachedKeyplaneSig = ""
    }

    private func currentKeyplaneCacheSignature(shiftEngaged: Bool, cmdEngaged: Bool) -> String {
        let scale = window?.backingScaleFactor ?? 2.0
        var modSig = 0
        for (bit, st) in modifierTracker.states { modSig ^= (Int(bit) &* 17 &+ st.rawValue) }
        return "\(Int(bounds.width))x\(Int(bounds.height))@\(Int(scale * 10))|\(isDarkAppearance ? 1 : 0)|\(currentLayer.rawValue)|\(shiftEngaged ? 1 : 0)|\(cmdEngaged ? 1 : 0)|\(isCapsLockOn ? 1 : 0)|\(isChineseActive ? 1 : 0)|\(isCompactFloating ? 1 : 0)|\(isSplitLayout ? 1 : 0)|\(isPortrait ? 1 : 0)|\(currentSourceName)|\(cells.count)|\(modSig)|\(cursorTrackpadActive ? 1 : 0)|\(isNine ? 1 : 0)|\(isComposing ? 1 : 0)"
    }

    private func ensureStaticKeyplaneCache(shiftEngaged: Bool, cmdEngaged: Bool) -> CGImage? {
        guard bounds.width > 4, bounds.height > 4 else { return nil }
        let sig = currentKeyplaneCacheSignature(shiftEngaged: shiftEngaged, cmdEngaged: cmdEngaged)
        if sig == cachedKeyplaneSig, let img = cachedKeyplaneImage {
            return img
        }
        keyplaneRebuildCount &+= 1
        let scale = max(1.0, window?.backingScaleFactor ?? 2.0)
        let pxW = max(1, Int(round(bounds.width * scale)))
        let pxH = max(1, Int(round(bounds.height * scale)))
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: pxW,
                height: pxH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }

        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1.0, y: -1.0)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setShouldSmoothFonts(true)

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)

        for cell in cells {
            drawKeyCell(cell, isPressed: false, isFlicking: false, isChordTarget: false, cmdEngaged: cmdEngaged, in: ctx)
        }
        drawGrabberIfNeeded()
        NSGraphicsContext.restoreGraphicsState()

        let img = ctx.makeImage()
        cachedKeyplaneImage = img
        cachedKeyplaneSig = sig
        return img
    }

    private func drawGrabberIfNeeded() {
        guard isCompactFloating && !grabberRect.isEmpty else { return }
        let pal = OPDKeyboardPalette.resolve(isDark: isDarkAppearance, isFloating: true)
        let gw: CGFloat = 58
        let gh: CGFloat = 5.0
        let gr = NSRect(x: round((bounds.width - gw) * 0.5), y: round(grabberRect.midY - gh * 0.5), width: gw, height: gh)
        let path = NSBezierPath(roundedRect: gr, xRadius: gh * 0.5, yRadius: gh * 0.5)
        nsColor(pal.grabberFill).setFill()
        path.fill()
    }

    // MARK: - Configuration Properties

    var isDarkAppearance: Bool = true {
        didSet {
            if oldValue != isDarkAppearance {
                symbolCache.removeAll(keepingCapacity: true)
                invalidateKeyplaneCache()
                needsDisplay = true
            }
        }
    }
    var isCompactFloating: Bool = false { didSet { if oldValue != isCompactFloating { rebuildLayout() } } }
    var isSplitLayout: Bool = false { didSet { if oldValue != isSplitLayout { rebuildLayout() } } }
    var isPortrait: Bool = true { didSet { if oldValue != isPortrait { rebuildLayout() } } }
    var currentLayer: OPDKeyboardLayer = .letters {
        didSet {
            if oldValue != currentLayer {
                stateMachine.setLayerIsNonLetters(currentLayer != .letters && !isNine)   // on the nine keys Space leaves the page as it is
                rebuildLayout()
            }
        }
    }
    /// The nine keys for pinyin, with digits and marks of their own.
    var isNine: Bool = false {
        didSet {
            guard oldValue != isNine else { return }
            currentLayer = .letters
            rebuildLayout()
        }
    }
    var isComposing: Bool = false { didSet { if oldValue != isComposing && isNine && currentLayer == .letters { rebuildLayout() } } }
    /// Which of WujiMarks.sets is on their page, and whether the row of 「@#」 is over the keys.
    var markSet = 0 { didSet { if oldValue != markSet && isNine && currentLayer == .symbols { rebuildLayout() } } }
    var showsMarks = false { didSet { if oldValue != showsMarks { delegate?.keyboardViewChanged() } } }
    /// Where the column of marks and syllables goes.
    var columnRect: NSRect { cellByID["column"]?.frame ?? .zero }
    /// On the lock screen and in the login window: no shortcut goes out, and nothing shows what is typed.
    var typesOnly: Bool = false {
        didSet {
            stateMachine.keepsHistory = !typesOnly && !isForPassword
            if oldValue != typesOnly { rebuildLayout() }
        }
    }
    /// What is typed goes into a password field: it is not remembered, and not shown large above the key.
    var isForPassword: Bool = false {
        didSet {
            if oldValue != isForPassword { stateMachine.keepsHistory = !typesOnly && !isForPassword }
        }
    }
    var isChineseActive: Bool = false {
        didSet {
            if oldValue != isChineseActive {
                stateMachine.isChineseActive = isChineseActive
                if isChineseActive {
                    // Never carry an English auto-cap one-shot Shift into Chinese pinyin composing
                    // (otherwise typing 'n' sends Shift+N and bypasses IME composition -> "Nihao").
                    _ = modifierTracker.consumeOneShots()
                    stateMachine.clearContext()
                    invalidateKeyplaneCache()
                }
                rebuildLayout()
            }
        }
    }
    var currentSourceName: String = "English" {
        didSet {
            if oldValue != currentSourceName {
                invalidateKeyplaneCache()
                needsDisplay = true
            }
        }
    }
    var isCapsLockOn: Bool = false {
        didSet {
            if oldValue != isCapsLockOn {
                invalidateKeyplaneCache()
                needsDisplay = true
            }
        }
    }
    // MARK: - Core Engines

    private let stateMachine = OPDKeyStrokeStateMachine(config: OPDEngineConfig(enableDynamicHitBias: false))
    private var modifierTracker = OPDModifierTracker()
    private var hidComposer = OPDHidStateComposer()
    private var lastSentReport: OPDHidReport = .empty

    // Proper value-equality key for NSTouch.identity
    private struct TouchContactID: Hashable, @unchecked Sendable {
        let key: AnyHashable

        init(touch: NSTouch) {
            if let obj = touch.identity as? NSObject {
                self.key = AnyHashable(obj)
            } else {
                self.key = AnyHashable(ObjectIdentifier(touch.identity as AnyObject))
            }
        }

        init(mouseToken: NSObject) {
            self.key = AnyHashable(mouseToken)
        }
    }

    private(set) var cells: [OPDKeyCell] = []
    private var cellByID: [String: OPDKeyCell] = [:]
    private var engineKeyRects: [OPDEngineKeyRect] = []
    private(set) var grabberRect: NSRect = .zero

    private struct ActiveContact {
        let press: WujiNine.Press?
        let numericID: Int
        var keyID: String
        var spec: OPDKeySpec
        var cellFrame: NSRect
        let startPoint: NSPoint
        var currentPoint: NSPoint
        let downTime: CFTimeInterval
        var heldModBit: UInt8
        var usedModifierAsChord: Bool
        var chordSlideTargetID: String?
        var isPreviewingFlick: Bool
        var didFlick: Bool
        var isCursorDrag: Bool
        var cursorAnchor: NSPoint
        var cursorLastMoveTime: CFTimeInterval
        var cursorAccumX: CGFloat
        var cursorAccumY: CGFloat
        var isShowingVariants: Bool
        var variantIndex: Int
        var longPressWork: DispatchWorkItem?
        var repeatTimer: Timer?
    }

    private var contacts: [TouchContactID: ActiveContact] = [:]
    private var nextNumericTouchID: Int = 1
    private let mouseContactToken = NSObject(), barContactToken = NSObject()
    private var lastDirectTouchTime: CFTimeInterval = 0
    private var lastCharCommitTime: CFTimeInterval = 0
    private var grabberFinger: TouchContactID?   // the one that drags the floating keyboard
    private var grabberLastScreenPt: NSPoint = .zero

    // 2D Cursor Trackpad state
    private(set) var cursorTrackpadActive: Bool = false { didSet { if oldValue != cursorTrackpadActive { delegate?.keyboardViewChanged() } } }
    private var cursorSelectingText: Bool = false
    private var cursorSelectFingerID: TouchContactID?
    private var cursorLastDir: UInt8 = 0

    private var lastPinchActionTime: CFTimeInterval = 0
    private var recentlyEndedDirectIDs: [TouchContactID: CFTimeInterval] = [:]
    var takesTouches = true
    var blocksKeys = false   // for a password, until its input source is there
    // From when everything was let go of until a finger lands; and the fingers that count no more until they lift: those that were there already then,
    // and those `drop` was called for.
    private var waitsForNewTouch = false
    private var oldTouches: Set<TouchContactID> = []

    // 0 ms press highlight + 68 ms smooth visual hold
    private static let minVisualHoldSec: CFTimeInterval = 0.068
    private var visualHoldUntil: [String: CFTimeInterval] = [:]
    private var visualHoldFrames: [String: NSRect] = [:]
    private var visualHoldCleanupWork: DispatchWorkItem?

    private var activeCalloutKeyID: String?
    private var calloutHideWork: DispatchWorkItem?

    // Strictly serialized pulse + callback queue
    private struct QueuedTap {
        let mods: UInt8
        let usage: UInt8
        let isCursorStep: Bool
        let completion: (() -> Void)?
    }
    private var quickTapQueue: [QueuedTap] = []
    private var quickTapDraining: Bool = false
    private var idleWaiters: [() -> Void] = []

    private var watchdogHeartbeatTimer: Timer?
    private var lastReportTime: CFTimeInterval = 0
    private var lastTapTime: CFTimeInterval = 0
    // How long a finger may stay on FN, and on a modifier without any other key: after that its lift has got lost. A test takes less.
    var longestFn = WujiFnLongest
    var longestModifier = 10.0
    private var symbolCache: [String: NSImage] = [:]

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        allowedTouchTypes = [.direct]
        wantsRestingTouches = false
        addGestureRecognizer(OPDDirectTouchGestureRecognizer(keyView: self))
        let pinch = NSMagnificationGestureRecognizer(target: self, action: #selector(handlePinchGesture(_:)))
        addGestureRecognizer(pinch)
        // The front app may be a terminal or an editor and nothing here can tell, so these stay off.
        stateMachine.config.enableDoubleSpacePeriod = false
        stateMachine.config.enableAutoCapitalize = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    @objc private func handlePinchGesture(_ gr: NSMagnificationGestureRecognizer) {
        guard !isNine else { return }
        let now = CACurrentMediaTime()
        guard now - lastPinchActionTime > 0.55 else { return }
        // Never hijack active rapid 2-thumb typing!
        guard contacts.count >= 2, (now - lastCharCommitTime) > 0.14, !cursorTrackpadActive else { return }
        if gr.magnification <= -0.24 {
            lastPinchActionTime = now
            resetAllInputState()
            delegate?.keyboardViewDidRequestPinchMorph(shrink: true)
        } else if gr.magnification >= 0.24 {
            lastPinchActionTime = now
            resetAllInputState()
            delegate?.keyboardViewDidRequestPinchMorph(shrink: false)
        }
    }

    // MARK: - Public API

    func warmUpSymbols() {
        let pal = OPDKeyboardPalette.resolve(isDark: isDarkAppearance, isFloating: isCompactFloating)
        let fg = nsColor(pal.primaryFg)
        let commonSymbols = [
            "delete.left", "delete.left.fill", "capslock", "capslock.fill",
            "return",
            "shift", "shift.fill", "globe", "control", "option", "command",
            "arrow.left", "arrow.up", "arrow.down", "arrow.right",
            "keyboard.chevron.compact.down", "hand.draw", "arrow.right.to.line",
        ]
        for s in commonSymbols {
            _ = cachedTintedSymbol(name: s, pointSize: 15, weight: .medium, color: fg)
        }
    }

    /// A key without modifiers of its own goes out with the ones engaged on the keyboard.
    func sendComboTap(mods: UInt8, usage: UInt8) {
        enqueueQuickTap(mods: mods == 0 ? effectiveAllMods() : mods, usage: usage)
        consumeOneShotModifiersAfterKey()
    }

    /// A mark of the nine keys, sent directly in order on the engine queue.
    func sendMark(_ mark: String) { delegate?.keyboardViewTypes(mark) }

    var hasActiveDirectContacts: Bool {
        contacts.keys.contains { isTouch($0) } || grabberFinger != nil || !oldTouches.isEmpty
    }

    /// A finger or the mouse is on the keys, or keys are still on their way out.
    var isTyping: Bool { !contacts.isEmpty || grabberFinger != nil || !isIdle }

    /// A key that was touched has not gone out: it waits for its finger to lift, or behind another one. One that is held on and repeats has.
    var hasUnsentKeys: Bool {
        !quickTapQueue.isEmpty || contacts.values.contains { $0.isShowingVariants || stateMachine.activeTouches[$0.numericID]?.committed == false }
    }

    var isIdle: Bool { !quickTapDraining && quickTapQueue.isEmpty }
    var canChangeFace: Bool { isIdle && contacts.isEmpty }
    func whenIdle(_ act: @escaping () -> Void) { if canChangeFace { act() } else { idleWaiters.append(act) } }
    private func notifyIdle() {
        guard canChangeFace && !idleWaiters.isEmpty else { return }
        let ready = idleWaiters; idleWaiters.removeAll()
        for go in ready { go() }
    }

    /// Whether a key that is sent now goes out at once and alone: nothing is on its way, and no modifier is down that it would be mixed with.
    var isFree: Bool { isIdle && contacts.values.allSatisfy { $0.heldModBit == 0 } }

    /// Forgets every touch and queued key and releases the keys. Call before any change of layout.
    func resetAllInputState() {
        for (_, c) in contacts {
            c.longPressWork?.cancel()
            c.repeatTimer?.invalidate()
        }
        contacts.removeAll()
        stateMachine.reset()
        visualHoldUntil.removeAll()
        visualHoldFrames.removeAll()
        visualHoldCleanupWork?.cancel()
        visualHoldCleanupWork = nil
        calloutHideWork?.cancel()
        calloutHideWork = nil
        activeCalloutKeyID = nil
        quickTapQueue.removeAll()
        quickTapDraining = false
        idleWaiters.removeAll()
        stopHeartbeat()
        cursorTrackpadActive = false
        cursorSelectingText = false
        cursorSelectFingerID = nil
        cursorLastDir = 0
        grabberFinger = nil
        oldTouches.removeAll()
        recentlyEndedDirectIDs.removeAll(keepingCapacity: true)
        waitsForNewTouch = true
        delegate?.keyboardViewDidHideCallout()
        delegate?.keyboardViewDidHideVariants()
        modifierTracker.clearAll()
        hidComposer.clearAll()
        showsMarks = false
        lastSentReport = .empty
        bridge?.clearAllKeys()
        invalidateKeyplaneCache()
        needsDisplay = true
    }

    // MARK: - Layout

    override func setFrameSize(_ newSize: NSSize) {
        let oldSize = frame.size
        super.setFrameSize(newSize)
        if cells.isEmpty || abs(newSize.width - oldSize.width) > 0.25 || abs(newSize.height - oldSize.height) > 0.25 {
            rebuildLayout()
        }
    }

    func rebuildLayout() {
        cells.removeAll(keepingCapacity: true)
        cellByID.removeAll(keepingCapacity: true)
        let b = bounds
        guard b.width > 40, b.height > 40 else { return }

        // At most 600 wide: the keys would be too flat
        let padX: CGFloat = isCompactFloating ? 7 : (isNine ? max(8, round((b.width - 600) / 2)) : 8)
        let padTop: CGFloat = isCompactFloating ? 5 : 7
        let grabberH: CGFloat = isCompactFloating ? 22 : 0
        // Docked safe bottom margin avoids home-bar swipe gesture conflicts!
        let padBottom: CGFloat = isCompactFloating ? 3 : 12
        let rowGap: CGFloat = isCompactFloating ? 5 : 7
        let keyGap: CGFloat = isCompactFloating ? 4 : 6

        let rows = OPDKeyboardLayoutBuilder.mainRows(
            layer: currentLayer,
            isChinese: isChineseActive,
            compact: isCompactFloating,
            isSplit: isSplitLayout,
            isPortrait: isPortrait,
            typesOnly: typesOnly
        )

        let usableH = max(b.height - padTop - padBottom - grabberH, 80)
        let rowCount = CGFloat(rows.count)
        let rowH = floor((usableH - rowGap * (rowCount - 1)) / rowCount)

        var y = padTop
        for row in rows where !isNine {
            layoutRow(row, y: y, height: rowH, padX: padX, gap: keyGap, width: b.width)
            y += rowH + rowGap
        }
        if isNine {
            cells = OPDKeyboardLayoutBuilder.nineCells(layer: currentLayer, isComposing: isComposing, marks: WujiMarks.sets[markSet].marks,
                                                       in: NSRect(x: padX, y: padTop, width: b.width - padX * 2, height: usableH), rowHeight: rowH, gap: NSSize(width: keyGap, height: rowGap))
            for cell in cells { cellByID[cell.spec.id] = cell }
        }

        if isCompactFloating {
            grabberRect = NSRect(x: 0, y: b.height - grabberH - padBottom, width: b.width, height: grabberH + padBottom)
        } else {
            grabberRect = .zero
        }

        engineKeyRects = cells.compactMap { cell -> OPDEngineKeyRect? in
            if case .spacer = cell.spec.role { return nil }
            switch cell.spec.role {
            case .character(_, _, let lbl, _, let flickLbl, _, _, _):
                let isL = lbl.count == 1 && lbl.first?.isLetter == true
                return OPDEngineKeyRect(id: cell.spec.id, primaryChar: lbl.lowercased(), flickChar: flickLbl, isLetter: isL, isCharacter: true, hitFrame: cell.frame)
            case .space:
                return OPDEngineKeyRect(id: cell.spec.id, primaryChar: " ", isSpace: true, isCharacter: false, hitFrame: cell.frame)
            case .backspace:
                return OPDEngineKeyRect(id: cell.spec.id, primaryChar: "backspace", isBackspace: true, isCharacter: false, hitFrame: cell.frame)
            case .enter:
                return OPDEngineKeyRect(id: cell.spec.id, primaryChar: "\n", isReturn: true, isCharacter: false, hitFrame: cell.frame)
            case .modifier(let bit, _, _):
                return OPDEngineKeyRect(id: cell.spec.id, primaryChar: cell.spec.id, isShift: bit == OPDHidMod.shift, isModifier: true, isCharacter: false, hitFrame: cell.frame)
            default:
                return OPDEngineKeyRect(id: cell.spec.id, primaryChar: cell.spec.id, isCharacter: false, hitFrame: cell.frame)
            }
        }
        invalidateKeyplaneCache()
        needsDisplay = true
        delegate?.keyboardViewChanged()
    }

    private func layoutRow(_ specs: [OPDKeySpec], y: CGFloat, height: CGFloat, padX: CGFloat, gap: CGFloat, width: CGFloat) {
        guard !specs.isEmpty else { return }
        let totalWeight = specs.reduce(CGFloat(0)) { $0 + $1.weight }
        let availW = width - padX * 2 - gap * CGFloat(specs.count - 1)
        var x = padX
        for (idx, sp) in specs.enumerated() {
            let w: CGFloat
            if idx == specs.count - 1 {
                w = max(width - padX - x, 14)
            } else {
                w = round(availW * (sp.weight / totalWeight))
            }
            let cell = OPDKeyCell(spec: sp, frame: NSRect(x: x, y: y, width: w, height: height))
            cells.append(cell)
            cellByID[sp.id] = cell
            x += w + gap
        }
    }

    private func cellAt(_ pt: NSPoint) -> OPDKeyCell? {
        if let hit = OPDDynamicHitTester.hitTest(
            point: pt,
            keys: engineKeyRects,
            recentContext: stateMachine.typedBuffer,
            config: stateMachine.config
        ) {
            return cellByID[hit.id]
        }
        return nil
    }

    // MARK: - Direct Touch & Mouse Routing

    func handleDirectTouchEvent(_ event: NSEvent, phase: NSTouch.Phase) {
        guard takesTouches else { return }
        if waitsForNewTouch {
            guard phase == .began else { return }
            waitsForNewTouch = false
            oldTouches = Set(event.touches(matching: .touching, in: self).filter { $0.phase != .began }.map { TouchContactID(touch: $0) })
        }
        let now = CACurrentMediaTime()
        lastDirectTouchTime = now

        let mouseID = TouchContactID(mouseToken: mouseContactToken)
        if phase == .began {
            let liveTouching = Set(event.touches(matching: .touching, in: self).map { TouchContactID(touch: $0) })
            let staleIDs = contacts.keys.filter { isTouch($0) && !liveTouching.contains($0) }
            for sid in staleIDs {
                handleContactUp(id: sid, cancelled: false)
            }
            if let finger = grabberFinger, finger != mouseID, !liveTouching.contains(finger) { endGrabberDrag() }
            oldTouches.formIntersection(liveTouching)
        }

        if !recentlyEndedDirectIDs.isEmpty {
            recentlyEndedDirectIDs = recentlyEndedDirectIDs.filter { now - $0.value < 0.25 }
        }

        // Catch any live touching finger whose .began AppKit omitted while dispatching another
        // finger's event (e.g. rapid 25 ms 2-thumb rollover from space -> next letter).
        for lt in event.touches(matching: .touching, in: self) {
            guard lt.phase != .began && lt.phase != .ended && lt.phase != .cancelled else { continue }
            let ltid = TouchContactID(touch: lt)
            if contacts[ltid] == nil && ltid != grabberFinger && cursorSelectFingerID != ltid && recentlyEndedDirectIDs[ltid] == nil && !oldTouches.contains(ltid) {
                let lpt = lt.location(in: self)
                if !(isCompactFloating && grabberRect.contains(lpt)) {
                    handleContactDown(id: ltid, at: lpt)
                }
            }
        }

        // Landed in one event, neither came first: a modifier and a letter are a shortcut.
        let touches = event.touches(matching: phase, in: self).sorted(by: { phase == .began && isOnModifier($0) && !isOnModifier($1) })
        for t in touches {
            let pt = t.location(in: self)
            let tid = TouchContactID(touch: t)
            if oldTouches.contains(tid) {
                if phase != .moved { oldTouches.remove(tid) }
                if phase != .began { continue }
            }
            switch phase {
            case .began:
                recentlyEndedDirectIDs.removeValue(forKey: tid)
                if isCompactFloating && grabberRect.contains(pt) {
                    if grabberFinger == nil {
                        grabberFinger = tid
                        grabberLastScreenPt = screenPoint(forLocal: pt)
                    } else {
                        oldTouches.insert(tid)
                    }
                    continue
                }
                if contacts[tid] != nil {
                    handleContactUp(id: tid, cancelled: false)
                }
                handleContactDown(id: tid, at: pt)
            case .moved:
                if grabberFinger == tid {
                    let sp = screenPoint(forLocal: pt)
                    let delta = NSPoint(x: sp.x - grabberLastScreenPt.x, y: sp.y - grabberLastScreenPt.y)
                    grabberLastScreenPt = sp
                    delegate?.keyboardViewDidDragFloating(deltaScreen: delta, ended: false)
                    continue
                }
                // AppKit can coalesce .began into .moved during rapid 25 ms 2-thumb rollover
                if contacts[tid] == nil && cursorSelectFingerID != tid && recentlyEndedDirectIDs[tid] == nil {
                    handleContactDown(id: tid, at: pt)
                }
                handleContactMove(id: tid, to: pt)
            case .ended, .cancelled:
                if grabberFinger == tid {
                    endGrabberDrag()
                    continue
                }
                // Recover a very fast tap whose .began + .ended were coalesced into one NSEvent
                if phase == .ended && contacts[tid] == nil && cursorSelectFingerID != tid && recentlyEndedDirectIDs[tid] == nil {
                    handleContactDown(id: tid, at: pt)
                }
                recentlyEndedDirectIDs[tid] = now
                handleContactUp(id: tid, cancelled: phase == .cancelled)
                oldTouches.remove(tid)   // landed and lifted in one event, and dropped
            default:
                break
            }
        }
    }

    private func isOnModifier(_ touch: NSTouch) -> Bool {
        guard let cell = cellAt(touch.location(in: self)), case .modifier = cell.spec.role else { return false }
        return true
    }

    private func endGrabberDrag() {
        grabberFinger = nil
        delegate?.keyboardViewDidDragFloating(deltaScreen: .zero, ended: true)
    }

    override func mouseDown(with event: NSEvent) {
        guard takesTouches else { return }
        let mouseID = TouchContactID(mouseToken: mouseContactToken)
        if !contacts.isEmpty && contacts[mouseID] == nil { return }
        if let finger = grabberFinger, finger != mouseID { return }
        if (CACurrentMediaTime() - lastDirectTouchTime) < 0.08 { return }
        let pt = convert(event.locationInWindow, from: nil)
        if isCompactFloating && grabberRect.contains(pt) {
            grabberFinger = mouseID
            grabberLastScreenPt = NSEvent.mouseLocation
            return
        }
        handleContactUp(id: mouseID, cancelled: true)   // still down from before: its lift got lost
        handleContactDown(id: mouseID, at: pt)
    }

    override func mouseDragged(with event: NSEvent) {
        let mouseID = TouchContactID(mouseToken: mouseContactToken)
        if grabberFinger == mouseID {
            let sp = NSEvent.mouseLocation
            let delta = NSPoint(x: sp.x - grabberLastScreenPt.x, y: sp.y - grabberLastScreenPt.y)
            grabberLastScreenPt = sp
            delegate?.keyboardViewDidDragFloating(deltaScreen: delta, ended: false)
            return
        }
        if contacts[mouseID] == nil { return }
        handleContactMove(id: mouseID, to: convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        let mouseID = TouchContactID(mouseToken: mouseContactToken)
        if grabberFinger == mouseID { return endGrabberDrag() }
        if contacts[mouseID] == nil { return }
        handleContactUp(id: mouseID, cancelled: false)
    }

    // MARK: - Core Contact Lifecycle (Unified Rollover + Zero-Hack Flicks/Variants)

    /// This finger counts no more until it lifts, and types nothing.
    private func drop(_ id: TouchContactID) {
        handleContactUp(id: id, cancelled: true)
        if isTouch(id) { oldTouches.insert(id) }   // the others only count from their press anyway
    }

    /// A finger on this view, and not the mouse, nor the one on FN in the top bar.
    private func isTouch(_ id: TouchContactID) -> Bool { id != TouchContactID(mouseToken: mouseContactToken) && id != TouchContactID(mouseToken: barContactToken) }

    /// FN in the top bar of the nine keys is this view's FN with its finger elsewhere. False: it did not go down.
    func barFn(down: Bool) -> Bool {
        let id = TouchContactID(mouseToken: barContactToken)
        if !down { handleContactUp(id: id, cancelled: false) }
        else if !cursorTrackpadActive { handleContactDown(id: id, at: .zero, on: OPDKeyCell(spec: OPDKeySpec(id: "tb_fn", role: .fn), frame: .zero)) }
        return contacts[id] != nil
    }

    private func isOnFn(_ id: TouchContactID) -> Bool { contacts[id]?.spec.role == .fn }

    /// Anything but FN is touched, here, in the top bar or in a menu: FN goes up first, whoever holds it. False: that has put the keyboard away, and the touch
    /// does nothing any more.
    func touchedOther() -> Bool {
        for finger in contacts.keys where isOnFn(finger) { drop(finger) }
        let wasNine = isNine
        delegate?.keyboardViewTouched(fn: false)
        return takesTouches && !blocksKeys && isNine == wasNine && !(isNine && nine?.leaving == true)   // for a password the 26 keys are back, and there is another key under the finger
    }

    /// What still waits for its finger to lift goes out now, by the page it was touched on: what comes next would overtake it, or take that page away.
    /// Not with Cmd, Option or Control on already: then it is a Space or Return for a shortcut, which another modifier may still join.
    func commitEarlierKeys() {
        guard effectiveAllMods() & ~OPDHidMod.shift == 0 else { return }
        let now = CACurrentMediaTime()
        if isNine { press = contacts.values.first { stateMachine.activeTouches[$0.numericID]?.committed == false }?.press }
        defer { press = nil }
        dispatchEngineActions(stateMachine.commitEarlierTouches(timestamp: now), now: now)
    }

    private func handleContactDown(id: TouchContactID, at pt: NSPoint, on given: OPDKeyCell? = nil) {
        if cursorTrackpadActive {
            cursorSelectingText = true
            cursorSelectFingerID = id
            needsDisplay = true
            return
        }

        guard let cell = given ?? cellAt(pt) else { return }
        if case .spacer = cell.spec.role { return }

        // A modifier that is held while anything else is touched, also in vain, was held for that: it does not stay on when it lifts.
        for (otherID, var other) in contacts {
            if case .modifier = other.spec.role {
                other.usedModifierAsChord = true
                other.chordSlideTargetID = nil
                contacts[otherID] = other
            }
        }

        switch cell.spec.role {
        case .fn:   // one finger holds it, and only when it really went down
            guard !contacts.keys.contains(where: { isOnFn($0) }), pressFn() else { return drop(id) }
            // What the others were doing ends here: it would lift FN again, and the focus may be elsewhere by the time it is sent.
            for finger in contacts.keys { drop(finger) }
            quickTapQueue.removeAll()
            delegate?.keyboardViewTouched(fn: true)
        default:
            guard touchedOther() else { return }
            if cell.spec.role != .backspace { showsMarks = cell.spec.role == .marks && !showsMarks }
        }
        if isTouch(id) { WujiKeyTap.play() }
        let now = CACurrentMediaTime()

        quickTapQueue.removeAll { $0.isCursorStep }

        // 0 ms visual highlight + 68 ms minimum visual hold
        visualHoldUntil[cell.spec.id] = now + Self.minVisualHoldSec
        visualHoldFrames[cell.spec.id] = cell.frame
        scheduleVisualHoldCleanup()

        // Sync Shift state into engine before rollover evaluation
        stateMachine.shiftEngaged = (modifierTracker.state(for: OPDHidMod.shift) != .off) || contacts.values.contains { $0.heldModBit == OPDHidMod.shift }
        switch cell.spec.role {
        case .arrow, .tab, .capsLock, .forwardDelete, .globe, .layerSwitch: commitEarlierKeys()
        case .modifier(let bit, _, _) where bit != OPDHidMod.shift: commitEarlierKeys()   // it came later, and is for what comes next
        default: break   // keys of the text do so below; Shift, FN and the key that puts the keyboard away do not
        }

        let numID = nextNumericTouchID
        nextNumericTouchID &+= 1
        if isNine { commitEarlierKeys(); press = nine?.press() }
        defer { press = nil }
        var contact = ActiveContact(
            press: press, numericID: numID,
            keyID: cell.spec.id,
            spec: cell.spec,
            cellFrame: cell.frame,
            startPoint: pt,
            currentPoint: pt,
            downTime: now,
            heldModBit: 0,
            usedModifierAsChord: false,
            chordSlideTargetID: nil,
            isPreviewingFlick: false,
            didFlick: false,
            isCursorDrag: false,
            cursorAnchor: pt,
            cursorLastMoveTime: now,
            cursorAccumX: 0,
            cursorAccumY: 0,
            isShowingVariants: false,
            variantIndex: 0,
            longPressWork: nil,
            repeatTimer: nil
        )

        let engineRect = engineKeyRects.first(where: { $0.id == cell.spec.id })

        switch cell.spec.role {
        case .character(let usage, let primaryShift, let label, let shiftedLabel, _, _, _, let variants):
            let nonShiftMods = effectiveAllMods() & ~OPDHidMod.shift
            if nonShiftMods != 0 {
                // Physical/sticky shortcut chord (e.g. Cmd+C): fire immediately as a pulse and consume one-shot
                contacts[id] = contact
                let mods = effectiveAllMods() | (primaryShift ? OPDHidMod.shift : 0)
                enqueueQuickTap(mods: mods, usage: usage)
                consumeOneShotModifiersAfterKey()
                lastCharCommitTime = now
            } else {
                // Normal typing: delegate to OPDKeyStrokeStateMachine (commits earlier overlapping touch via Rollover!)
                let actions = stateMachine.handleTouchDown(touchID: numID, point: pt, timestamp: now, keys: engineKeyRects, preResolvedKey: engineRect)
                contacts[id] = contact
                dispatchEngineActions(actions, now: now)

                showCallout(keyID: cell.spec.id, text: glyph(label, shiftedLabel), isFlick: false, cellFrame: cell.frame)

                // Long-press variants (440 ms stationary hold) — ZERO Backspace hack!
                if !variants.isEmpty && !typesOnly {
                    let work = DispatchWorkItem { [weak self] in
                        guard let self, var c = self.contacts[id], !c.didFlick, !c.isCursorDrag else { return }
                        // Only open variants if not already rollover-committed
                        if self.stateMachine.activeTouches[c.numericID]?.committed == true { return }
                        c.isShowingVariants = true
                        c.variantIndex = 0
                        self.contacts[id] = c
                        self.stateMachine.markCommitted(touchID: c.numericID, cancelledByGesture: true)
                        self.hideCalloutImmediately()
                        self.delegate?.keyboardViewDidShowVariants(
                            variants,
                            selectedIndex: 0,
                            anchorRectInScreen: self.screenRect(forLocal: c.cellFrame)
                        )
                    }
                    contacts[id]?.longPressWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.44, execute: work)
                }
            }

        case .space:
            let actions = stateMachine.handleTouchDown(touchID: numID, point: pt, timestamp: now, keys: engineKeyRects, preResolvedKey: engineRect)
            contacts[id] = contact
            dispatchEngineActions(actions, now: now)
            // 220 ms long-press enters 2D cursor trackpad
            let work = DispatchWorkItem { [weak self] in
                guard let self, let c = self.contacts[id], !c.isCursorDrag else { return }
                if self.stateMachine.activeTouches[c.numericID]?.committed == true { return }
                self.enterCursorTrackpadMode(id: id)
            }
            contacts[id]?.longPressWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + stateMachine.config.spaceCursorHoldDelaySec, execute: work)

        case .enter:
            let actions = stateMachine.handleTouchDown(touchID: numID, point: pt, timestamp: now, keys: engineKeyRects, preResolvedKey: engineRect)
            contacts[id] = contact
            dispatchEngineActions(actions, now: now)

        case .backspace:
            let actions = stateMachine.handleTouchDown(touchID: numID, point: pt, timestamp: now, keys: engineKeyRects, preResolvedKey: engineRect)
            contacts[id] = contact
            dispatchEngineActions(actions, now: now)
            scheduleBackspaceRepeat(for: id)

        case .forwardDelete:
            contacts[id] = contact
            enqueueQuickTap(mods: effectiveAllMods(), usage: OPDHidKey.forwardDelete)
            scheduleGenericRepeat(for: id, usage: OPDHidKey.forwardDelete)

        case .tab:
            contacts[id] = contact
            enqueueQuickTap(mods: effectiveAllMods(), usage: OPDHidKey.tab)
            consumeOneShotModifiersAfterKey()

        case .capsLock:
            contacts[id] = contact
            enqueueQuickTap(mods: 0, usage: OPDHidKey.capsLock) { [weak self] in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    self?.isCapsLockOn = NSEvent.modifierFlags.contains(.capsLock)
                }
            }

        case .arrow(let usage, _):
            contacts[id] = contact
            enqueueQuickTap(mods: effectiveAllMods(), usage: usage)
            consumeOneShotModifiersAfterKey()
            scheduleGenericRepeat(for: id, usage: usage)

        case .modifier(let bit, _, _):
            contact.heldModBit = bit
            contacts[id] = contact
            syncHeldHidState()
            if bit == OPDHidMod.shift || bit == OPDHidMod.cmd {
                invalidateKeyplaneCache()
                needsDisplay = true
                return
            }

        case .fn:
            let work = DispatchWorkItem { [weak self] in self?.drop(id) }   // the bridge lets go of FN then, and nothing else would of the finger
            contact.longPressWork = work
            contacts[id] = contact
            DispatchQueue.main.asyncAfter(deadline: .now() + longestFn, execute: work)

        case .globe:
            contacts[id] = contact
            let work = DispatchWorkItem { [weak self] in
                guard let self, let c = self.contacts[id] else { return }
                self.contacts[id]?.didFlick = true
                self.delegate?.keyboardViewDidRequestGlobePicker(anchorRectInScreen: self.screenRect(forLocal: c.cellFrame))
            }
            contacts[id]?.longPressWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.36, execute: work)

        case .dismiss:
            contacts[id] = contact
            let work = DispatchWorkItem { [weak self] in
                guard let self, let c = self.contacts[id] else { return }
                self.contacts[id]?.didFlick = true
                self.delegate?.keyboardViewDidRequestModeMenu(anchorRectInScreen: self.screenRect(forLocal: c.cellFrame))
            }
            contacts[id]?.longPressWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.36, execute: work)

        case .layerSwitch(let target, _):
            contacts[id] = contact
            if isNine { delegate?.keyboardViewEndsWord() }
            currentLayer = target

        case .marks:
            contacts[id] = contact

        case .spacer:
            return
        }

        invalidateKeyRect(cell.frame)
    }

    private func handleContactMove(id: TouchContactID, to pt: NSPoint) {
        guard var c = contacts[id] else { return }
        press = c.press
        defer { press = nil }
        let now = CACurrentMediaTime()
        c.currentPoint = pt

        // 1. 2D Cursor Trackpad
        if c.isCursorDrag {
            let fdx = pt.x - c.cursorAnchor.x
            var fdy = pt.y - c.cursorAnchor.y
            let dt = max(now - c.cursorLastMoveTime, 0.006)
            c.cursorAnchor = pt
            c.cursorLastMoveTime = now

            if abs(fdx) > abs(fdy) * 3.0 { fdy *= 0.25 }
            let speed = hypot(fdx, fdy) / dt
            let gain = 1.0 + min(max((speed - 180.0) / 520.0, 0.0), 1.2)
            c.cursorAccumX += fdx * gain
            c.cursorAccumY += fdy * gain

            let stepX: CGFloat = 11.0
            let stepY: CGFloat = 18.0
            let mods = modifierTracker.stickyMask() | (cursorSelectingText ? OPDHidMod.shift : 0)
            var emitted = 0
            var dirChanged = false

            while abs(c.cursorAccumX) >= stepX && emitted < 4 {
                let right = c.cursorAccumX > 0
                let usage = right ? OPDHidKey.rightArrow : OPDHidKey.leftArrow
                enqueueQuickTap(mods: mods, usage: usage, isCursorStep: true)
                c.cursorAccumX += right ? -stepX : stepX
                if cursorLastDir != usage { cursorLastDir = usage; dirChanged = true }
                emitted += 1
            }
            while abs(c.cursorAccumY) >= stepY && emitted < 4 {
                let down = c.cursorAccumY > 0
                let usage = down ? OPDHidKey.downArrow : OPDHidKey.upArrow
                enqueueQuickTap(mods: mods, usage: usage, isCursorStep: true)
                c.cursorAccumY += down ? -stepY : stepY
                if cursorLastDir != usage { cursorLastDir = usage; dirChanged = true }
                emitted += 1
            }
            if dirChanged { needsDisplay = true }
            contacts[id] = c
            return
        }

        // 2. Modifier Chord Slide (hold Cmd/Opt/Ctrl -> slide onto target letter key!)
        if c.heldModBit != 0 && !c.usedModifierAsChord {
            let prevTarget = c.chordSlideTargetID
            if let hovered = cellAt(pt), hovered.spec.id != c.keyID,
               case .character = hovered.spec.role {
                c.chordSlideTargetID = hovered.spec.id
            } else {
                c.chordSlideTargetID = nil
            }
            contacts[id] = c
            if prevTarget != c.chordSlideTargetID {
                if let p = prevTarget, let pc = cellByID[p] { invalidateKeyRect(pc.frame) }
                if let n = c.chordSlideTargetID, let nc = cellByID[n] { invalidateKeyRect(nc.frame) }
            }
            return
        }

        // 3. Long-press variants scrub
        if c.isShowingVariants,
           case .character(_, _, _, _, _, _, _, let variants) = c.spec.role,
           !variants.isEmpty {
            let relX = pt.x - c.startPoint.x
            let idx = max(0, min(variants.count - 1, Int(floor((relX + 22) / 40.0))))
            if idx != c.variantIndex {
                c.variantIndex = idx
                contacts[id] = c
                delegate?.keyboardViewDidShowVariants(variants, selectedIndex: idx, anchorRectInScreen: screenRect(forLocal: c.cellFrame))
            } else {
                contacts[id] = c
            }
            return
        }

        let rawDx = pt.x - c.startPoint.x
        let rawDy = pt.y - c.startPoint.y

        // 4. Spacebar early horizontal glide -> 2D cursor trackpad
        if c.spec.role == .space, contacts.count == 1 {
            let elapsed = now - c.downTime
            if elapsed >= 0.18 && abs(rawDx) >= 14 && abs(rawDx) > abs(rawDy) * 1.25 {
                contacts[id] = c
                enterCursorTrackpadMode(id: id)
                return
            }
            if abs(rawDy) > 30 {
                c.longPressWork?.cancel()
                c.longPressWork = nil
            }
            contacts[id] = c
            return
        }

        // 5. Delegate move to OPDKeyStrokeStateMachine (Key Flicks, Backspace swipe-delete, slide-correction)
        if case .backspace = c.spec.role {
            let actions = stateMachine.handleTouchMove(touchID: c.numericID, point: pt, timestamp: now, keys: engineKeyRects)
            if !actions.isEmpty {
                c.longPressWork?.cancel()
                c.longPressWork = nil
                c.repeatTimer?.invalidate()
                c.repeatTimer = nil
                contacts[id] = c
                dispatchEngineActions(actions, now: now)
                return
            }
        } else if case .character = c.spec.role {
            let wasPreviewing = c.isPreviewingFlick
            let prevKeyID = c.keyID
            let actions = stateMachine.handleTouchMove(touchID: c.numericID, point: pt, timestamp: now, keys: engineKeyRects)
            if let smTouch = stateMachine.activeTouches[c.numericID] {
                c.isPreviewingFlick = smTouch.previewingFlick
                if smTouch.committedFlick {
                    c.didFlick = true
                    c.longPressWork?.cancel()
                    c.longPressWork = nil
                }
                if smTouch.key.id != prevKeyID, let newCell = cellByID[smTouch.key.id] {
                    let oldFrame = c.cellFrame
                    c.keyID = newCell.spec.id
                    c.spec = newCell.spec
                    c.cellFrame = newCell.frame
                    invalidateKeyRect(oldFrame)
                    invalidateKeyRect(newCell.frame)
                    if case .character(_, _, let lbl, let shLbl, _, _, _, _) = newCell.spec.role {
                        showCallout(keyID: newCell.spec.id, text: glyph(lbl, shLbl), isFlick: false, cellFrame: newCell.frame)
                    }
                }
                if c.isPreviewingFlick != wasPreviewing {
                    if case .character(_, _, let lbl, let shLbl, let fl, _, _, _) = c.spec.role {
                        if c.isPreviewingFlick, let fl, !fl.isEmpty {
                            showCallout(keyID: c.keyID, text: fl, isFlick: true, cellFrame: c.cellFrame)
                        } else {
                            showCallout(keyID: c.keyID, text: glyph(lbl, shLbl), isFlick: false, cellFrame: c.cellFrame)
                        }
                    }
                    invalidateKeyRect(c.cellFrame)
                }
            }
            if !actions.isEmpty {
                contacts[id] = c
                dispatchEngineActions(actions, now: now)
                return
            }
        }

        if hypot(rawDx, rawDy) > 16 && c.spec.role != .fn {   // FN's is its longest time
            c.longPressWork?.cancel()
            c.longPressWork = nil
        }
        contacts[id] = c
    }

    private func handleContactUp(id: TouchContactID, cancelled: Bool) {
        if cursorSelectFingerID == id {
            cursorSelectFingerID = nil
            cursorSelectingText = false
            needsDisplay = true
            return
        }

        guard let c = contacts.removeValue(forKey: id) else { return }
        press = c.press
        defer { press = nil; notifyIdle() }
        let now = CACurrentMediaTime()
        c.longPressWork?.cancel()
        c.repeatTimer?.invalidate()
        if c.spec.role == .fn {
            bridge?.releaseFn()
            if c.keyID == "tb_fn" { delegate?.keyboardViewFnWentUp() }
        }

        if c.isCursorDrag {
            stateMachine.handleTouchCancel(touchID: c.numericID)
            cursorTrackpadActive = false
            cursorSelectingText = false
            cursorSelectFingerID = nil
            cursorLastDir = 0
            quickTapQueue.removeAll { $0.isCursorStep }
            stateMachine.clearContext()
            invalidateKeyplaneCache()
            needsDisplay = true
            return
        }

        if c.isShowingVariants {
            delegate?.keyboardViewDidHideVariants()
            stateMachine.handleTouchCancel(touchID: c.numericID)
            if !cancelled,
               case .character(_, _, _, _, _, _, _, let variants) = c.spec.role,
               c.variantIndex >= 0 && c.variantIndex < variants.count {
                let chosen = variants[c.variantIndex]
                enqueueQuickTap(mods: chosen.mods, usage: chosen.usage)
                stateMachine.replaceTrailingContext(deleteCount: 0, replacement: chosen.display)
            }
            invalidateKeyRect(c.cellFrame)
            return
        }

        // Schedule callout dismissal
        if activeCalloutKeyID == c.keyID {
            let holdUntil = visualHoldUntil[c.keyID] ?? now
            let remaining = max(holdUntil - now, c.didFlick ? 0.08 : 0.0)
            if remaining > 0.004 {
                calloutHideWork?.cancel()
                let keyBeingReleased = c.keyID
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.activeCalloutKeyID == keyBeingReleased else { return }
                    self.activeCalloutKeyID = nil
                    self.delegate?.keyboardViewDidHideCallout()
                }
                calloutHideWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
            } else {
                hideCalloutImmediately()
            }
        }

        var needFullRedraw = false
        if cancelled {
            stateMachine.handleTouchCancel(touchID: c.numericID)
            if c.heldModBit != 0 {
                syncHeldHidState()
                invalidateKeyplaneCache()
                needFullRedraw = true
            }
        } else {
            switch c.spec.role {
            case .modifier(let bit, _, _):
                if let targetID = c.chordSlideTargetID,
                   let targetCell = cellByID[targetID],
                   case .character(let usage, let primaryShift, _, _, _, _, _, _) = targetCell.spec.role {
                    // Chord Slide completed! (e.g. Cmd -> C)
                    let mods = bit | modifierTracker.stickyMask() | (primaryShift ? OPDHidMod.shift : 0)
                    enqueueQuickTap(mods: mods, usage: usage)
                    modifierTracker.setState(.off, for: bit)
                    modifierTracker.consumeOneShots()
                } else if !c.usedModifierAsChord {
                    modifierTracker.toggleTap(bit: bit, timestamp: now)
                }
                syncHeldHidState()
                if bit == OPDHidMod.shift || bit == OPDHidMod.cmd {
                    invalidateKeyplaneCache()
                    needFullRedraw = true
                }

            case .character, .space, .enter, .backspace:
                let actions = stateMachine.handleTouchUp(touchID: c.numericID, point: c.currentPoint, timestamp: now, keys: engineKeyRects)
                dispatchEngineActions(actions, now: now)

            case .globe:
                if !c.didFlick { delegate?.keyboardViewDidRequestGlobeTap() }

            case .dismiss:
                if !c.didFlick { delegate?.keyboardViewDidRequestDismiss() }

            default:
                break
            }
        }

        if needFullRedraw {
            needsDisplay = true
        } else {
            invalidateKeyRect(c.cellFrame)
            if let tid = c.chordSlideTargetID, let tc = cellByID[tid] { invalidateKeyRect(tc.frame) }
        }
    }

    private func dispatchEngineActions(_ actions: [OPDEngineAction], now: CFTimeInterval) {
        guard !actions.isEmpty else { return }
        for act in actions {
            switch act {
            case .emitChar(let keyID, _, let isFlick, let uppercase):
                guard let cell = cellByID[keyID],
                      case .character(let usage, let primaryShift, let label, let shiftedLabel, _, let flickUsage, let flickShift, _) = cell.spec.role else { continue }
                if usage == 0 {
                    sendMark(label)
                    continue
                }
                let outUsage = (isFlick ? flickUsage : nil) ?? usage
                let needShift = isFlick ? flickShift : (primaryShift || uppercase || (isShiftEngaged() && shiftedLabel != label))
                let mods = (modifierTracker.stickyMask() & ~OPDHidMod.shift) | (needShift ? OPDHidMod.shift : 0)
                enqueueQuickTap(mods: mods, usage: outUsage)
                consumeOneShotModifiersAfterKey()
                lastCharCommitTime = now

            case .emitSpace:
                enqueueQuickTap(mods: effectiveAllMods(), usage: OPDHidKey.space)
                consumeOneShotModifiersAfterKey()
                lastCharCommitTime = now

            case .emitDoubleSpacePeriod:
                enqueueQuickTap(mods: 0, usage: OPDHidKey.backspace)
                enqueueQuickTap(mods: 0, usage: OPDHidKey.period)
                enqueueQuickTap(mods: 0, usage: OPDHidKey.space)
                lastCharCommitTime = now

            case .emitBackspace(let wordLevel):
                let mods = wordLevel ? OPDHidMod.opt : (effectiveAllMods() & ~OPDHidMod.shift)
                enqueueQuickTap(mods: mods, usage: OPDHidKey.backspace)
                if wordLevel { delegate?.keyboardViewDidBulkDelete() }

            case .emitReturn:
                enqueueQuickTap(mods: effectiveAllMods(), usage: OPDHidKey.enter)
                consumeOneShotModifiersAfterKey()

            case .requestAutoCapitalize(let on):
                let cur = modifierTracker.state(for: OPDHidMod.shift)
                if on && cur == .off {
                    modifierTracker.setState(.oneShot, for: OPDHidMod.shift)
                    invalidateKeyplaneCache()
                    needsDisplay = true
                } else if !on && cur == .oneShot {
                    modifierTracker.setState(.off, for: OPDHidMod.shift)
                    invalidateKeyplaneCache()
                    needsDisplay = true
                }

            case .requestReturnToLettersLayer:
                if currentLayer != .letters {
                    commitEarlierKeys()   // the key that made Space go out
                    currentLayer = .letters
                }
            }
        }
    }

    private func enterCursorTrackpadMode(id: TouchContactID) {
        guard var c = contacts[id], !c.isCursorDrag else { return }
        let now = CACurrentMediaTime()
        c.longPressWork?.cancel()
        c.longPressWork = nil
        c.isCursorDrag = true
        c.cursorAnchor = c.currentPoint
        c.cursorLastMoveTime = now
        c.cursorAccumX = 0
        c.cursorAccumY = 0
        contacts[id] = c
        stateMachine.markCommitted(touchID: c.numericID, cancelledByGesture: true)
        hideCalloutImmediately()
        cursorTrackpadActive = true
        cursorLastDir = 0
        invalidateKeyplaneCache()
        needsDisplay = true
    }

    // MARK: - Auto-Repeat

    private func scheduleBackspaceRepeat(for id: TouchContactID) {
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.contacts[id] != nil else { return }
            var wordTickToggle = false
            let timer = Timer.scheduledTimer(withTimeInterval: 0.055, repeats: true) { [weak self] t in
                Task { @MainActor [weak self] in
                    guard let self, self.contacts[id] != nil else {
                        t.invalidate()
                        return
                    }
                    let now = CACurrentMediaTime()
                    self.press = self.contacts[id]?.press
                    defer { self.press = nil }
                    let act = self.stateMachine.handleBackspaceRepeatTick(timestamp: now)
                    if case .emitBackspace(let wordLevel) = act, wordLevel {
                        wordTickToggle.toggle()
                        if wordTickToggle {
                            self.dispatchEngineActions([act], now: now)
                        }
                    } else {
                        self.dispatchEngineActions([act], now: now)
                    }
                }
            }
            self.contacts[id]?.repeatTimer = timer
        }
        contacts[id]?.longPressWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.36, execute: work)
    }

    private func scheduleGenericRepeat(for id: TouchContactID, usage: UInt8) {
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.contacts[id] != nil else { return }
            let timer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] t in
                Task { @MainActor [weak self] in
                    guard let self, self.contacts[id] != nil else {
                        t.invalidate()
                        return
                    }
                    self.press = self.contacts[id]?.press
                    defer { self.press = nil }
                    self.enqueueQuickTap(mods: self.effectiveAllMods(), usage: usage)
                }
            }
            self.contacts[id]?.repeatTimer = timer
        }
        contacts[id]?.longPressWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.36, execute: work)
    }

    // MARK: - HID 6KRO Composer & Serialized Pulse Queue (Zero Overwrite / Zero Race!)

    private func effectiveAllMods() -> UInt8 {
        var m = modifierTracker.stickyMask()
        for (_, c) in contacts { m |= c.heldModBit }
        return m
    }

    private func isShiftPhysuallyHeld() -> Bool {
        contacts.values.contains { $0.heldModBit == OPDHidMod.shift }
    }

    private func isShiftEngaged() -> Bool {
        modifierTracker.state(for: OPDHidMod.shift) != .off || isShiftPhysuallyHeld()
    }

    private func isShiftVisuallyEngaged() -> Bool {
        isShiftEngaged() || isCapsLockOn
    }

    /// What a key shows, and so types, right now: Caps Lock changes letters only.
    private func glyph(_ label: String, _ shiftedLabel: String?) -> String {
        let isLetter = label.count == 1 && label.first?.isLetter == true
        return isShiftEngaged() || (isCapsLockOn && isLetter) ? (shiftedLabel ?? label.uppercased()) : label
    }

    private func isCmdVisuallyEngaged() -> Bool {
        modifierTracker.state(for: OPDHidMod.cmd) != .off || contacts.values.contains { $0.heldModBit == OPDHidMod.cmd }
    }

    private func consumeOneShotModifiersAfterKey() {
        if modifierTracker.consumeOneShots() {
            invalidateKeyplaneCache()
            needsDisplay = true
        }
    }

    private func syncHeldHidState() {
        var heldMods: UInt8 = 0
        for (_, c) in contacts {
            // A lone Shift tap flips the system Pinyin input method to English, so there it only goes out with a key.
            heldMods |= isChineseActive ? c.heldModBit & ~OPDHidMod.shift : c.heldModBit
        }
        if typesOnly { heldMods &= ~(OPDHidMod.cmd | OPDHidMod.ctrl) }
        // The keys on their way out were there before a modifier that lands now: it goes down after them. Those that come later bring it along themselves.
        if !isIdle { heldMods &= hidComposer.heldMods }
        hidComposer.setHeld(mods: heldMods, keys: [])
        emitComposedReport()
    }

    private func emitComposedReport() {
        let rep = hidComposer.effectiveReport()
        guard rep != lastSentReport else { return }
        lastSentReport = rep
        lastReportTime = CACurrentMediaTime()
        if rep.mods == 0 && rep.keys.isEmpty {
            bridge?.clearAllKeys()
            stopHeartbeat()
        } else {
            bridge?.sendKeyStateMods(rep.mods, keys: rep.keys)
            ensureHeartbeatRunning()
        }
    }

    private func pressFn() -> Bool {
        hidComposer.endPulse()   // the last key goes up now instead of in a few ms: FN is refused while one is down
        emitComposedReport()
        return bridge?.pressFn(for: longestFn) ?? false
    }

    private func enqueueQuickTap(mods: UInt8, usage: UInt8, isCursorStep: Bool = false, completion: (() -> Void)? = nil) {
        if typesOnly && mods & (OPDHidMod.cmd | OPDHidMod.ctrl) != 0 { return }
        if isNine, completion == nil, delegate?.keyboardViewNineKey(mods: mods, usage: usage) == true { return }
        if isCursorStep {
            let pendingCursor = quickTapQueue.filter { $0.isCursorStep }.count
            if pendingCursor >= 3, let firstIdx = quickTapQueue.firstIndex(where: { $0.isCursorStep }) {
                quickTapQueue.remove(at: firstIdx)
            }
        }
        quickTapQueue.append(QueuedTap(mods: mods, usage: usage, isCursorStep: isCursorStep, completion: completion))
        lastTapTime = CACurrentMediaTime()
        if !quickTapDraining {
            drainNextQuickTap()
        }
    }

    private func drainNextQuickTap() {
        guard !quickTapQueue.isEmpty else {
            quickTapDraining = false
            syncHeldHidState()
            notifyIdle()
            return
        }
        quickTapDraining = true
        let next = quickTapQueue.removeFirst()
        hidComposer.beginPulse(mods: next.mods, usage: next.usage)
        emitComposedReport()

        // macOS ignores a Caps Lock press that is too short. A mark (0) must not overtake the key before it, which has the longer way to the input method.
        let holdDelay = next.usage == OPDHidKey.capsLock ? 0.12 : next.usage == 0 ? 0.03 : (next.isCursorStep ? 0.005 : 0.006)
        let gapDelay  = 0.004
        DispatchQueue.main.asyncAfter(deadline: .now() + holdDelay) { [weak self] in
            guard let self else { return }
            self.hidComposer.endPulse()
            self.emitComposedReport()
            next.completion?()
            if self.quickTapQueue.isEmpty {
                self.drainNextQuickTap()   // which ends it
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + gapDelay) { [weak self] in
                    self?.drainNextQuickTap()
                }
            }
        }
    }

    private func ensureHeartbeatRunning() {
        guard watchdogHeartbeatTimer == nil else { return }
        watchdogHeartbeatTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.beat() }
        }
    }

    /// What is really held outlives the bridge's 3 seconds by this, but not for ever: with its lift lost, Cmd would turn every key into a shortcut.
    private func beat() {
        let now = CACurrentMediaTime()
        let isLate = now - lastReportTime >= OPDTouchBridge.watchdogSec   // the bridge has let go meanwhile
        for (finger, c) in contacts where c.heldModBit != 0 && (isLate || now - max(c.downTime, lastTapTime) > longestModifier) { drop(finger) }
        let rep = hidComposer.effectiveReport()
        if rep.mods == 0 && rep.keys.isEmpty { return stopHeartbeat() }
        lastReportTime = now
        bridge?.sendKeyStateMods(rep.mods, keys: rep.keys)
    }

    private func stopHeartbeat() {
        watchdogHeartbeatTimer?.invalidate()
        watchdogHeartbeatTimer = nil
    }

    // MARK: - Visual Hold & Callout Helpers

    private func invalidateKeyRect(_ rect: NSRect) {
        setNeedsDisplay(rect.insetBy(dx: -3.0, dy: -3.0))
    }

    private func scheduleVisualHoldCleanup() {
        let now = CACurrentMediaTime()
        for (kid, exp) in visualHoldUntil where exp <= now {
            visualHoldUntil.removeValue(forKey: kid)
            if let r = visualHoldFrames.removeValue(forKey: kid) { invalidateKeyRect(r) }
        }
        visualHoldCleanupWork?.cancel()
        visualHoldCleanupWork = nil
        guard let earliest = visualHoldUntil.values.min() else { return }
        let delay = max(earliest - now + 0.002, 0.006)
        let work = DispatchWorkItem { [weak self] in
            self?.scheduleVisualHoldCleanup()
        }
        visualHoldCleanupWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func showCallout(keyID: String, text: String, isFlick: Bool, cellFrame: NSRect) {
        if typesOnly || isForPassword || isNine { return }
        calloutHideWork?.cancel()
        calloutHideWork = nil
        activeCalloutKeyID = keyID
        delegate?.keyboardViewDidShowCallout(text: text, isFlick: isFlick, anchorRectInScreen: screenRect(forLocal: cellFrame))
    }

    private func hideCalloutImmediately() {
        calloutHideWork?.cancel()
        calloutHideWork = nil
        activeCalloutKeyID = nil
        delegate?.keyboardViewDidHideCallout()
    }

    private func screenPoint(forLocal pt: NSPoint) -> NSPoint {
        guard let win = window else { return pt }
        return win.convertPoint(toScreen: convert(pt, to: nil))
    }

    private func screenRect(forLocal rect: NSRect) -> NSRect {
        guard let win = window else { return rect }
        return win.convertToScreen(convert(rect, to: nil))
    }

    // MARK: - Drawing (Pre-Cached Keyplane + Incremental Pressed Overlay)

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setShouldSmoothFonts(true)

        let now = CACurrentMediaTime()
        var pressedIDs = Set<String>()
        var flickedIDs = Set<String>()
        var chordTargets = Set<String>()
        for (_, c) in contacts {
            pressedIDs.insert(c.keyID)
            if c.didFlick || c.isPreviewingFlick { flickedIDs.insert(c.keyID) }
            if let tid = c.chordSlideTargetID { chordTargets.insert(tid) }
        }
        for (kid, exp) in visualHoldUntil where exp > now {
            pressedIDs.insert(kid)
        }
        let shiftEngaged = isShiftVisuallyEngaged()
        let cmdEngaged = isCmdVisuallyEngaged()

        if let baseImg = ensureStaticKeyplaneCache(shiftEngaged: shiftEngaged, cmdEngaged: cmdEngaged) {
            ctx.saveGState()
            ctx.translateBy(x: 0, y: bounds.height)
            ctx.scaleBy(x: 1.0, y: -1.0)
            ctx.draw(baseImg, in: bounds)
            ctx.restoreGState()

            if !cursorTrackpadActive && (!pressedIDs.isEmpty || !flickedIDs.isEmpty || !chordTargets.isEmpty) {
                for cell in cells {
                    let isP = pressedIDs.contains(cell.spec.id)
                    let isF = flickedIDs.contains(cell.spec.id)
                    let isCT = chordTargets.contains(cell.spec.id)
                    if !isP && !isF && !isCT { continue }
                    if !cell.frame.insetBy(dx: -3.0, dy: -3.0).intersects(dirtyRect) { continue }
                    ctx.saveGState()
                    ctx.setBlendMode(.clear)
                    ctx.fill(cell.frame.insetBy(dx: -1.5, dy: -1.5))
                    ctx.restoreGState()
                    drawKeyCell(cell, isPressed: isP, isFlicking: isF, isChordTarget: isCT, cmdEngaged: cmdEngaged, in: ctx)
                }
            }
        } else {
            for cell in cells where cell.frame.insetBy(dx: -3.0, dy: -3.0).intersects(dirtyRect) {
                drawKeyCell(
                    cell,
                    isPressed: !cursorTrackpadActive && pressedIDs.contains(cell.spec.id),
                    isFlicking: !cursorTrackpadActive && flickedIDs.contains(cell.spec.id),
                    isChordTarget: !cursorTrackpadActive && chordTargets.contains(cell.spec.id),
                    cmdEngaged: cmdEngaged,
                    in: ctx
                )
            }
            drawGrabberIfNeeded()
        }

        if cursorTrackpadActive {
            drawCursorTrackpadHUD(in: ctx)
        }

    }

    private func drawCursorTrackpadHUD(in ctx: CGContext) {
        let pillW: CGFloat = isCompactFloating ? 210 : 254
        let pillH: CGFloat = isCompactFloating ? 40 : 46
        let pr = NSRect(x: round((bounds.width - pillW) * 0.5), y: round((bounds.height - pillH) * 0.48), width: pillW, height: pillH)
        let path = NSBezierPath(roundedRect: pr, xRadius: pillH * 0.5, yRadius: pillH * 0.5)
        let pal = OPDKeyboardPalette.resolve(isDark: isDarkAppearance, isFloating: isCompactFloating)
        nsColor(pal.accentKeyBg).setFill()
        path.fill()
        NSColor.white.withAlphaComponent(0.35).setStroke()
        path.lineWidth = 0.8
        path.stroke()

        let dirSym: String
        switch cursorLastDir {
        case OPDHidKey.leftArrow:  dirSym = "arrow.left"
        case OPDHidKey.rightArrow: dirSym = "arrow.right"
        case OPDHidKey.upArrow:    dirSym = "arrow.up"
        case OPDHidKey.downArrow:  dirSym = "arrow.down"
        default:                   dirSym = "hand.draw"
        }
        drawSFSymbol(dirSym, pointSize: 14.5, weight: .semibold, in: NSRect(x: pr.minX + 14, y: pr.minY, width: 20, height: pr.height), color: .white, ctx: ctx)
        let hudText = cursorSelectingText ? "选区模式 · 拖动选择文本" : "光标触控板 · 第二指轻点选字"
        drawCenteredText(hudText, in: NSRect(x: pr.minX + 36, y: pr.minY, width: pr.width - 44, height: pr.height), font: .systemFont(ofSize: 12.5, weight: .semibold), color: .white)
    }

    private func drawKeyCell(
        _ cell: OPDKeyCell,
        isPressed: Bool,
        isFlicking: Bool,
        isChordTarget: Bool,
        cmdEngaged: Bool,
        in ctx: CGContext
    ) {
        if case .spacer = cell.spec.role { return }
        let pal = OPDKeyboardPalette.resolve(isDark: isDarkAppearance, isFloating: isCompactFloating)
        let r = isPressed ? cell.frame.offsetBy(dx: 0, dy: 0.75) : cell.frame
        let corner: CGFloat = isCompactFloating ? 7.0 : 9.0
        let dimAll = cursorTrackpadActive

        var modState: OPDModifierState = .off
        var isActiveAccent = isChordTarget
        if !dimAll {
            switch cell.spec.role {
            case .modifier(let bit, _, _):
                modState = modifierTracker.state(for: bit)
                isActiveAccent = (modState != .off) || contacts.values.contains { $0.heldModBit == bit }
            case .capsLock:
                isActiveAccent = isCapsLockOn
            case .fn:
                isActiveAccent = isPressed
            default:
                break
            }
        }

        let bgColor: NSColor
        let fgColor: NSColor
        let secColor: NSColor

        if dimAll {
            bgColor = isDarkAppearance ? NSColor.white.withAlphaComponent(0.08) : NSColor.white.withAlphaComponent(0.32)
            fgColor = isDarkAppearance ? NSColor.white.withAlphaComponent(0.10) : NSColor.black.withAlphaComponent(0.10)
            secColor = fgColor
        } else if isActiveAccent || cell.spec.style == .accent {
            bgColor = nsColor(isPressed ? pal.accentKeyPressedBg : pal.accentKeyBg)
            fgColor = nsColor(pal.accentFg)
            secColor = nsColor(pal.accentFg).withAlphaComponent(0.85)
        } else {
            switch cell.spec.style {
            case .standard, .spacebar:
                bgColor = nsColor(isPressed ? pal.standardKeyPressedBg : pal.standardKeyBg)
            case .function:
                bgColor = nsColor(isPressed ? pal.functionKeyPressedBg : pal.functionKeyBg)
            case .accent:
                bgColor = nsColor(pal.accentKeyBg)
            }
            fgColor = nsColor(pal.primaryFg)
            secColor = nsColor(pal.secondaryFg)
        }

        if !dimAll && !isPressed {
            let shadowRect = NSRect(x: r.minX, y: r.minY + 1.15, width: r.width, height: r.height)
            (isDarkAppearance ? NSColor.black.withAlphaComponent(0.42) : NSColor.black.withAlphaComponent(0.20)).setFill()
            NSBezierPath(roundedRect: shadowRect, xRadius: corner, yRadius: corner).fill()
        }

        let path = NSBezierPath(roundedRect: r, xRadius: corner, yRadius: corner)
        bgColor.setFill()
        path.fill()

        let rimColor: NSColor = isPressed
            ? (isDarkAppearance ? NSColor.white.withAlphaComponent(0.65) : nsColor(pal.accentKeyBg).withAlphaComponent(0.6))
            : (isDarkAppearance ? NSColor.white.withAlphaComponent(0.16) : NSColor.white.withAlphaComponent(0.70))
        rimColor.setStroke()
        path.lineWidth = isPressed ? 1.0 : 0.6
        path.stroke()

        if dimAll { return }

        if modState == .locked {
            let ul = NSRect(x: r.midX - 8, y: r.maxY - 5, width: 16, height: 2.0)
            NSColor.white.setFill()
            NSBezierPath(roundedRect: ul, xRadius: 1, yRadius: 1).fill()
        }

        if case .capsLock = cell.spec.role {
            let dot = NSRect(x: r.minX + 6, y: r.minY + 6, width: 5, height: 5)
            (isCapsLockOn ? NSColor.white : secColor.withAlphaComponent(0.45)).setFill()
            NSBezierPath(ovalIn: dot).fill()
        }

        switch cell.spec.role {
        case .character(_, _, let label, let shiftedLabel, let flickLabel, _, _, _):
            let mainText = glyph(label, shiftedLabel)
            if isFlicking, let fl = flickLabel, !fl.isEmpty {
                // HI spec: when flick reaches threshold, primary shifts up & fades, secondary centers & enlarges!
                let upFont = NSFont.systemFont(ofSize: isCompactFloating ? 11 : 12.5, weight: .regular)
                drawCenteredText(mainText, in: NSRect(x: r.minX, y: r.minY + 2, width: r.width, height: 14), font: upFont, color: secColor.withAlphaComponent(0.45))
                let bigFont = NSFont.systemFont(ofSize: isCompactFloating ? 19 : 22, weight: .semibold)
                drawCenteredText(fl, in: r.offsetBy(dx: 0, dy: 5), font: bigFont, color: isActiveAccent ? .white : nsColor(pal.accentKeyBg))
            } else {
                let isWord = cell.spec.style == .function   // 「换行」, like the words beside it
                let mainSize: CGFloat = isWord ? (isCompactFloating ? 12 : 13.5) : isCompactFloating ? 16.5 : 20
                let mainFont = NSFont.systemFont(ofSize: mainSize, weight: isPressed || isWord ? .medium : .regular)
                let mainOffsetY: CGFloat = (flickLabel != nil && !isCompactFloating) ? 3.5 : 0
                drawCenteredText(mainText, in: r.offsetBy(dx: 0, dy: mainOffsetY), font: mainFont, color: fgColor)

                if cmdEngaged, let hint = OPDModifierTracker.cmdShortcutHints[label.lowercased()], !isCompactFloating {
                    // Subtle corner shortcut hint when Cmd is engaged (C/V/X/Z/A/S)
                    let hFont = NSFont.systemFont(ofSize: 9.0, weight: .semibold)
                    let hColor = nsColor(pal.accentKeyBg)
                    let attr: [NSAttributedString.Key: Any] = [.font: hFont, .foregroundColor: hColor]
                    let sz = (hint as NSString).size(withAttributes: attr)
                    (hint as NSString).draw(at: NSPoint(x: r.maxX - sz.width - 4.5, y: r.minY + 2.5), withAttributes: attr)
                } else if let fl = flickLabel, !fl.isEmpty {
                    let flFont = NSFont.systemFont(ofSize: isCompactFloating ? 9.5 : 10.5, weight: .medium)
                    let attr: [NSAttributedString.Key: Any] = [.font: flFont, .foregroundColor: secColor]
                    let sz = (fl as NSString).size(withAttributes: attr)
                    (fl as NSString).draw(at: NSPoint(x: r.maxX - sz.width - (isCompactFloating ? 3.5 : 5.5), y: r.minY + (isCompactFloating ? 1.5 : 2.5)), withAttributes: attr)
                }
            }

        case .space:
            let font = NSFont.systemFont(ofSize: isCompactFloating ? 12 : 13.5, weight: .medium)
            drawCenteredText(cell.spec.secondaryHint ?? currentSourceName, in: r, font: font, color: cell.spec.secondaryHint == nil ? secColor : fgColor)

        case .enter:
            if let lbl = cell.spec.secondaryHint, !lbl.isEmpty, r.width >= 58 {
                let font = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
                drawCenteredText(lbl, in: r, font: font, color: fgColor)
            } else if let sym = cell.spec.sfSymbol {
                drawSFSymbol(sym, pointSize: 15.5, weight: .semibold, in: r, color: fgColor, ctx: ctx)
            }

        case .layerSwitch(_, let label):
            drawCenteredText(label, in: r, font: .systemFont(ofSize: isCompactFloating ? 12 : 13.5, weight: .medium), color: fgColor)

        case .fn:
            drawCenteredText("fn", in: r, font: .systemFont(ofSize: isCompactFloating ? 13 : 15, weight: .medium), color: fgColor)

        case .modifier(let bit, let sym, _):
            let filled = (bit == OPDHidMod.shift && (modState != .off || contacts.values.contains { $0.heldModBit == bit })) ? "shift.fill" : sym
            drawSFSymbol(filled, pointSize: isCompactFloating ? 13.5 : 15.5, weight: .medium, in: r, color: fgColor, ctx: ctx)

        case .capsLock:
            drawSFSymbol(isCapsLockOn ? "capslock.fill" : "capslock", pointSize: 15, weight: .medium, in: r, color: fgColor, ctx: ctx)

        case .backspace:
            drawSFSymbol(isPressed ? "delete.left.fill" : "delete.left", pointSize: isCompactFloating ? 14.5 : 16.5, weight: .medium, in: r, color: fgColor, ctx: ctx)

        default:
            if let sym = cell.spec.sfSymbol {
                drawSFSymbol(sym, pointSize: isCompactFloating ? 14 : 15.5, weight: .medium, in: r, color: fgColor, ctx: ctx)
            } else if let label = cell.spec.secondaryHint {
                drawCenteredText(label, in: r, font: .systemFont(ofSize: isCompactFloating ? 12 : 13.5, weight: .medium), color: fgColor)
            }
        }
    }

    private func nsColor(_ c: OPDRGBA) -> NSColor {
        NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: c.a)
    }

    private func drawCenteredText(_ text: String, in rect: NSRect, font: NSFont, color: NSColor) {
        let attr: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let sz = (text as NSString).size(withAttributes: attr)
        (text as NSString).draw(at: NSPoint(x: round(rect.midX - sz.width * 0.5), y: round(rect.midY - sz.height * 0.5)), withAttributes: attr)
    }

    private func drawSFSymbol(_ name: String, pointSize: CGFloat, weight: NSFont.Weight, in rect: NSRect, color: NSColor, ctx: CGContext) {
        _ = ctx
        guard let img = cachedTintedSymbol(name: name, pointSize: pointSize, weight: weight, color: color) else { return }
        let isz = img.size
        img.draw(in: NSRect(x: round(rect.midX - isz.width * 0.5), y: round(rect.midY - isz.height * 0.5), width: isz.width, height: isz.height))
    }

    private func cachedTintedSymbol(name: String, pointSize: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSImage? {
        let rgb = color.usingColorSpace(.sRGB) ?? color
        let key = "\(name)|\(Int((pointSize * 10).rounded()))|\(Int((weight.rawValue * 100).rounded()))|\(Int(rgb.redComponent * 255)),\(Int(rgb.greenComponent * 255)),\(Int(rgb.blueComponent * 255)),\(Int(rgb.alphaComponent * 255))"
        if let hit = symbolCache[key] { return hit }
        let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: name)?.withSymbolConfiguration(cfg) else { return nil }
        let tinted = NSImage(size: base.size, flipped: false) { dst in
            base.draw(in: dst)
            color.set()
            dst.fill(using: .sourceAtop)
            return true
        }
        tinted.isTemplate = false
        if symbolCache.count > 256 { symbolCache.removeAll(keepingCapacity: true) }
        symbolCache[key] = tinted
        return tinted
    }
}
