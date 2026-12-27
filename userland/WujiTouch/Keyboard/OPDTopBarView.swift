// SPDX-License-Identifier: BSD-2-Clause-Patent
// Independent top bar (Esc, Tab, undo, paste, shortcuts) for the virtual keyboard.
// Strictly decoupled from OPDMultiTouchKeyView's static Retina keyplane bitmap cache.

import AppKit
import QuartzCore

@MainActor
protocol OPDTopBarDelegate: AnyObject {
    func topBarDidTriggerAction(_ action: OPDTopBarAction, anchorRectInScreen: NSRect)
    /// FN counts from the moment it is touched. False: it did not go down.
    func topBarFn(down: Bool) -> Bool
}

@MainActor
private final class OPDTopBarDirectTouchGR: NSGestureRecognizer {
    var onDown: ((NSPoint) -> Void)?
    var onUp: ((NSPoint, Bool) -> Void)?

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        allowedTouchTypes = [.direct]
        delaysPrimaryMouseButtonEvents = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    override func touchesBegan(with event: NSEvent) {
        guard let v = view, let t = event.touches(matching: .began, in: v).first else { return }
        onDown?(t.location(in: v))
        if state == .possible { state = .began }
    }

    override func touchesMoved(with event: NSEvent) {
        if state == .began || state == .changed { state = .changed }
    }

    override func touchesEnded(with event: NSEvent) {
        guard let v = view, let t = event.touches(matching: .ended, in: v).first else {
            onUp?(.zero, true)
            state = .ended
            return
        }
        onUp?(t.location(in: v), false)
        state = .ended
    }

    override func touchesCancelled(with event: NSEvent) {
        onUp?(.zero, true)
        state = .cancelled
    }
}

@MainActor
final class OPDTopBarView: NSView {
    weak var nine: WujiNine?
    private(set) var press: WujiNine.Press?
    weak var delegate: OPDTopBarDelegate?

    var isDarkAppearance: Bool = true { didSet { if oldValue != isDarkAppearance { needsDisplay = true } } }
    var isFloating: Bool = false { didSet { if oldValue != isFloating { rebuildItems() } } }
    var highlightUndo: Bool = false { didSet { if oldValue != highlightUndo { rebuildItems() } } }
    var typesOnly: Bool = false { didSet { if oldValue != typesOnly { rebuildItems() } } }
    var hasNine: Bool = false { didSet { if oldValue != hasNine { rebuildItems() } } }
    var isNine: Bool = false { didSet { if oldValue != isNine { rebuildItems() } } }
    var showsMarks: Bool = false { didSet { if oldValue != showsMarks { rebuildItems() } } }
    private struct LaidOutItem {
        let item: OPDTopBarItem
        var frame: NSRect
    }
    private var laidOutItems: [LaidOutItem] = []
    private var pressedID: String?
    var takesTouches = true
    private var lastDirectTouchTime: CFTimeInterval = 0
    private var mouseIsDown = false   // a finger's own press is left out, and then its lift, which may come while it is still there, must be as well

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        allowedTouchTypes = [.direct]

        let gr = OPDTopBarDirectTouchGR()
        gr.onDown = { [weak self] pt in
            guard let self else { return }
            lastDirectTouchTime = CACurrentMediaTime()
            handlePointerDown(at: pt)
            if pressedID != nil { WujiKeyTap.play() }
        }
        gr.onUp = { [weak self] pt, cancelled in
            self?.lastDirectTouchTime = CACurrentMediaTime()
            self?.handlePointerUp(at: pt, cancelled: cancelled)
        }
        addGestureRecognizer(gr)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        rebuildItems()
    }

    func rebuildItems() {
        let specs = OPDKeyboardLayoutBuilder.topBarItems(
            compact: isFloating,
            highlightUndo: highlightUndo,
            typesOnly: typesOnly,
            hasNine: hasNine,
            isNine: isNine,
            showsMarks: showsMarks
        )
        let padX: CGFloat = isFloating ? 7 : 10
        let gap: CGFloat = isFloating ? 4 : 6
        let h = max(24, bounds.height - 6)
        let y = (bounds.height - h) * 0.5
        let availW = max(0, bounds.width - padX * 2 - gap * CGFloat(max(0, specs.count - 1)))

        let fixedSum = specs.filter { !$0.isFlexible }.reduce(CGFloat(0)) { $0 + $1.minWidth }
        let flexCount = specs.filter { $0.isFlexible }.count
        let scale = (fixedSum > availW && fixedSum > 0) ? (availW / fixedSum) : 1.0
        let leftover = max(0, availW - fixedSum * scale)
        let flexW = flexCount > 0 ? (leftover / CGFloat(flexCount)) : 0

        laidOutItems.removeAll(keepingCapacity: true)
        var x = padX
        for sp in specs {
            let w = sp.isFlexible ? max(sp.minWidth, flexW) : (sp.minWidth * scale)
            if sp.action != .spacer {
                laidOutItems.append(LaidOutItem(item: sp, frame: NSRect(x: round(x), y: round(y), width: round(w), height: round(h))))
            }
            x += w + gap
        }
        if isNine, let n = laidOutItems.firstIndex(where: { $0.item.id == "tb_nine" }) {   // what is at its left is wider than what is at its right
            laidOutItems[n].frame.origin.x = max(round((bounds.width - laidOutItems[n].frame.width) / 2), laidOutItems[n - 1].frame.maxX + gap)
        }
        needsDisplay = true
    }

    // MARK: - Pointer Handling (Direct Touch + Mouse Fallback)

    override func mouseDown(with event: NSEvent) {
        if (CACurrentMediaTime() - lastDirectTouchTime) < 0.12 { return }
        mouseIsDown = true
        handlePointerDown(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        guard mouseIsDown else { return }
        mouseIsDown = false
        handlePointerUp(at: convert(event.locationInWindow, from: nil), cancelled: false)
    }

    /// The finger on a button counts no more.
    func letGo() {
        press = nil
        let wasFn = pressedID == "tb_fn"
        pressedID = nil
        needsDisplay = true
        if wasFn { _ = delegate?.topBarFn(down: false) }
    }

    private func handlePointerDown(at pt: NSPoint) {
        guard takesTouches else { return }
        let item = laidOutItems.first(where: { $0.frame.contains(pt) })?.item
        if let item, item.action == .fn, item.id == pressedID { return }   // a second finger on it changes nothing
        letGo()
        press = nine?.press()
        if item?.action != .fn || delegate?.topBarFn(down: true) == true { pressedID = item?.id }
    }

    private func handlePointerUp(at pt: NSPoint, cancelled: Bool) {
        defer { letGo() }
        guard !cancelled, pressedID != "tb_fn" else { return }
        if let pid = pressedID, let hit = laidOutItems.first(where: { $0.item.id == pid && $0.frame.insetBy(dx: -4, dy: -4).contains(pt) }) {
            let screenRect = window.map { $0.convertToScreen(convert(hit.frame, to: nil)) } ?? hit.frame
            delegate?.topBarDidTriggerAction(hit.item.action, anchorRectInScreen: screenRect)
        }
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setShouldSmoothFonts(true)

        let pal = OPDKeyboardPalette.resolve(isDark: isDarkAppearance, isFloating: isFloating)

        // Subtle divider line separating top bar from main keyplane
        let divColor = isDarkAppearance ? NSColor.white.withAlphaComponent(0.12) : NSColor.black.withAlphaComponent(0.08)
        divColor.setFill()
        NSRect(x: 10, y: bounds.height - 1.0, width: max(0, bounds.width - 20), height: 0.75).fill()

        drawItems(pal: pal)
    }

    private func drawItems(pal: OPDKeyboardPalette) {
        let font = NSFont.systemFont(ofSize: isFloating ? 12 : 13, weight: .medium)
        for lo in laidOutItems {
            let isPressed = (lo.item.id == pressedID)
            let isEmph = lo.item.isEmphasized
            let bg: OPDRGBA
            let fg: OPDRGBA
            var font = font
            if showsMarks {   // as the candidates look
                bg = isPressed ? pal.accentKeyBg : isEmph ? pal.standardKeyBg : OPDRGBA(0, 0, 0, 0)
                fg = isPressed ? pal.accentFg : pal.primaryFg
                font = .systemFont(ofSize: isFloating ? 15.5 : 17.5, weight: isEmph ? .semibold : .regular)
            } else if isPressed || isEmph {
                bg = isPressed ? pal.accentKeyPressedBg : pal.accentKeyBg
                fg = pal.accentFg
            } else {
                bg = pal.shortcutKeyBg
                fg = pal.primaryFg
            }
            nsColor(bg).setFill()
            NSBezierPath(roundedRect: lo.frame, xRadius: 9, yRadius: 9).fill()

            let color = nsColor(fg)
            if lo.item.action == .closeMarks { color.withAlphaComponent(0.25).setFill(); NSRect(x: lo.frame.minX - 2, y: lo.frame.minY + 4, width: 1, height: lo.frame.height - 8).fill() }
            if let sym = lo.item.symbol, !lo.item.label.isEmpty, lo.frame.width >= 56 {
                let cfg = NSImage.SymbolConfiguration(pointSize: isFloating ? 11 : 12, weight: .semibold)
                if let img = NSImage(systemSymbolName: sym, accessibilityDescription: lo.item.label)?.withSymbolConfiguration(cfg) {
                    let tsz = (lo.item.label as NSString).size(withAttributes: [.font: font])
                    let totalW = img.size.width + 4 + tsz.width
                    let x0 = round(lo.frame.midX - totalW * 0.5)
                    let tinted = tint(img, color: color)
                    tinted.draw(in: NSRect(x: x0, y: round(lo.frame.midY - img.size.height * 0.5), width: img.size.width, height: img.size.height))
                    (lo.item.label as NSString).draw(at: NSPoint(x: x0 + img.size.width + 4, y: round(lo.frame.midY - tsz.height * 0.5)), withAttributes: [.font: font, .foregroundColor: color])
                    continue
                }
            }
            if let sym = lo.item.symbol {
                drawSymbol(sym, size: isFloating ? 12.5 : 13.5, in: lo.frame, color: color)
            } else {
                drawCenteredText(lo.item.label, in: lo.frame, font: font, color: color, truncate: true)
            }
        }
    }

    private func drawCenteredText(_ text: String, in rect: NSRect, font: NSFont, color: NSColor, truncate: Bool = false) {
        let p = NSMutableParagraphStyle()
        p.alignment = .center
        p.lineBreakMode = truncate ? .byTruncatingMiddle : .byClipping
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: p]
        let sz = (text as NSString).size(withAttributes: attrs)
        let dr = NSRect(x: rect.minX, y: round(rect.midY - sz.height * 0.5), width: rect.width, height: ceil(sz.height))
        (text as NSString).draw(in: dr, withAttributes: attrs)
    }

    private func drawSymbol(_ name: String, size: CGFloat, in rect: NSRect, color: NSColor) {
        let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: .semibold)
        guard let img = NSImage(systemSymbolName: name, accessibilityDescription: name)?.withSymbolConfiguration(cfg) else { return }
        let t = tint(img, color: color)
        t.draw(in: NSRect(x: round(rect.midX - t.size.width * 0.5), y: round(rect.midY - t.size.height * 0.5), width: t.size.width, height: t.size.height))
    }

    private func tint(_ img: NSImage, color: NSColor) -> NSImage {
        NSImage(size: img.size, flipped: false) { r in
            img.draw(in: r)
            color.set()
            r.fill(using: .sourceAtop)
            return true
        }
    }

    private func nsColor(_ c: OPDRGBA) -> NSColor {
        NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: c.a)
    }
}
