// SPDX-License-Identifier: BSD-2-Clause-Patent
// The strip of candidates that takes the top bar's place while pinyin is being typed on the nine keys.
//
// Strictly decoupled from OPDMultiTouchKeyView's static Retina keyplane bitmap cache:
// candidate updates redraw ONLY this 44 pt strip (0 keyplane rebuilds!).
//
//        [ preedit pill (tap to commit raw) ] | [ horizontally scrollable candidates, min >= 44pt ]

import AppKit
import CoreText
import QuartzCore

@MainActor
protocol OPDCandidateBarDelegate: AnyObject {
    func candidateBarDidSelect(index: Int, generation: UInt64)
    func candidateBarDidTapPreeditRaw()
}

@MainActor
final class OPDStripTouchGR: NSGestureRecognizer {
    var onDown: ((NSPoint) -> Void)?
    var onMove: ((NSPoint) -> Void)?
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
        guard let v = view, let t = event.touches(matching: .moved, in: v).first else { return }
        onMove?(t.location(in: v))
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
final class OPDCandidateBarView: NSView {
    weak var nine: WujiNine?
    private(set) var press: WujiNine.Press?
    weak var delegate: OPDCandidateBarDelegate?

    var isDarkAppearance: Bool = true {
        didSet {
            if oldValue != isDarkAppearance {
                ctLineCache.removeAll(keepingCapacity: true)
                chipImageCache.removeAll(keepingCapacity: true)
                lastPreeditKey = ""
                needsDisplay = true
            }
        }
    }
    var isFloating: Bool = false {
        didSet {
            if oldValue != isFloating {
                ctLineCache.removeAll(keepingCapacity: true)
                chipImageCache.removeAll(keepingCapacity: true)
                lastPreeditKey = ""
                layoutComposingStrip()
                needsDisplay = true
            }
        }
    }

    var candidateState: OPDCandidateSnapshot = .empty {
        didSet {
            guard oldValue != candidateState else { return }
            let visualChanged =
                oldValue.isComposing != candidateState.isComposing ||
                oldValue.preedit != candidateState.preedit ||
                oldValue.candidates != candidateState.candidates ||
                oldValue.highlightedIndex != candidateState.highlightedIndex ||
                oldValue.page != candidateState.page ||
                oldValue.isLastPage != candidateState.isLastPage
            guard visualChanged else { return }
            let changedList = oldValue.candidates != candidateState.candidates || oldValue.isComposing != candidateState.isComposing
            if changedList {
                lastCandidateRefreshTime = CACurrentMediaTime()
                pressedCandidateIdx = nil   // the finger landed on another word
            }
            if !candidateState.isComposing || candidateState.page == 0 {
                scrollOffsetX = 0
            }
            let layoutChanged =
                oldValue.isComposing != candidateState.isComposing ||
                oldValue.preedit != candidateState.preedit ||
                oldValue.candidates != candidateState.candidates ||
                oldValue.page != candidateState.page
            if layoutChanged {
                layoutComposingStrip()
            }
            if window != nil && !isHidden {
                syncSublayers()
            } else {
                needsDisplay = true
            }
        }
    }

    private struct TextMetrics {
        let width: CGFloat
        let ascent: CGFloat
        let descent: CGFloat
    }
    private struct CachedCTLine {
        let line: CTLine
        let width: CGFloat
        let ascent: CGFloat
        let descent: CGFloat
    }
    private struct LaidOutCandidate {
        let index: Int
        let text: String
        let frame: NSRect // in unscrolled content coords inside candidateClipRect
    }

    private var preeditRect: NSRect = .zero
    private var candidateClipRect: NSRect = .zero
    private var laidOutCandidates: [LaidOutCandidate] = []
    private var candidateContentWidth: CGFloat = 0
    private var scrollOffsetX: CGFloat = 0

    // Bounded caches: eliminate repeated CoreText measurement, chip rasterization & SF Symbol tinting
    private var textMetricsCache: [String: TextMetrics] = [:]
    private var ctLineCache: [String: CachedCTLine] = [:]
    private var chipImageCache: [String: CGImage] = [:]

    // Pure GPU sublayer pool (eliminates 1.07 MB full-bar bitmap upload & RGBA->BGRA swizzle per keystroke!)
    private static let noImplicitActions: [String: CAAction] = [
        "position": NSNull(),
        "bounds": NSNull(),
        "contents": NSNull(),
        "contentsScale": NSNull(),
        "hidden": NSNull(),
        "opacity": NSNull(),
        "backgroundColor": NSNull(),
        "sublayers": NSNull(),
    ]
    private static let nativeBgraBitmapInfo: UInt32 =
        CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    private let dividerLayer: CALayer = {
        let l = CALayer()
        l.actions = noImplicitActions
        return l
    }()
    private let preeditLayer: CALayer = {
        let l = CALayer()
        l.actions = noImplicitActions
        l.contentsGravity = .resize
        l.isHidden = true
        return l
    }()
    private let candidateClipLayer: CALayer = {
        let l = CALayer()
        l.actions = noImplicitActions
        l.masksToBounds = true
        l.isHidden = true
        return l
    }()
    private let candidateChipLayers: [CALayer] = (0..<20).map { _ in
        let l = CALayer()
        l.actions = noImplicitActions
        l.contentsGravity = .resize
        l.isHidden = true
        return l
    }
    private var activeCandLayerCount: Int = 0
    private var lastPreeditKey: String = ""

    private func ensureSublayersAttached() {
        guard let root = layer else { return }
        if dividerLayer.superlayer !== root {
            root.actions = Self.noImplicitActions
            root.addSublayer(dividerLayer)
            root.addSublayer(preeditLayer)
            root.addSublayer(candidateClipLayer)
            for cl in candidateChipLayers {
                candidateClipLayer.addSublayer(cl)
            }
        }
    }

    // Cached fonts (zero per-frame NSFont allocation)
    private static let fontPreeditDocked   = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
    private static let fontPreeditFloating = NSFont.systemFont(ofSize: 12.0, weight: .semibold)
    private static let fontCandRegDocked   = NSFont.systemFont(ofSize: 17.5, weight: .regular)
    private static let fontCandRegFloating = NSFont.systemFont(ofSize: 15.5, weight: .regular)
    private static let fontCandBoldDocked  = NSFont.systemFont(ofSize: 17.5, weight: .semibold)
    private static let fontCandBoldFloat   = NSFont.systemFont(ofSize: 15.5, weight: .semibold)

    func debugCandidateSnapshots() -> [(index: Int, text: String, frame: NSRect)] {
        laidOutCandidates.map { c in
            let r = NSRect(x: candidateClipRect.minX + c.frame.minX - scrollOffsetX,
                           y: c.frame.minY,
                           width: c.frame.width,
                           height: c.frame.height)
            return (c.index, c.text, r)
        }
    }

    private var pressedCandidateIdx: Int?
    private var pressedPreedit: Bool = false
    private var isDraggingCandidates: Bool = false
    private var dragStartPt: NSPoint = .zero
    private var dragLastX: CGFloat = 0
    private var lastDirectTouchTime: CFTimeInterval = 0
    private var lastCandidateRefreshTime: CFTimeInterval = 0

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var wantsUpdateLayer: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.backgroundColor = NSColor.clear.cgColor
        ensureSublayersAttached()
        allowedTouchTypes = [.direct]

        let gr = OPDStripTouchGR()
        gr.onDown = { [weak self] pt in
            self?.lastDirectTouchTime = CACurrentMediaTime()
            self?.handlePointerDown(at: pt)
        }
        gr.onMove = { [weak self] pt in
            self?.lastDirectTouchTime = CACurrentMediaTime()
            self?.handlePointerMove(to: pt)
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
        layoutComposingStrip()
        needsDisplay = true
    }

    private func layoutComposingStrip() {
        guard candidateState.isComposing, bounds.width > 40 else {
            preeditRect = .zero
            candidateClipRect = .zero
            laidOutCandidates.removeAll(keepingCapacity: true)
            candidateContentWidth = 0
            return
        }
        let padX: CGFloat = isFloating ? 7 : 10
        let gap: CGFloat = 6
        let h = max(26, bounds.height - 6)
        let y = round((bounds.height - h) * 0.5)

        // Left: preedit anchor pill (uses cached CoreText metrics, shared with draw)
        let preFont = isFloating ? Self.fontPreeditFloating : Self.fontPreeditDocked
        let preTag = isFloating ? "pf" : "pd"
        let preText = candidateState.preedit.isEmpty ? "…" : candidateState.preedit
        let preTextW = cachedTextMetrics(preText, font: preFont, fontTag: preTag).width
        let maxPreW = min(bounds.width * 0.30, isFloating ? 96 : 168)
        let preW = round(min(max(preTextW + 18, 44), maxPreW))
        preeditRect = NSRect(x: padX, y: y, width: preW, height: h)

        // Right: scrollable candidate strip
        let clipX = preeditRect.maxX + gap
        let clipW = max(44, bounds.width - padX - clipX)
        candidateClipRect = NSRect(x: clipX, y: y, width: clipW, height: h)

        let candFont = isFloating ? Self.fontCandRegFloating : Self.fontCandRegDocked
        let candTag = isFloating ? "crf" : "crd"
        let minChipW: CGFloat = 44.0 // HI spec: even single-char candidates have >= 44 pt tap width!
        laidOutCandidates.removeAll(keepingCapacity: true)
        var cx: CGFloat = 0
        for (idx, word) in candidateState.candidates.enumerated() {
            let tw = cachedTextMetrics(word, font: candFont, fontTag: candTag).width
            let cw = round(max(minChipW, tw + 20))
            laidOutCandidates.append(LaidOutCandidate(index: idx, text: word, frame: NSRect(x: cx, y: 0, width: cw, height: h)))
            cx += cw + 4
        }
        candidateContentWidth = max(0, cx - 4)
        let maxScroll = max(0, candidateContentWidth - candidateClipRect.width)
        scrollOffsetX = min(max(scrollOffsetX, 0), maxScroll)
    }

    // MARK: - Pointer Handling (Direct Touch + Mouse Fallback)

    override func mouseDown(with event: NSEvent) {
        if (CACurrentMediaTime() - lastDirectTouchTime) < 0.12 { return }
        handlePointerDown(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseDragged(with event: NSEvent) {
        if (CACurrentMediaTime() - lastDirectTouchTime) < 0.12 { return }
        handlePointerMove(to: convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        if (CACurrentMediaTime() - lastDirectTouchTime) < 0.12 { return }
        handlePointerUp(at: convert(event.locationInWindow, from: nil), cancelled: false)
    }

    var takesTouches = true

    /// The finger on the strip counts no more.
    func letGo() {
        press = nil
        pressedCandidateIdx = nil
        pressedPreedit = false
        isDraggingCandidates = false
        dragStartPt = NSPoint(x: -1, y: -100)
        needsDisplay = true
    }

    private func handlePointerDown(at pt: NSPoint) {
        guard takesTouches, candidateState.isComposing else { return }
        press = nine?.press()
        dragStartPt = pt
        dragLastX = pt.x
        isDraggingCandidates = false
        pressedPreedit = preeditRect.contains(pt)
        let localX = pt.x - candidateClipRect.minX + scrollOffsetX
        pressedCandidateIdx = candidateClipRect.contains(pt) ? laidOutCandidates.first(where: { localX >= $0.frame.minX && localX <= $0.frame.maxX })?.index : nil
        needsDisplay = true
    }

    private func handlePointerMove(to pt: NSPoint) {
        guard candidateState.isComposing, candidateClipRect.insetBy(dx: 0, dy: -8).contains(dragStartPt) else { return }
        let dx = pt.x - dragLastX
        dragLastX = pt.x
        if !isDraggingCandidates && abs(pt.x - dragStartPt.x) > 8.0 {
            isDraggingCandidates = true
            pressedCandidateIdx = nil
        }
        if isDraggingCandidates {
            let maxScroll = max(0, candidateContentWidth - candidateClipRect.width)
            scrollOffsetX = min(max(scrollOffsetX - dx, 0), maxScroll)
            needsDisplay = true
        }
    }

    private func handlePointerUp(at pt: NSPoint, cancelled: Bool) {
        defer { press = nil }
        let hadPressed = (pressedCandidateIdx != nil || pressedPreedit)
        defer {
            pressedCandidateIdx = nil
            pressedPreedit = false
            isDraggingCandidates = false
            if hadPressed {
                needsDisplay = true
            }
        }
        guard !cancelled, candidateState.isComposing else { return }
        if pressedPreedit && preeditRect.contains(pt) {
            delegate?.candidateBarDidTapPreeditRaw()
        } else if !isDraggingCandidates, let idx = pressedCandidateIdx, candidateClipRect.contains(pt) {
            // Brief 70 ms accidental-tap guard right after candidate list refreshed while finger wasn't down
            let sinceRefresh = CACurrentMediaTime() - lastCandidateRefreshTime
            guard sinceRefresh >= 0.070 || idx == 0 else { return }
            delegate?.candidateBarDidSelect(index: idx, generation: candidateState.generation)
        }
    }

    // MARK: - Pure Sublayer Rendering (Per-Chip Native BGRA8 Cache, Zero 1 MB Full-Bar Upload!)

    override func updateLayer() {
        syncSublayers()
    }

    /// Synchronously updates top bar sublayers (used by offscreen tests & updateLayer).
    func syncLayerNow() {
        syncSublayers()
    }

    private func syncSublayers() {
        ensureSublayersAttached()
        guard bounds.width > 4, bounds.height > 4 else { return }
        let scale = max(1.0, window?.backingScaleFactor ?? 2.0)
        let pal = OPDKeyboardPalette.resolve(isDark: isDarkAppearance, isFloating: isFloating)

        dividerLayer.frame = CGRect(x: 10, y: bounds.height - 1.0, width: max(0, bounds.width - 20), height: 0.75)
        dividerLayer.backgroundColor = isDarkAppearance ? CGColor(gray: 1.0, alpha: 0.12) : CGColor(gray: 0.0, alpha: 0.08)

        if candidateState.isComposing {
            syncComposingSublayers(pal: pal, scale: scale)
        } else {
            hideComposingSublayers()
        }
    }

    private func hideComposingSublayers() {
        if !preeditLayer.isHidden { preeditLayer.isHidden = true }
        if !candidateClipLayer.isHidden { candidateClipLayer.isHidden = true }
        if activeCandLayerCount > 0 {
            for i in 0..<activeCandLayerCount {
                candidateChipLayers[i].isHidden = true
            }
            activeCandLayerCount = 0
        }
    }

    private func syncComposingSublayers(pal: OPDKeyboardPalette, scale: CGFloat) {
        let scaleTag = Int((scale * 10).rounded())

        // 1. Preedit pill (tiny ~70x38 pt native BGRA8 chip, cached by key)
        if preeditRect.width > 1 && preeditRect.height > 1 {
            let preBg = pressedPreedit ? pal.accentKeyBg : pal.functionKeyBg
            let preFg = pressedPreedit ? pal.accentFg : pal.primaryFg
            let preFont = isFloating ? Self.fontPreeditFloating : Self.fontPreeditDocked
            let preTag = isFloating ? "pf" : "pd"
            let preKey = "pre|\(candidateState.preedit)|\(pressedPreedit ? 1 : 0)|\(isDarkAppearance ? 1 : 0)|\(isFloating ? 1 : 0)|\(Int(preeditRect.width))x\(Int(preeditRect.height))@\(scaleTag)"
            preeditLayer.frame = preeditRect
            preeditLayer.contentsScale = scale
            if preKey != lastPreeditKey || preeditLayer.contents == nil {
                lastPreeditKey = preKey
                preeditLayer.contents = cachedTextChipImage(
                    cacheKey: preKey,
                    size: preeditRect.size,
                    bg: preBg,
                    text: candidateState.preedit,
                    insetX: 6,
                    font: preFont,
                    fontTag: preTag,
                    fg: preFg,
                    truncate: true,
                    scale: scale
                )
            }
            if preeditLayer.isHidden { preeditLayer.isHidden = false }
        } else if !preeditLayer.isHidden {
            preeditLayer.isHidden = true
        }

        // 2. Scrollable visible candidate chips (only visible chips, each ~50x38 pt cached by word+state!)
        candidateClipLayer.frame = candidateClipRect
        if candidateClipLayer.isHidden { candidateClipLayer.isHidden = false }

        let candFont = isFloating ? Self.fontCandRegFloating : Self.fontCandRegDocked
        let candTag = isFloating ? "crf" : "crd"
        let boldFont = isFloating ? Self.fontCandBoldFloat : Self.fontCandBoldDocked
        let boldTag = isFloating ? "cbf" : "cbd"
        let topHighlightAlpha: CGFloat = isDarkAppearance ? 0.65 : 0.90
        let topHighlightBg = OPDRGBA(
            pal.standardKeyBg.r,
            pal.standardKeyBg.g,
            pal.standardKeyBg.b,
            pal.standardKeyBg.a * topHighlightAlpha
        )

        var slot = 0
        for c in laidOutCandidates {
            let localX = c.frame.minX - scrollOffsetX
            if localX + c.frame.width < 0 || localX > candidateClipRect.width { continue }
            guard slot < candidateChipLayers.count else { break }

            let isSel = (c.index == pressedCandidateIdx)
            let isTop = (c.index == candidateState.highlightedIndex)
            let stateTag = isSel ? 2 : (isTop ? 1 : 0)
            let chipKey = "c|\(c.text)|\(stateTag)|\(isDarkAppearance ? 1 : 0)|\(isFloating ? 1 : 0)|\(Int(c.frame.width))x\(Int(c.frame.height))@\(scaleTag)"
            let bg: OPDRGBA? = isSel ? pal.accentKeyBg : (isTop ? topHighlightBg : nil)
            let fg: OPDRGBA = isSel ? pal.accentFg : pal.primaryFg
            let img = cachedTextChipImage(
                cacheKey: chipKey,
                size: c.frame.size,
                bg: bg,
                text: c.text,
                insetX: 0,
                font: isTop ? boldFont : candFont,
                fontTag: isTop ? boldTag : candTag,
                fg: fg,
                truncate: false,
                scale: scale
            )

            let cl = candidateChipLayers[slot]
            cl.frame = CGRect(x: localX, y: 0, width: c.frame.width, height: c.frame.height)
            cl.contentsScale = scale
            if (cl.contents as AnyObject?) !== (img as AnyObject?) {
                cl.contents = img
            }
            if cl.isHidden { cl.isHidden = false }
            slot += 1
        }
        if slot < activeCandLayerCount {
            for i in slot..<activeCandLayerCount {
                candidateChipLayers[i].isHidden = true
            }
        }
        activeCandLayerCount = slot
    }

    private func makeNativeBgraContext(size: NSSize, scale: CGFloat) -> CGContext? {
        let pxW = max(1, Int(round(size.width * scale)))
        let pxH = max(1, Int(round(size.height * scale)))
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: pxW,
                height: pxH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: cs,
                bitmapInfo: Self.nativeBgraBitmapInfo
              ) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1.0, y: -1.0)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setShouldSmoothFonts(true)
        return ctx
    }

    private func cachedTextChipImage(
        cacheKey: String,
        size: NSSize,
        bg: OPDRGBA?,
        text: String,
        insetX: CGFloat,
        font: NSFont,
        fontTag: String,
        fg: OPDRGBA,
        truncate: Bool,
        scale: CGFloat
    ) -> CGImage? {
        if let hit = chipImageCache[cacheKey] { return hit }
        guard let ctx = makeNativeBgraContext(size: size, scale: scale) else { return nil }
        let localRect = NSRect(origin: .zero, size: size)
        if let bg {
            fillRoundedRect(localRect, radius: 9, color: cgColor(bg), in: ctx)
        }
        drawCenteredCTLine(text, in: localRect.insetBy(dx: insetX, dy: 0), font: font, fontTag: fontTag, color: fg, truncate: truncate, in: ctx)
        guard let img = ctx.makeImage() else { return nil }
        if chipImageCache.count >= 256 {
            chipImageCache.removeAll(keepingCapacity: true)
        }
        chipImageCache[cacheKey] = img
        return img
    }

    override func draw(_ dirtyRect: NSRect) {
        // Not invoked when wantsUpdateLayer == true; kept as fallback only.
        syncSublayers()
    }

    private func fillRoundedRect(_ rect: CGRect, radius: CGFloat, color: CGColor, in ctx: CGContext) {
        let r = min(radius, min(rect.width, rect.height) * 0.5)
        ctx.setFillColor(color)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil))
        ctx.fillPath()
    }

    private func colorKey(_ c: OPDRGBA) -> String {
        "\(Int((c.r * 255).rounded())),\(Int((c.g * 255).rounded())),\(Int((c.b * 255).rounded())),\(Int((c.a * 255).rounded()))"
    }

    private func cachedTextMetrics(_ text: String, font: NSFont, fontTag: String) -> TextMetrics {
        let key = "\(fontTag)|\(text)"
        if let hit = textMetricsCache[key] { return hit }
        let attr = NSAttributedString(string: text, attributes: [.font: font])
        let line = CTLineCreateWithAttributedString(attr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let m = TextMetrics(width: width, ascent: ascent, descent: descent)
        if textMetricsCache.count >= 512 {
            textMetricsCache.removeAll(keepingCapacity: true)
        }
        textMetricsCache[key] = m
        return m
    }

    private func cachedCTLine(_ text: String, font: NSFont, fontTag: String, color: OPDRGBA) -> CachedCTLine {
        let key = "\(fontTag)|\(colorKey(color))|\(text)"
        if let hit = ctLineCache[key] { return hit }
        let attr = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: nsColor(color)])
        let line = CTLineCreateWithAttributedString(attr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let cl = CachedCTLine(line: line, width: width, ascent: ascent, descent: descent)
        if ctLineCache.count >= 256 {
            ctLineCache.removeAll(keepingCapacity: true)
        }
        ctLineCache[key] = cl
        // Also populate width cache so subsequent layout passes hit without re-measuring
        let mKey = "\(fontTag)|\(text)"
        if textMetricsCache[mKey] == nil {
            if textMetricsCache.count >= 512 { textMetricsCache.removeAll(keepingCapacity: true) }
            textMetricsCache[mKey] = TextMetrics(width: width, ascent: ascent, descent: descent)
        }
        return cl
    }

    private func drawCenteredCTLine(
        _ text: String,
        in rect: NSRect,
        font: NSFont,
        fontTag: String,
        color: OPDRGBA,
        truncate: Bool,
        in ctx: CGContext
    ) {
        guard !text.isEmpty, rect.width > 1 else { return }
        let cl = cachedCTLine(text, font: font, fontTag: fontTag, color: color)
        var lineToDraw = cl.line
        var drawWidth = cl.width
        if truncate && drawWidth > rect.width {
            let ellip = cachedCTLine("…", font: font, fontTag: fontTag, color: color)
            if let trunc = CTLineCreateTruncatedLine(cl.line, Double(rect.width), .middle, ellip.line) {
                lineToDraw = trunc
                drawWidth = CGFloat(CTLineGetTypographicBounds(trunc, nil, nil, nil))
            }
        }
        let x = round(rect.midX - min(drawWidth, rect.width) * 0.5)
        let baselineY = round(rect.midY + (cl.ascent - cl.descent) * 0.5)
        ctx.saveGState()
        if drawWidth > rect.width {
            ctx.clip(to: rect)
        }
        ctx.textMatrix = CGAffineTransform(scaleX: 1.0, y: -1.0)
        ctx.textPosition = CGPoint(x: x, y: baselineY)
        CTLineDraw(lineToDraw, ctx)
        ctx.restoreGState()
    }

    private func nsColor(_ c: OPDRGBA) -> NSColor {
        NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: c.a)
    }

    private func cgColor(_ c: OPDRGBA) -> CGColor {
        CGColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: c.a)
    }
}

