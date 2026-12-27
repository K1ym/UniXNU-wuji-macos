// SPDX-License-Identifier: BSD-2-Clause-Patent
// Non-Activating 1:1 iPadOS 26/27 Liquid Glass Virtual Keyboard Panel,
// Floating Mini Mode, Adaptive Light/Dark Appearance, Carbon TIS Globe Picker,
// Long-Press Variants Bar, and Edge Trigger Capsule.
//
// STRICT VISUAL RULE: 100% macOS native SF Symbols — ZERO Emoji characters.

import AppKit
import CoreGraphics
import Foundation
import QuartzCore
import SwiftUI

// -----------------------------------------------------------------------------
// Stage 1 (P0): Zero-Allocation Pre-Warmed CoreGraphics Variants Bar
// Replaces destructive NSHostingView(.glassEffect) recreation on every 40 pt scrub!
// -----------------------------------------------------------------------------
final class OPDVariantsBarView: NSView {
    var variants: [OPDKeyVariant] = [] { didSet { needsDisplay = true } }
    var selectedIndex: Int = 0 { didSet { if oldValue != selectedIndex { needsDisplay = true } } }
    var isDark: Bool = true { didSet { if oldValue != isDark { needsDisplay = true } } }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setShouldSmoothFonts(true)

        let card = bounds.insetBy(dx: 4, dy: 4)
        let bgPath = NSBezierPath(roundedRect: card, xRadius: 14, yRadius: 14)
        (isDark ? NSColor(calibratedWhite: 0.16, alpha: 0.94) : NSColor(calibratedWhite: 0.97, alpha: 0.96)).setFill()
        bgPath.fill()
        (isDark ? NSColor.white.withAlphaComponent(0.24) : NSColor.black.withAlphaComponent(0.14)).setStroke()
        bgPath.lineWidth = 0.8
        bgPath.stroke()

        let cellW: CGFloat = 38.0
        let cellH: CGFloat = card.height - 10.0
        let startX: CGFloat = card.minX + 6.0
        let cellY: CGFloat = card.minY + 5.0
        let font = NSFont.systemFont(ofSize: 20, weight: .medium)

        for (idx, v) in variants.enumerated() {
            let r = NSRect(x: startX + CGFloat(idx) * cellW, y: cellY, width: cellW - 2, height: cellH)
            let isSel = (idx == selectedIndex)
            if isSel {
                let sp = NSBezierPath(roundedRect: r, xRadius: 9, yRadius: 9)
                NSColor(calibratedRed: 0.04, green: 0.52, blue: 1.0, alpha: 0.96).setFill()
                sp.fill()
            }
            let fg: NSColor = isSel ? .white : (isDark ? .white : NSColor(calibratedWhite: 0.1, alpha: 0.96))
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: fg]
            let label = v.display as NSString
            let sz = label.size(withAttributes: attrs)
            label.draw(at: NSPoint(x: round(r.midX - sz.width * 0.5), y: round(r.midY - sz.height * 0.5)), withAttributes: attrs)
        }
    }
}

// -----------------------------------------------------------------------------
// Ultra-Fast Pre-Warmed CoreGraphics Key Callout Popup (iPadOS Magnified Preview)
// Zero SwiftUI allocation per keypress -> < 0.2 ms update at 120 Hz.
// -----------------------------------------------------------------------------
final class OPDKeyCalloutView: NSView {
    var text: String = "" { didSet { if oldValue != text { needsDisplay = true } } }
    var isFlick: Bool = false { didSet { if oldValue != isFlick { needsDisplay = true } } }
    var isDark: Bool = true { didSet { if oldValue != isDark { needsDisplay = true } } }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setShouldSmoothFonts(true)

        let card = bounds.insetBy(dx: 5, dy: 5)
        let corner: CGFloat = 12.0
        let path = NSBezierPath(roundedRect: card, xRadius: corner, yRadius: corner)

        // Subtle elevation shadow
        ctx.saveGState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(isDark ? 0.55 : 0.28)
        shadow.shadowBlurRadius = 7.0
        shadow.shadowOffset = NSSize(width: 0, height: -2.0)
        shadow.set()

        let fill: NSColor
        if isFlick {
            fill = NSColor(calibratedRed: 0.04, green: 0.52, blue: 1.0, alpha: 0.96)
        } else if isDark {
            fill = NSColor(calibratedWhite: 0.24, alpha: 0.96)
        } else {
            fill = NSColor(calibratedWhite: 0.99, alpha: 0.98)
        }
        fill.setFill()
        path.fill()
        ctx.restoreGState()

        // Crisp specular rim
        let rim = isFlick
            ? NSColor.white.withAlphaComponent(0.45)
            : (isDark ? NSColor.white.withAlphaComponent(0.32) : NSColor.black.withAlphaComponent(0.14))
        rim.setStroke()
        path.lineWidth = 0.8
        path.stroke()

        // Magnified glyph
        let fg: NSColor = (isFlick || isDark) ? .white : NSColor(calibratedWhite: 0.08, alpha: 0.98)
        let fontSize: CGFloat = text.count > 1 ? 20.0 : 28.0
        let font = NSFont.systemFont(ofSize: fontSize, weight: isFlick ? .semibold : .regular)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: fg]
        let sz = (text as NSString).size(withAttributes: attrs)
        let pt = NSPoint(x: round(card.midX - sz.width * 0.5), y: round(card.midY - sz.height * 0.5))
        (text as NSString).draw(at: pt, withAttributes: attrs)
    }
}

enum OPDKeyboardThemeMode: Int, CaseIterable {
    case system = 0
    case light = 1
    case dark = 2

    var label: String {
        switch self {
        case .system: return "自动"
        case .light:  return "浅色"
        case .dark:   return "深色"
        }
    }

    var symbol: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light:  return "sun.max.fill"
        case .dark:   return "moon.fill"
        }
    }
}

enum OPDKeyboardPresentationMode: Int, CaseIterable {
    case docked = 0
    case floating = 1
    case split = 2

    var label: String {
        switch self {
        case .docked:   return "停靠"
        case .floating: return "悬浮"
        case .split:    return "分裂"
        }
    }

    var symbol: String {
        switch self {
        case .docked:   return "rectangle.bottomhalf.inset.filled"
        case .floating: return "macwindow.on.rectangle"
        case .split:    return "rectangle.split.2x1"
        }
    }
}

// -----------------------------------------------------------------------------
// Strictly Non-Activating Transparent Floating Panel (NEVER steals key focus!)
// -----------------------------------------------------------------------------
final class OPDNonActivatingPanel: NSPanel {
    var placeOnLockScreen: (@MainActor (NSWindow) -> Void)?

    override func orderFrontRegardless() {
        super.orderFrontRegardless()
        placeOnLockScreen?(self)   // every time: ordering in can put a window back on the desktop
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// -----------------------------------------------------------------------------
// SwiftUI Native macOS 26/27 Liquid Glass Backdrop View (Adaptive Light / Dark)
// -----------------------------------------------------------------------------
@available(macOS 26.0, *)
private struct OPDKeyboardGlassBackdrop: View {
    let isDark: Bool
    let isFloating: Bool
    let cornerRadius: CGFloat
    let isSplit: Bool

    var body: some View {
        let pal = OPDKeyboardPalette.resolve(isDark: isDark, isFloating: isFloating)
        let tint = Color(.sRGB, red: pal.backdropTint.r, green: pal.backdropTint.g, blue: pal.backdropTint.b, opacity: pal.backdropTint.a)
        let strokeColor = Color(.sRGB, red: pal.backdropStroke.r, green: pal.backdropStroke.g, blue: pal.backdropStroke.b, opacity: pal.backdropStroke.a)
        Group {
            if isSplit {
                GeometryReader { geo in
                    let wingW = max(120, (geo.size.width - 8) * 0.405)
                    HStack(spacing: 0) {
                        glassCard(tint: tint, stroke: strokeColor)
                            .frame(width: wingW)
                        Spacer(minLength: 0)
                        glassCard(tint: tint, stroke: strokeColor)
                            .frame(width: wingW)
                    }
                    .padding(4)
                }
            } else {
                glassCard(tint: tint, stroke: strokeColor)
                    .padding(4)
            }
        }
        .environment(\.colorScheme, isDark ? .dark : .light)
    }

    private func glassCard(tint: Color, stroke: Color) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return ZStack {
            // Luminance-stabilizing backing ensures >= 4.5:1 readability even over pure white / saturated icons
            shape.fill(tint)
            shape
                .fill(Color.clear)
                .glassEffect(.regular.tint(tint.opacity(0.65)), in: shape)
        }
        .shadow(color: Color.black.opacity(isFloating ? 0.36 : 0.18), radius: isFloating ? 18 : 8, x: 0, y: isFloating ? 8 : 2)
        .overlay(shape.strokeBorder(stroke, lineWidth: 0.75))
    }
}

// -----------------------------------------------------------------------------
// Non-Activating Liquid Glass Popover (Globe IME Picker / Dock-Float Menu / Variants)
// -----------------------------------------------------------------------------
@available(macOS 26.0, *)
private struct OPDGlobePickerView: View {
    let sources: [OPDInputSourceItem]
    let isDark: Bool
    let onSelect: (OPDInputSourceItem) -> Void

    var body: some View {
        let tint = isDark ? Color.black.opacity(0.36) : Color.white.opacity(0.72)
        VStack(alignment: .leading, spacing: 3) {
            ForEach(sources) { src in
                Button {
                    onSelect(src)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: src.isSelected ? "checkmark" : "globe")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(src.isSelected ? Color(red: 0.04, green: 0.52, blue: 1.0) : (isDark ? .white.opacity(0.65) : .black.opacity(0.55)))
                            .frame(width: 14)
                        Text(src.localizedName)
                            .font(.system(size: 12.5, weight: src.isSelected ? .semibold : .regular))
                            .foregroundStyle(isDark ? .white : Color(white: 0.10))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        src.isSelected
                            ? Color(red: 0.04, green: 0.52, blue: 1.0).opacity(isDark ? 0.24 : 0.14)
                            : Color.clear,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(7)
        .frame(minWidth: 168)
        .glassEffect(.regular.tint(tint), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(6)
        .environment(\.colorScheme, isDark ? .dark : .light)
    }
}

// -----------------------------------------------------------------------------
// Remote-Desktop Style macOS Desktop Combo Deck Popover (Non-Activating Liquid Glass)
// One-tap macOS Window / Mission Control / Edit / System / Terminal shortcuts!
// -----------------------------------------------------------------------------
private struct OPDComboDeckItem: Identifiable {
    let id: String
    let keys: String
    let title: String
    let mods: UInt8
    let usage: UInt8
}

@available(macOS 26.0, *)
private struct OPDComboDeckPopoverView: View {
    let isDark: Bool
    let onFire: (UInt8, UInt8) -> Void
    let onClose: () -> Void

    private static let sections: [(title: String, icon: String, items: [OPDComboDeckItem])] = [
        ("窗口与多任务", "macwindow.on.rectangle", [
            .init(id: "w_tab",   keys: "⌘Tab",  title: "切应用",   mods: OPDHidMod.cmd,                  usage: OPDHidKey.tab),
            .init(id: "w_win",   keys: "⌘`",    title: "切同窗",   mods: OPDHidMod.cmd,                  usage: OPDHidKey.grave),
            .init(id: "w_mc",    keys: "⌃↑",    title: "调度中心", mods: OPDHidMod.ctrl,                 usage: OPDHidKey.upArrow),
            .init(id: "w_full",  keys: "⌃⌘F",   title: "全屏",     mods: OPDHidMod.ctrl | OPDHidMod.cmd, usage: OPDHidKey.f),
            .init(id: "w_left",  keys: "⌃←",    title: "左桌面",   mods: OPDHidMod.ctrl,                 usage: OPDHidKey.leftArrow),
            .init(id: "w_right", keys: "⌃→",    title: "右桌面",   mods: OPDHidMod.ctrl,                 usage: OPDHidKey.rightArrow),
            .init(id: "w_hide",  keys: "⌘H",    title: "隐藏",     mods: OPDHidMod.cmd,                  usage: OPDHidKey.h),
            .init(id: "w_min",   keys: "⌘M",    title: "最小化",   mods: OPDHidMod.cmd,                  usage: OPDHidKey.m),
            .init(id: "w_close", keys: "⌘W",    title: "关标签",   mods: OPDHidMod.cmd,                  usage: OPDHidKey.w),
            .init(id: "w_quit",  keys: "⌘Q",    title: "退出应用", mods: OPDHidMod.cmd,                  usage: OPDHidKey.q),
            .init(id: "w_newt",  keys: "⌘T",    title: "新标签",   mods: OPDHidMod.cmd,                  usage: OPDHidKey.t),
            .init(id: "w_neww",  keys: "⌘N",    title: "新建窗口", mods: OPDHidMod.cmd,                  usage: OPDHidKey.n),
        ]),
        ("编辑与开发", "slider.horizontal.3", [
            .init(id: "e_copy",  keys: "⌘C",    title: "复制",     mods: OPDHidMod.cmd,                                   usage: OPDHidKey.c),
            .init(id: "e_paste", keys: "⌘V",    title: "粘贴",     mods: OPDHidMod.cmd,                                   usage: OPDHidKey.v),
            .init(id: "e_plain", keys: "⌥⇧⌘V",  title: "纯文本",   mods: OPDHidMod.opt | OPDHidMod.shift | OPDHidMod.cmd, usage: OPDHidKey.v),
            .init(id: "e_cut",   keys: "⌘X",    title: "剪切",     mods: OPDHidMod.cmd,                                   usage: OPDHidKey.x),
            .init(id: "e_all",   keys: "⌘A",    title: "全选",     mods: OPDHidMod.cmd,                                   usage: OPDHidKey.a),
            .init(id: "e_undo",  keys: "⌘Z",    title: "撤销",     mods: OPDHidMod.cmd,                                   usage: OPDHidKey.z),
            .init(id: "e_redo",  keys: "⇧⌘Z",   title: "重做",     mods: OPDHidMod.shift | OPDHidMod.cmd,                 usage: OPDHidKey.z),
            .init(id: "e_find",  keys: "⌘F",    title: "查找",     mods: OPDHidMod.cmd,                                   usage: OPDHidKey.f),
            .init(id: "e_save",  keys: "⌘S",    title: "保存",     mods: OPDHidMod.cmd,                                   usage: OPDHidKey.s),
            .init(id: "e_rel",   keys: "⌘R",    title: "刷新",     mods: OPDHidMod.cmd,                                   usage: OPDHidKey.r),
            .init(id: "e_pal",   keys: "⇧⌘P",   title: "命令板",   mods: OPDHidMod.shift | OPDHidMod.cmd,                 usage: OPDHidKey.p),
            .init(id: "e_pref",  keys: "⌘,",    title: "设置",     mods: OPDHidMod.cmd,                                   usage: OPDHidKey.comma),
        ]),
        ("系统与终端", "terminal", [
            .init(id: "s_spot",  keys: "⌘Space", title: "聚焦搜索", mods: OPDHidMod.cmd,                  usage: OPDHidKey.space),
            .init(id: "s_shot4", keys: "⇧⌘4",    title: "区域截屏", mods: OPDHidMod.shift | OPDHidMod.cmd,usage: OPDHidKey.num4),
            .init(id: "s_shot5", keys: "⇧⌘5",    title: "录屏工具", mods: OPDHidMod.shift | OPDHidMod.cmd,usage: OPDHidKey.num5),
            .init(id: "s_fq",    keys: "⌥⌘Esc",  title: "强制退出", mods: OPDHidMod.opt | OPDHidMod.cmd,  usage: OPDHidKey.escape),
            .init(id: "s_dock",  keys: "⌥⌘D",    title: "程序坞",   mods: OPDHidMod.opt | OPDHidMod.cmd,  usage: OPDHidKey.d),
            .init(id: "s_ime",   keys: "⌃Space", title: "切输入法", mods: OPDHidMod.ctrl,                 usage: OPDHidKey.space),
            .init(id: "s_cc",    keys: "⌃C",     title: "终端中断", mods: OPDHidMod.ctrl,                 usage: OPDHidKey.c),
            .init(id: "s_cd",    keys: "⌃D",     title: "EOF 退出", mods: OPDHidMod.ctrl,                 usage: OPDHidKey.d),
            .init(id: "s_ck",    keys: "⌘K",     title: "清屏",     mods: OPDHidMod.cmd,                  usage: OPDHidKey.k),
            .init(id: "s_tterm", keys: "⌃`",     title: "切终端",   mods: OPDHidMod.ctrl,                 usage: OPDHidKey.grave),
            .init(id: "s_fdel",  keys: "Del",    title: "前向删",   mods: 0,                              usage: OPDHidKey.forwardDelete),
            .init(id: "s_esc",   keys: "Esc",    title: "退出/取消", mods: 0,                             usage: OPDHidKey.escape),
        ]),
    ]

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 4)

    var body: some View {
        let tint = isDark ? Color.black.opacity(0.42) : Color.white.opacity(0.84)
        let fg: Color = isDark ? .white : Color(white: 0.10)
        let subFg: Color = isDark ? .white.opacity(0.66) : Color(white: 0.36)
        let tileBg: Color = isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.06)

        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "command.square.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(red: 0.04, green: 0.52, blue: 1.0))
                Text("macOS 桌面常用组合键")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(fg)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(subFg)
                }
                .buttonStyle(.plain)
            }

            ForEach(Array(Self.sections.enumerated()), id: \.offset) { _, sec in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        Image(systemName: sec.icon)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(subFg)
                        Text(sec.title)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(subFg)
                    }
                    LazyVGrid(columns: columns, spacing: 4) {
                        ForEach(sec.items) { item in
                            Button {
                                onFire(item.mods, item.usage)
                            } label: {
                                VStack(spacing: 1) {
                                    Text(item.keys)
                                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                                        .foregroundStyle(fg)
                                        .lineLimit(1)
                                    Text(item.title)
                                        .font(.system(size: 9.5, weight: .medium))
                                        .foregroundStyle(subFg)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                                .padding(.horizontal, 3)
                                .background(tileBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(11)
        .frame(width: 424)
        .glassEffect(.regular.tint(tint), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(6)
        .environment(\.colorScheme, isDark ? .dark : .light)
    }
}

@available(macOS 26.0, *)
private struct OPDDockFloatMenuView: View {
    let currentMode: OPDKeyboardPresentationMode
    let isDark: Bool
    let onChoose: (OPDKeyboardPresentationMode) -> Void
    let onDismiss: () -> Void

    var body: some View {
        let tint = isDark ? Color.black.opacity(0.36) : Color.white.opacity(0.72)
        VStack(alignment: .leading, spacing: 3) {
            menuRow(icon: "rectangle.bottomhalf.inset.filled", title: "停靠底部全宽", selected: currentMode == .docked) {
                onChoose(.docked)
            }
            menuRow(icon: "macwindow.on.rectangle", title: "悬浮迷你键盘", selected: currentMode == .floating) {
                onChoose(.floating)
            }
            menuRow(icon: "rectangle.split.2x1", title: "分裂拇指键盘", selected: currentMode == .split) {
                onChoose(.split)
            }
            menuRow(icon: "keyboard.chevron.compact.down", title: "收起键盘", selected: false) {
                onDismiss()
            }
        }
        .padding(7)
        .frame(width: 162)
        .glassEffect(.regular.tint(tint), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(6)
        .environment(\.colorScheme, isDark ? .dark : .light)
    }

    private func menuRow(icon: String, title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: selected ? "checkmark" : icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(selected ? Color(red: 0.04, green: 0.52, blue: 1.0) : (isDark ? .white : Color(white: 0.12)))
                    .frame(width: 16)
                Text(title)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                    .foregroundStyle(isDark ? .white : Color(white: 0.10))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                selected ? Color(red: 0.04, green: 0.52, blue: 1.0).opacity(isDark ? 0.24 : 0.14) : Color.clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// -----------------------------------------------------------------------------
// Draggable Floating Edge Trigger Capsule
// -----------------------------------------------------------------------------
@available(macOS 26.0, *)
private struct OPDEdgeCapsuleView: View {
    let isKeyboardVisible: Bool
    let isDark: Bool

    var body: some View {
        let tint = isDark ? Color.black.opacity(0.28) : Color.white.opacity(0.55)
        ZStack {
            Circle()
                .fill(isKeyboardVisible ? Color(red: 0.04, green: 0.52, blue: 1.0).opacity(0.88) : Color.clear)
                .frame(width: 38, height: 38)
            Image(systemName: isKeyboardVisible ? "keyboard.chevron.compact.down" : "keyboard")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(isKeyboardVisible ? .white : (isDark ? .white.opacity(0.92) : Color(white: 0.12)))
        }
        .frame(width: 38, height: 38)
        .glassEffect(.clear.tint(tint).interactive(), in: .circle)
        .padding(5)
        .environment(\.colorScheme, isDark ? .dark : .light)
    }
}

@available(macOS 26.0, *)
@MainActor
private final class OPDCapsuleDirectTouchGR: NSGestureRecognizer {
    weak var capsuleView: OPDEdgeCapsuleDragView?

    init(capsuleView: OPDEdgeCapsuleDragView) {
        self.capsuleView = capsuleView
        super.init(target: nil, action: nil)
        allowedTouchTypes = [.direct]
        delaysPrimaryMouseButtonEvents = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not used")
    }

    override func touchesBegan(with event: NSEvent) {
        guard let v = capsuleView, let t = event.touches(matching: .began, in: v).first else { return }
        v.handleDirectDown(localPt: t.location(in: v))
        if state == .possible { state = .began }
    }

    override func touchesMoved(with event: NSEvent) {
        guard let v = capsuleView, let t = event.touches(matching: .moved, in: v).first else { return }
        v.handleDirectMove(localPt: t.location(in: v))
        if state == .began || state == .changed { state = .changed }
    }

    override func touchesEnded(with event: NSEvent) {
        guard let v = capsuleView else { return }
        v.handleDirectUp(cancelled: false)
        state = .ended
    }

    override func touchesCancelled(with event: NSEvent) {
        guard let v = capsuleView else { return }
        v.handleDirectUp(cancelled: true)
        state = .cancelled
    }
}

@available(macOS 26.0, *)
final class OPDEdgeCapsuleDragView: NSView {
    var onTap: (() -> Void)?
    var onDragDelta: ((NSPoint, Bool) -> Void)?
    private var downScreenPt: NSPoint = .zero
    private var lastScreenPt: NSPoint = .zero
    private var moved: Bool = false
    private var mouseIsDown = false
    private var lastDirectTouchTime: CFTimeInterval = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        allowedTouchTypes = [.direct]
        addGestureRecognizer(OPDCapsuleDirectTouchGR(capsuleView: self))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not used")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func screenPt(forLocal pt: NSPoint) -> NSPoint {
        guard let win = window else { return NSEvent.mouseLocation }
        return win.convertPoint(toScreen: convert(pt, to: nil))
    }

    func handleDirectDown(localPt: NSPoint) {
        lastDirectTouchTime = CACurrentMediaTime()
        downScreenPt = screenPt(forLocal: localPt)
        lastScreenPt = downScreenPt
        moved = false
    }

    func handleDirectMove(localPt: NSPoint) {
        lastDirectTouchTime = CACurrentMediaTime()
        let cur = screenPt(forLocal: localPt)
        if hypot(cur.x - downScreenPt.x, cur.y - downScreenPt.y) > 7 {
            moved = true
        }
        if moved {
            onDragDelta?(NSPoint(x: cur.x - lastScreenPt.x, y: cur.y - lastScreenPt.y), false)
            lastScreenPt = cur
        }
    }

    func handleDirectUp(cancelled: Bool) {
        lastDirectTouchTime = CACurrentMediaTime()
        if cancelled {
            moved = false
            return
        }
        if moved {
            onDragDelta?(.zero, true)
        } else {
            onTap?()
        }
        moved = false
    }

    override func mouseDown(with event: NSEvent) {
        if (CACurrentMediaTime() - lastDirectTouchTime) < 0.12 { return }
        mouseIsDown = true
        downScreenPt = NSEvent.mouseLocation
        lastScreenPt = downScreenPt
        moved = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard mouseIsDown else { return }
        let cur = NSEvent.mouseLocation
        if hypot(cur.x - downScreenPt.x, cur.y - downScreenPt.y) > 7 {
            moved = true
        }
        if moved {
            onDragDelta?(NSPoint(x: cur.x - lastScreenPt.x, y: cur.y - lastScreenPt.y), false)
            lastScreenPt = cur
        }
    }

    /// Of the mouse events a finger leads to, the press comes at once and is left out above, but the lift only at the end of a long press.
    override func mouseUp(with event: NSEvent) {
        guard mouseIsDown else { return }
        mouseIsDown = false
        if moved {
            onDragDelta?(.zero, true)
        } else {
            onTap?()
        }
    }
}

// -----------------------------------------------------------------------------
// Main Virtual Keyboard Controller
// -----------------------------------------------------------------------------
@available(macOS 26.0, *)
@MainActor
final class OPDKeyboardController: OPDKeyboardViewDelegate, OPDTopBarDelegate, OPDCandidateBarDelegate {
    private static let prefKeyTheme       = "KbdThemeMode"
    private static let prefKeyFloat       = "KbdFloatingMode"
    private static let prefKeyCapsule     = "KbdShowEdgeCapsule"

    private(set) var isVisible: Bool = false
    var presentationMode: OPDKeyboardPresentationMode = .docked {
        didSet {
            releaseKeys()
            dismissPopover()
            UserDefaults.standard.set(presentationMode.rawValue, forKey: Self.prefKeyFloat)
            applyMode()
            if isVisible {
                relayoutPanel()
            }
        }
    }
    /// The nine keys float in landscape and are docked in portrait, whatever was chosen for the 26.
    private var shownMode: OPDKeyboardPresentationMode { keyView.isNine ? (keyView.isPortrait ? .docked : .floating) : presentationMode }
    private func applyMode() {
        let floating = shownMode == .floating
        keyView.isCompactFloating = floating
        keyView.isSplitLayout = shownMode == .split
        topBarView.isFloating = floating
        candidateBar.isFloating = floating
        updateBackdrop()
    }
    var themeMode: OPDKeyboardThemeMode = .system {
        didSet {
            if placeOnLockScreen == nil { UserDefaults.standard.set(themeMode.rawValue, forKey: Self.prefKeyTheme) }
            applyEffectiveAppearance()
        }
    }
    var showEdgeCapsule: Bool = true {
        didSet {
            UserDefaults.standard.set(showEdgeCapsule, forKey: Self.prefKeyCapsule)
            updateEdgeCapsuleVisibility()
        }
    }
    let inputSources = OPDInputSourceManager()
    private let bridge: OPDTouchBridge
    var onVisibilityChanged: ((Bool) -> Void)?
    /// At every call of show and hide, also when nothing changes by it.
    var onAsked: ((Bool) -> Void)?
    /// FN has gone down, or a finger is on anything else of the keyboard. The touch counts no more if this hides the keyboard.
    var onTouched: ((_ fn: Bool) -> Void)?
    /// What has the focus. Nobody to ask, or no permission to: switching the input source goes by the program in front alone. Asked in vain: it does not switch.
    var askFocus: ((@escaping OPDSwitchSystem.FocusAnswer) -> Void)?
    /// The keyboard is up for a password field.
    var isForPassword: Bool {
        get { inputSources.isForPassword }
        set {
            if placeOnLockScreen == nil { nine.password(newValue) }
        }
    }
    /// Set for the lock screen's own keyboard: docked only, English only, no menus, no edge button, saves no settings.
    private let placeOnLockScreen: (@MainActor (NSWindow) -> Void)?
    var onLockScreenDismiss: (() -> Void)?

    private let panel: OPDNonActivatingPanel
    private let containerView: NSView
    private let backdropHost: NSHostingView<OPDKeyboardGlassBackdrop>
    private let topBarView: OPDTopBarView
    let keyView: OPDMultiTouchKeyView
    let nine: WujiNine
    let candidateBar = OPDCandidateBarView(frame: .zero)           // over the top bar while pinyin is being typed
    let column = WujiNineColumn(frame: .zero)
    private let calloutPanel: OPDNonActivatingPanel
    private let calloutView: OPDKeyCalloutView
    private var undoHighlightWork: DispatchWorkItem?
    private var popoverPanel: OPDNonActivatingPanel?
    private var popoverGlobalMonitor: Any?
    private var variantsPanel: OPDNonActivatingPanel?
    private var edgeCapsulePanel: OPDNonActivatingPanel?
    private var edgeCapsuleHost: NSHostingView<OPDEdgeCapsuleView>?

    private var origins: [Bool: NSPoint] = [:]   // of the floating keyboard with nine keys, and with 26
    private var floatingOrigin: NSPoint? {
        get { origins[keyView.isNine] }
        set { origins[keyView.isNine] = newValue }
    }
    private var capsuleOnLeft = false
    private var capsuleHeight: CGFloat = 96
    private var effectiveDark: Bool = true
    private var lastAppliedDark: Bool?
    private var lastBackdropDark: Bool?
    private var lastBackdropFloating: Bool?
    private var lastBackdropRadius: CGFloat = -1
    private var lastBackdropSplit: Bool?
    private var didWarmUp: Bool = false
    private var visibilityGeneration: UInt64 = 0
    private(set) var waitsForScreen: Bool = false   // asked to show while the tablet's screen was not there
    private var observers: [NSObjectProtocol] = []
    private var dncObservers: [NSObjectProtocol] = []

    static func shownDisplay(_ inner: CGDirectDisplayID) -> CGDirectDisplayID {
        let source = CGDisplayMirrorsDisplay(inner)
        return source == kCGNullDirectDisplay ? inner : source
    }

    /// The tablet's own screen; while it mirrors another display, that one, as only that is in the list. Nil when it is not there (yet):
    /// nothing may go to another display then.
    private static var screen: NSScreen? {
        guard let inner = WujiRotation.innerDisplay() else { return nil }
        let shown = shownDisplay(inner)
        return NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == shown }
    }

    private static var keyboardBaseLevel: NSWindow.Level {
        // Match macOS Accessibility Keyboard level (1500) so the keyboard & fallback edge
        // capsule ALWAYS float cleanly above SecurityAgent password sheets and Spotlight.
        NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.assistiveTechHighWindow)))
    }

    init(bridge: OPDTouchBridge, placeOnLockScreen: (@MainActor (NSWindow) -> Void)? = nil, makeEngine: (() -> WujiNineEngine)? = nil, crashGuard: String? = nil) {
        self.bridge = bridge
        self.placeOnLockScreen = placeOnLockScreen
        self.nine = WujiNine(sources: inputSources, makeEngine: placeOnLockScreen == nil ? makeEngine : nil, crashGuard: placeOnLockScreen == nil ? crashGuard : nil)

        let baseLevel = Self.keyboardBaseLevel
        let initRect = NSRect(x: 0, y: 0, width: 656, height: 300)
        panel = OPDNonActivatingPanel(
            contentRect: initRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.canBecomeVisibleWithoutLogin = true
        panel.level = baseLevel
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        backdropHost = NSHostingView(rootView: OPDKeyboardGlassBackdrop(isDark: true, isFloating: false, cornerRadius: 20, isSplit: false))
        backdropHost.sizingOptions = []
        backdropHost.wantsLayer = true
        backdropHost.layer?.backgroundColor = NSColor.clear.cgColor

        topBarView = OPDTopBarView(frame: .zero)
        keyView = OPDMultiTouchKeyView(frame: initRect)

        let container = NSView(frame: initRect)
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor
        containerView = container
        backdropHost.frame = container.bounds
        backdropHost.autoresizingMask = [.width, .height]
        container.addSubview(backdropHost)
        container.addSubview(topBarView)
        container.addSubview(keyView)
        for view in [candidateBar, column] as [NSView] {
            view.isHidden = true
            container.addSubview(view)
        }
        panel.contentView = container

        // Pre-warmed single reused Key Callout panel (ignoresMouseEvents, zero SwiftUI overhead)
        let calloutRect = NSRect(x: 0, y: 0, width: 62, height: 64)
        calloutPanel = OPDNonActivatingPanel(
            contentRect: calloutRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        calloutPanel.isOpaque = false
        calloutPanel.backgroundColor = .clear
        calloutPanel.hasShadow = false
        calloutPanel.ignoresMouseEvents = true
        calloutPanel.canBecomeVisibleWithoutLogin = true
        calloutPanel.level = NSWindow.Level(rawValue: baseLevel.rawValue + 2)
        calloutPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        calloutView = OPDKeyCalloutView(frame: calloutRect)
        calloutView.autoresizingMask = [.width, .height]
        calloutPanel.contentView = calloutView

        panel.placeOnLockScreen = placeOnLockScreen
        calloutPanel.placeOnLockScreen = placeOnLockScreen
        if placeOnLockScreen == nil { loadPreferences() }
        keyView.nine = nine; column.nine = nine; topBarView.nine = nine; candidateBar.nine = nine
        keyView.bridge = bridge
        keyView.delegate = self
        topBarView.delegate = self
        candidateBar.delegate = self
        column.onPick = { [weak self] in self?.columnPicked($0) }
        applyMode()
        keyView.typesOnly = placeOnLockScreen != nil
        topBarView.typesOnly = placeOnLockScreen != nil
        layoutContainerSubviews(in: container.bounds.size)
        applyEffectiveAppearance(force: true)

        inputSources.sendSwitchKey = { [weak self] key in
            guard let self, !self.keyView.isNine else { return }
            if key == WujiSwitchByGlobe { self.bridge.sendConsumerTap(0x029D) }   // AC Next Keyboard Layout
            else { self.keyView.sendComboTap(mods: key == WujiSwitchToNext ? OPDHidMod.ctrl | OPDHidMod.opt : OPDHidMod.ctrl, usage: OPDHidKey.space) }
        }
        inputSources.keysAreFree = { [weak self] in self?.keyView.isFree ?? false }
        inputSources.system.focus = { [weak self] answered in
            if let ask = self?.askFocus { ask(answered) } else { answered(nil, true) }
        }
    }

    private func topBarHeight(floating: Bool) -> CGFloat {
        floating ? 38.0 : 44.0
    }

    private func layoutContainerSubviews(in size: NSSize) {
        let inset: CGFloat = 4.0
        let innerW = max(20, size.width - inset * 2)
        let innerH = max(40, size.height - inset * 2)
        let floating = (shownMode == .floating)
        let tbH = topBarHeight(floating: floating)
        let kvH = max(20, innerH - tbH)
        // AppKit container is non-flipped (y=0 at bottom): topBar sits at the TOP!
        backdropHost.frame = NSRect(origin: .zero, size: size)
        topBarView.frame = NSRect(x: inset, y: inset + kvH, width: innerW, height: tbH)
        candidateBar.frame = topBarView.frame
        keyView.frame = NSRect(x: inset, y: inset, width: innerW, height: kvH)
        keyboardViewChanged()
    }

    func start() {
        if placeOnLockScreen == nil { startInputSources() }

        // Screen rotation / HiDPI scale change listener
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.screenParametersChanged()
            }
        })
        // The lift of a finger may never be told then, and Backspace would go on.
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.releaseKeys() }
        })

        // System Light / Dark appearance change listener
        let dnc = DistributedNotificationCenter.default()
        dncObservers.append(dnc.addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.applyEffectiveAppearance()
            }
        })

        guard placeOnLockScreen == nil else { return }
        updateEdgeCapsuleVisibility()
        warmUpPanelIfNeeded()
    }

    private func startInputSources() {
        nine.onChange = { [weak self] in self?.syncNine() }
        inputSources.onChange = { [weak self] in self?.syncInputSource() }
        inputSources.start()
        syncInputSource()
    }

    private func syncInputSource() {
        keyView.currentSourceName = inputSources.currentSourceName
        keyView.isChineseActive = inputSources.isChineseActive
        keyView.isCapsLockOn = inputSources.isCapsLockOn
        topBarView.hasNine = nine.isAvailable
        checkSecret()
        nine.sourceChanged()
    }

    // MARK: - The nine keys

    /// The system does not tell when a password is asked for, so this is called wherever it may have begun.
    private func checkSecret() { if placeOnLockScreen == nil { nine.isSecret = inputSources.asksForPassword } }

    private func enterNine() { keyView.whenIdle { [weak self] in if let self, self.isVisible, !self.inputSources.asksForPassword { self.nine.enter() } } }

    private func syncNine() {
        if !keyView.isNine && nine.isOn && !keyView.canChangeFace { return keyView.whenIdle { [weak self] in self?.syncNine() } }
        if keyView.isNine != nine.isOn {
            releaseKeys()
            dismissPopover()
            keyView.isNine = nine.isOn
            topBarView.isNine = nine.isOn
            applyMode()
            if isVisible { relayoutPanel() }
        }
        let typed = nine.isOn ? nine.snapshot : .empty
        // Name the borderless desktop panel without exposing preedit, candidates or the kind of field.
        if placeOnLockScreen == nil {
            let title = typed.isComposing ? "九宫格选字" : keyView.isNine ? "九宫格" : "26 键"
            if panel.title != title { panel.title = title }
        }
        if candidateBar.isHidden == typed.isComposing {
            topBarView.letGo()
            topBarView.isHidden = typed.isComposing
            candidateBar.isHidden = !typed.isComposing
        }
        candidateBar.candidateState = typed
        keyView.isComposing = typed.isComposing
        if typed.isComposing { keyView.showsMarks = false }
        keyboardViewChanged()
    }

    /// The nine keys' syllables, if there are any to choose from.
    private var syllables: [String]? { nine.isOn && keyView.currentLayer == .letters ? nine.snapshot.syllables.flatMap { $0.isEmpty ? nil : $0 } : nil }

    func keyboardViewChanged() {
        topBarView.showsMarks = keyView.showsMarks
        switch keyView.currentLayer {
        case .letters: column.items = syllables ?? WujiMarks.text
        case .numbers: column.items = WujiMarks.math
        case .symbols: column.items = WujiMarks.sets.map(\.name)
        }
        column.chosen = keyView.currentLayer == .symbols ? keyView.markSet : nil
        column.frame = containerView.convert(keyView.columnRect, from: keyView)
        column.isHidden = keyView.columnRect.isEmpty || keyView.cursorTrackpadActive
        if column.isHidden { column.letGo() }
    }

    func keyboardViewNineKey(mods: UInt8, usage: UInt8) -> Bool {
        let isHandled = (0x59...0x61).contains(usage) || (0x1E...0x27).contains(usage) || (0x4F...0x52).contains(usage)
            || [OPDHidKey.backspace, OPDHidKey.space, OPDHidKey.enter, OPDHidKey.escape].contains(usage)
            || (mods == OPDHidMod.cmd && (usage == OPDHidKey.z || usage == OPDHidKey.v))
        guard isHandled else { return false }
        nine.perform(.key(mods, usage), keyView.press ?? topBarView.press); return true
    }

    func keyboardViewTypes(_ mark: String) { nine.perform(.mark(mark), keyView.press ?? topBarView.press) }
    func keyboardViewEndsWord() { nine.page(keyView.press) }
    func keyboardViewFnWentUp() { topBarView.letGo() }
    func focusMoved() {
        nine.focusMoved()
        if keyView.isNine { releaseKeys(); dismissPopover() }
        keyView.showsMarks = false
    }

    private func picked(_ act: () -> Void) { guard keyView.touchedOther() else { return }; keyView.commitEarlierKeys(); keyView.showsMarks = false; act() }
    private func columnPicked(_ n: Int) {
        let choice = syllables == nil ? nil : (n, nine.snapshot.generation), item = column.items[n], isKind = keyView.currentLayer == .symbols
        picked { if isKind { keyView.markSet = n } else if let (i, g) = choice { nine.perform(.syllable(i, g), column.press) } else { nine.perform(.mark(item), column.press) } }
    }
    func candidateBarDidSelect(index: Int, generation: UInt64) { picked { nine.perform(.pick(index, generation), candidateBar.press) } }
    func candidateBarDidTapPreeditRaw() { picked { nine.perform(.raw, candidateBar.press) } }

    /// Everything that was begun ends here: fingers, keys that wait, a button, and the switching of the input source with its further tries.
    func releaseKeys() {
        inputSources.cancelSwitch()
        letGo()
    }

    private func letGo() {
        keyView.resetAllInputState()
        letGoOfBars()
    }

    private func letGoOfBars() {
        topBarView.letGo()
        candidateBar.letGo()
        column.letGo()
    }

    /// While the panel goes away it can still be touched, but the keys would go to whatever is in front by then.
    private func takeTouches(_ on: Bool) {
        keyView.takesTouches = on
        topBarView.takesTouches = on
        candidateBar.takesTouches = on
        column.takesTouches = on
    }

    /// Rotation or a new resolution: release everything first, then lay out again.
    func screenParametersChanged() {
        releaseKeys()
        dismissPopover()
        origins = [:]
        nine.isShown = isVisible && Self.screen != nil
        guard Self.screen != nil else {
            for p in [panel, calloutPanel, variantsPanel, edgeCapsulePanel] { p?.orderOut(nil) }
            return
        }
        if isVisible {
            relayoutPanel()
            if placeOnLockScreen != nil || !panel.isVisible { panel.orderFrontRegardless() }
        } else if waitsForScreen {
            show(animated: false)
        }
        repositionEdgeCapsule()
        if showEdgeCapsule, capsuleWaitsForScreen || edgeCapsulePanel.map({ !$0.isVisible }) == true { updateEdgeCapsuleVisibility() }
    }

    /// Pre-sizes the panel, warms CoreGraphics SF Symbol cache, and runs a single
    /// invisible off-screen backing-store / Liquid Glass shader commit at startup
    /// so the very first real focus popup pays zero cold-start penalty.
    private func warmUpPanelIfNeeded() {
        guard !didWarmUp else { return }
        guard let target = prepareLayout() else { return }
        if panel.frame != target {
            panel.setFrame(target, display: false)
        }
        layoutContainerSubviews(in: target.size)
        keyView.warmUpSymbols()
        didWarmUp = true
        guard !isVisible else { return }
        panel.ignoresMouseEvents = true
        panel.alphaValue = 0.0
        panel.orderFrontRegardless()
        panel.displayIfNeeded()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self, !self.isVisible else { return }
            self.panel.orderOut(nil)
            self.panel.ignoresMouseEvents = false
        }
    }

    private func loadPreferences() {
        let ud = UserDefaults.standard
        if ud.object(forKey: Self.prefKeyTheme) != nil {
            themeMode = OPDKeyboardThemeMode(rawValue: ud.integer(forKey: Self.prefKeyTheme)) ?? .system
        }
        if ud.object(forKey: Self.prefKeyFloat) != nil {
            presentationMode = OPDKeyboardPresentationMode(rawValue: ud.integer(forKey: Self.prefKeyFloat)) ?? .docked
        }
        if ud.object(forKey: Self.prefKeyCapsule) != nil {
            showEdgeCapsule = ud.bool(forKey: Self.prefKeyCapsule)
        }
    }

    func toggle() {
        if isVisible { hide() } else { show() }
    }

    func show(animated: Bool = true) {
        onAsked?(true)
        visibilityGeneration &+= 1
        dismissPopover()
        bridge.connect()   // tries again if the system refused the device earlier
        applyEffectiveAppearance()
        keyView.isCapsLockOn = NSEvent.modifierFlags.contains(.capsLock)
        if placeOnLockScreen == nil { topBarView.hasNine = nine.isAvailable }
        checkSecret()

        guard let target = prepareLayout() else {
            waitsForScreen = true
            return
        }
        waitsForScreen = false
        if panel.frame != target {
            panel.setFrame(target, display: false)
        }
        layoutContainerSubviews(in: target.size)
        panel.ignoresMouseEvents = false
        takeTouches(true)
        nine.isShown = true

        if !isVisible {
            isVisible = true
            updateEdgeCapsuleAppearance()
            repositionEdgeCapsule()
            onVisibilityChanged?(true)

            if animated {
                containerView.layer?.removeAllAnimations()
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                containerView.layer?.transform = CATransform3DMakeTranslation(0, -26, 0)
                CATransaction.commit()

                panel.alphaValue = 0.02
                panel.orderFrontRegardless()

                // Pure GPU-composited iPadOS 27.0 critically-damped spring slide-up + fade (curve 7 feel)
                let slide = CASpringAnimation(keyPath: "transform")
                slide.mass = 1.0
                slide.stiffness = 380.0
                slide.damping = 36.0
                slide.initialVelocity = 2.0
                slide.fromValue = NSValue(caTransform3D: CATransform3DMakeTranslation(0, -28, 0))
                slide.toValue = NSValue(caTransform3D: CATransform3DIdentity)
                slide.duration = min(0.3833, slide.settlingDuration)
                containerView.layer?.transform = CATransform3DIdentity
                containerView.layer?.add(slide, forKey: "opdShowSlide")

                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.12
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().alphaValue = 1.0
                }
            } else {
                containerView.layer?.removeAllAnimations()
                containerView.layer?.transform = CATransform3DIdentity
                panel.alphaValue = 1.0
                panel.orderFrontRegardless()
            }
        } else {
            panel.orderFrontRegardless()
        }
    }

    func hide(animated: Bool = true) {
        nine.isShown = false
        onAsked?(false)
        visibilityGeneration &+= 1
        let gen = visibilityGeneration
        dismissPopover()
        keyboardViewDidHideCallout()
        calloutPanel.orderOut(nil)
        keyboardViewDidHideVariants()
        releaseKeys()
        waitsForScreen = false

        guard isVisible else { return }
        isVisible = false
        takeTouches(false)
        updateEdgeCapsuleAppearance()
        repositionEdgeCapsule()
        onVisibilityChanged?(false)

        if animated {
            let slide = CABasicAnimation(keyPath: "transform")
            slide.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
            slide.toValue = NSValue(caTransform3D: CATransform3DMakeTranslation(0, -22, 0))
            slide.duration = 0.13
            slide.timingFunction = CAMediaTimingFunction(name: .easeIn)
            containerView.layer?.transform = CATransform3DMakeTranslation(0, -22, 0)
            containerView.layer?.add(slide, forKey: "opdHideSlide")

            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.13
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                panel.animator().alphaValue = 0.0
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.visibilityGeneration == gen, !self.isVisible else { return }
                    self.panel.orderOut(nil)
                    self.containerView.layer?.removeAllAnimations()
                    self.containerView.layer?.transform = CATransform3DIdentity
                }
            })
        } else {
            containerView.layer?.removeAllAnimations()
            containerView.layer?.transform = CATransform3DIdentity
            panel.orderOut(nil)
        }
    }

    /// Reads the screen as it is now, tells the key view its orientation and returns the panel's frame.
    private func prepareLayout() -> NSRect? {
        guard let scr = Self.screen else { return nil }
        keyView.isPortrait = (scr.frame.height >= scr.frame.width)
        applyMode()
        let target = Self.panelFrame(mode: shownMode, screen: scr.frame, visible: scr.visibleFrame, floatingOrigin: floatingOrigin, isNine: keyView.isNine)
        if placeOnLockScreen != nil { return OPDLockScreen.keyboardFrame(docked: target, visible: scr.visibleFrame) }
        if shownMode == .floating { floatingOrigin = target.origin }
        return target
    }

    static func panelFrame(mode: OPDKeyboardPresentationMode, screen sf: NSRect, visible vf: NSRect, floatingOrigin: NSPoint? = nil, isNine: Bool = false) -> NSRect {
        if mode == .floating {
            let w: CGFloat = isNine ? sf.width * 0.35 : min(352, vf.width - 16)
            let h: CGFloat = isNine ? w / 1.27 : 258 // includes 38 pt top bar + 22 pt grabber capsule
            var origin = floatingOrigin ?? NSPoint(
                x: vf.maxX - w - 16,
                y: vf.minY + 18
            )
            origin.x = min(max(origin.x, sf.minX + 6), sf.maxX - w - 6)
            origin.y = min(max(origin.y, sf.minY + 6), vf.maxY - h - 6)
            return NSRect(origin: NSPoint(x: round(origin.x), y: round(origin.y)), size: NSSize(width: round(w), height: round(h)))
        } else if mode == .split {
            // Split Thumb Keyboard (iPadOS style): full-width frame with 22% transparent trackpad center gap
            let marginX: CGFloat = 6
            let marginBottom: CGFloat = 6
            let w = min(vf.width - marginX * 2, 1180)
            let rawH = sf.height * 0.34
            let h = min(max(rawH, 240), min(336, sf.height * 0.37))
            let x = sf.midX - w * 0.5
            let y = sf.minY + marginBottom
            return NSRect(x: round(x), y: round(y), width: round(w), height: round(h))
        } else {
            // Docked full-width iPadOS keyboard: 30%..35% screen height across 2.0x / 2.5x / 2.625x & portrait/landscape
            let marginX: CGFloat = 6
            let marginBottom: CGFloat = 6
            let w = min(vf.width - marginX * 2, 980)
            let rawH = sf.height * 0.335
            let h = min(max(rawH, 236), min(336, sf.height * 0.36))
            let x = sf.midX - w * 0.5
            let y = sf.minY + marginBottom
            return NSRect(x: round(x), y: round(y), width: round(w), height: round(h))
        }
    }

    private func relayoutPanel() {
        guard let target = prepareLayout() else { return }
        panel.setFrame(target, display: true)
        layoutContainerSubviews(in: target.size)
        repositionEdgeCapsule()
    }

    private func applyEffectiveAppearance(force: Bool = false) {
        let nextDark: Bool
        switch themeMode {
        case .light:
            nextDark = false
        case .dark:
            nextDark = true
        case .system:
            let style = UserDefaults.standard.string(forKey: "AppleInterfaceStyle")
            nextDark = (style?.lowercased() == "dark")
        }
        guard force || lastAppliedDark != nextDark else { return }
        effectiveDark = nextDark
        lastAppliedDark = nextDark
        let appAppearance = NSAppearance(named: effectiveDark ? .darkAqua : .aqua)
        panel.appearance = appAppearance
        calloutPanel.appearance = appAppearance
        calloutView.isDark = effectiveDark
        keyView.isDarkAppearance = effectiveDark
        topBarView.isDarkAppearance = effectiveDark
        candidateBar.isDarkAppearance = effectiveDark
        column.isDark = effectiveDark
        updateBackdrop()
        updateEdgeCapsuleAppearance()
    }

    private func updateBackdrop() {
        let radius: CGFloat = (shownMode == .floating) ? 22 : 20
        let split = (shownMode == .split)
        let floating = (shownMode == .floating)
        guard lastBackdropDark != effectiveDark || lastBackdropFloating != floating || lastBackdropRadius != radius || lastBackdropSplit != split else { return }
        lastBackdropDark = effectiveDark
        lastBackdropFloating = floating
        lastBackdropRadius = radius
        lastBackdropSplit = split
        backdropHost.rootView = OPDKeyboardGlassBackdrop(isDark: effectiveDark, isFloating: floating, cornerRadius: radius, isSplit: split)
    }

    // -------------------------------------------------------------------------
    // OPDKeyboardViewDelegate
    // -------------------------------------------------------------------------
    func keyboardViewDidRequestDismiss() {
        if placeOnLockScreen != nil {   // nothing on the lock screen could bring it back
            onLockScreenDismiss?()
            return
        }
        hide()
    }

    func keyboardViewTouched(fn: Bool) {
        keyView.isForPassword = inputSources.asksForPassword
        if fn {
            inputSources.cancelSwitch()   // its next key would lift FN
            letGoOfBars()                 // and a button that is still down would send its keys to whatever window FN brings up
        } else {
            checkSecret()
        }
        onTouched?(fn)
    }

    func keyboardViewDidRequestGlobeTap() {
        guard placeOnLockScreen == nil else { return }
        dismissPopover()
        if !nine.languageKey(keyView.press, beforeEnter: { [weak self] go in self?.keyView.whenIdle(go) }) { nextSource() }
    }

    private func nextSource(for request: OPDInputSourceManager.Request? = nil) {
        nine.chose("") { [weak self] in self?.inputSources.cycleNextInputSource(for: request) }
    }

    func keyboardViewDidRequestGlobePicker(anchorRectInScreen: NSRect) {
        inputSources.refresh()
        var items = inputSources.sources.map { nine.isOn ? OPDInputSourceItem(id: $0.id, localizedName: $0.localizedName, shortName: $0.shortName, isChinese: $0.isChinese, isSelected: false) : $0 }
        if nine.isAvailable { items.append(OPDInputSourceItem(id: WujiNine.panelID, localizedName: "九宫格", shortName: "九宫格", isChinese: true, isSelected: nine.isOn)) }
        guard !items.isEmpty else {
            keyboardViewDidRequestGlobeTap()
            return
        }
        let request = inputSources.beginSwitch()   // a menu that is still there later means the field it was opened for
        let view = OPDGlobePickerView(sources: items, isDark: effectiveDark) { [weak self] item in
            guard let self else { return }
            self.dismissPopover()
            self.choose(item, for: request)
        }
        let h = CGFloat(items.count) * 30 + 26
        showNonActivatingPopover(rootView: view, size: NSSize(width: 196, height: h), anchorRectInScreen: anchorRectInScreen)
    }

    func keyboardViewDidRequestModeMenu(anchorRectInScreen: NSRect) {
        let view = OPDDockFloatMenuView(
            currentMode: presentationMode,
            isDark: effectiveDark,
            onChoose: { [weak self] mode in
                self?.dismissPopover()
                self?.presentationMode = mode
            },
            onDismiss: { [weak self] in
                self?.dismissPopover()
                self?.hide()
            }
        )
        showNonActivatingPopover(rootView: view, size: NSSize(width: 178, height: 146), anchorRectInScreen: anchorRectInScreen)
    }

    func keyboardViewDidRequestComboDeck(anchorRectInScreen: NSRect) {
        if popoverPanel != nil {
            dismissPopover()
            return
        }
        let request = inputSources.beginSwitch()
        let view = OPDComboDeckPopoverView(
            isDark: effectiveDark,
            onFire: { [weak self] mods, usage in
                guard let self else { return }
                self.dismissPopover()
                self.sendFromDeck(mods: mods, usage: usage, for: request)
            },
            onClose: { [weak self] in
                self?.dismissPopover()
            }
        )
        showNonActivatingPopover(rootView: view, size: NSSize(width: 436, height: 472), anchorRectInScreen: anchorRectInScreen)
    }

    /// From the Globe key's menu.
    func choose(_ item: OPDInputSourceItem, for request: OPDInputSourceManager.Request) {
        guard keyView.touchedOther() else { return }
        if item.id == WujiNine.panelID { return enterNine() }
        let leavingNine = nine.isOn
        nine.chose(item.id) { [weak self] in
            guard let self else { return }
            self.inputSources.switchTo(item, for: leavingNine ? self.inputSources.beginSwitch() : request)
        }
    }

    /// Control+Space, 「切输入法」, is a wish and not a key: with that shortcut off in the system it would be typed.
    func sendFromDeck(mods: UInt8, usage: UInt8, for request: OPDInputSourceManager.Request) {
        guard keyView.touchedOther() else { return }
        keyView.showsMarks = false
        if mods == OPDHidMod.ctrl && usage == OPDHidKey.space {
            nextSource(for: request)
        } else {
            keyView.sendComboTap(mods: mods, usage: usage)
        }
    }

    func keyboardViewDidRequestPinchMorph(shrink: Bool) {
        guard placeOnLockScreen == nil else { return }
        if shrink && presentationMode != .floating {
            presentationMode = .floating
        } else if !shrink && presentationMode != .docked {
            presentationMode = .docked
        }
    }

    func keyboardViewDidBulkDelete() {
        topBarView.highlightUndo = true
        undoHighlightWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.topBarView.highlightUndo = false
        }
        undoHighlightWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: work)
    }

    // MARK: - OPDTopBarDelegate

    func topBarFn(down: Bool) -> Bool { keyView.barFn(down: down) }

    func topBarDidTriggerAction(_ action: OPDTopBarAction, anchorRectInScreen: NSRect) {
        guard keyView.touchedOther() else { return }
        if action != .nineKeys(true) { keyView.commitEarlierKeys() }
        keyView.showsMarks = false
        switch action {
        case .combo(let mods, let usage):
            keyView.sendComboTap(mods: mods, usage: usage)
            if mods == OPDHidMod.cmd && usage == OPDHidKey.z {
                topBarView.highlightUndo = false
            }
        case .openMoreMenu:
            keyboardViewDidRequestComboDeck(anchorRectInScreen: anchorRectInScreen)
        case .nineKeys(let on):
            if on { enterNine() } else { nine.leave(topBarView.press) }
        case .putAway:
            hide()
        case .mark(let mark):
            keyView.sendMark(mark)
        case .spacer, .fn, .closeMarks:
            break
        }
    }

    func keyboardViewDidShowVariants(_ variants: [OPDKeyVariant], selectedIndex: Int, anchorRectInScreen: NSRect) {
        let w = CGFloat(variants.count) * 38 + 20
        let h: CGFloat = 56
        if variantsPanel == nil {
            let p = OPDNonActivatingPanel(
                contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.ignoresMouseEvents = true
            p.canBecomeVisibleWithoutLogin = true
            p.level = NSWindow.Level(rawValue: Self.keyboardBaseLevel.rawValue + 2)
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            p.placeOnLockScreen = placeOnLockScreen
            p.contentView = OPDVariantsBarView(frame: NSRect(x: 0, y: 0, width: w, height: h))
            variantsPanel = p
        }
        guard let vp = variantsPanel, let bar = vp.contentView as? OPDVariantsBarView else { return }
        bar.isDark = effectiveDark
        bar.variants = variants
        bar.selectedIndex = selectedIndex
        guard let sf = Self.screen?.frame else { return }
        let x = min(max(anchorRectInScreen.midX - w * 0.5, sf.minX + 6), sf.maxX - w - 6)
        let y = anchorRectInScreen.maxY + 4
        let targetFrame = NSRect(x: round(x), y: round(y), width: w, height: h)
        if vp.frame != targetFrame {
            vp.setFrame(targetFrame, display: false)
        }
        if !vp.isVisible {
            vp.orderFrontRegardless()
        }
    }

    func keyboardViewDidHideVariants() {
        variantsPanel?.orderOut(nil)
    }

    func keyboardViewDidShowCallout(text: String, isFlick: Bool, anchorRectInScreen: NSRect) {
        guard isVisible, !text.isEmpty else {
            calloutPanel.alphaValue = 0.0
            return
        }
        let w = round(max(anchorRectInScreen.width + 16, 56))
        let h: CGFloat = 62
        guard let sf = Self.screen?.frame else { return }
        let x = round(min(max(anchorRectInScreen.midX - w * 0.5, sf.minX + 2), sf.maxX - w - 2))
        // Sit right above the pressed keycap so the enlarged glyph is clearly visible above the fingertip
        let y = round(min(anchorRectInScreen.maxY - 4, sf.maxY - h - 4))
        calloutView.isDark = effectiveDark
        calloutView.isFlick = isFlick
        calloutView.text = text

        let targetFrame = NSRect(x: x, y: y, width: w, height: h)
        if calloutPanel.frame.size != targetFrame.size {
            calloutPanel.setFrame(targetFrame, display: false)
        } else if calloutPanel.frame.origin != targetFrame.origin {
            calloutPanel.setFrameOrigin(targetFrame.origin)
        }
        if !calloutPanel.isVisible {
            calloutPanel.alphaValue = 1.0
            calloutPanel.orderFrontRegardless()
        } else if calloutPanel.alphaValue < 0.99 {
            calloutPanel.alphaValue = 1.0
        }
    }

    func keyboardViewDidHideCallout() {
        // Pure GPU alpha fade-out (avoids WindowServer window-tree orderOut/orderFront churn on rapid taps)
        if calloutPanel.isVisible {
            calloutPanel.alphaValue = 0.0
        }
    }

    func keyboardViewDidDragFloating(deltaScreen: NSPoint, ended: Bool) {
        guard shownMode == .floating, let sf = Self.screen?.frame, let vf = Self.screen?.visibleFrame else { return }
        var f = panel.frame
        f.origin.x = min(max(f.origin.x + deltaScreen.x, sf.minX + 4), sf.maxX - f.width - 4)
        f.origin.y = min(max(f.origin.y + deltaScreen.y, sf.minY + 4), vf.maxY - f.height - 4)
        floatingOrigin = f.origin
        panel.setFrameOrigin(NSPoint(x: round(f.origin.x), y: round(f.origin.y)))
        if ended { repositionEdgeCapsule() }
    }

    private func showNonActivatingPopover<V: View>(rootView: V, size: NSSize, anchorRectInScreen: NSRect) {
        dismissPopover()
        guard placeOnLockScreen == nil, let sf = Self.screen?.frame else { return }
        let p = OPDNonActivatingPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.appearance = NSAppearance(named: effectiveDark ? .darkAqua : .aqua)
        p.canBecomeVisibleWithoutLogin = true
        p.level = NSWindow.Level(rawValue: Self.keyboardBaseLevel.rawValue + 1)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let host = NSHostingView(rootView: rootView)
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        p.contentView = host

        let x = min(max(anchorRectInScreen.midX - size.width * 0.5, sf.minX + 6), sf.maxX - size.width - 6)
        let y = min(anchorRectInScreen.maxY + 4, sf.maxY - size.height - 28)
        p.setFrame(NSRect(x: round(x), y: round(y), width: size.width, height: size.height), display: true)
        p.orderFrontRegardless()
        popoverPanel = p

        popoverGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let pop = self.popoverPanel else { return }
                if !pop.frame.contains(NSEvent.mouseLocation) {
                    self.dismissPopover()
                }
            }
        }
    }

    func dismissPopover() {
        if let m = popoverGlobalMonitor {
            NSEvent.removeMonitor(m)
            popoverGlobalMonitor = nil
        }
        popoverPanel?.orderOut(nil)
        popoverPanel = nil
    }

    // -------------------------------------------------------------------------
    // Floating Edge Trigger Capsule: stays up with the keyboard, so a second tap closes it.
    // -------------------------------------------------------------------------
    private var capsuleWaitsForScreen = false
    private func updateEdgeCapsuleVisibility() {
        capsuleWaitsForScreen = showEdgeCapsule && Self.screen == nil   // screenParametersChanged comes back here
        guard showEdgeCapsule, !capsuleWaitsForScreen else {
            edgeCapsulePanel?.orderOut(nil)
            return
        }
        if edgeCapsulePanel == nil {
            let rect = NSRect(x: 0, y: 0, width: 48, height: 48)
            let p = OPDNonActivatingPanel(
                contentRect: rect,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.isFloatingPanel = true
            p.hidesOnDeactivate = false
            p.canBecomeVisibleWithoutLogin = true
            p.level = NSWindow.Level(rawValue: Self.keyboardBaseLevel.rawValue + 1)
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

            let host = NSHostingView(rootView: OPDEdgeCapsuleView(isKeyboardVisible: isVisible, isDark: effectiveDark))
            host.sizingOptions = []
            host.frame = rect
            let drag = OPDEdgeCapsuleDragView(frame: rect)
            drag.addSubview(host)
            drag.onTap = { [weak self] in
                self?.toggle()
            }
            drag.onDragDelta = { [weak self] delta, ended in
                guard let self, let cp = self.edgeCapsulePanel, let sf = Self.screen?.visibleFrame else { return }
                var o = cp.frame.origin
                o.x = min(max(o.x + delta.x, sf.minX + 4), sf.maxX - cp.frame.width - 4)
                o.y = min(max(o.y + delta.y, sf.minY + 4), sf.maxY - cp.frame.height - 4)
                cp.setFrameOrigin(NSPoint(x: round(o.x), y: round(o.y)))
                if ended {
                    // Snap to the nearest side; the side and height survive a rotation.
                    self.capsuleOnLeft = o.x + cp.frame.width * 0.5 < sf.midX
                    self.capsuleHeight = o.y - sf.minY
                    self.repositionEdgeCapsule()
                }
            }
            p.contentView = drag
            edgeCapsuleHost = host
            edgeCapsulePanel = p
        }
        repositionEdgeCapsule()
        updateEdgeCapsuleAppearance()
        edgeCapsulePanel?.orderFrontRegardless()
    }

    private func repositionEdgeCapsule() {
        guard let cp = edgeCapsulePanel, let vf = Self.screen?.visibleFrame else { return }
        cp.setFrameOrigin(Self.capsuleOrigin(size: cp.frame.size, onLeft: capsuleOnLeft, height: capsuleHeight,
                                             keyboard: isVisible ? panel.frame : .zero, visible: vf))
    }

    /// At the chosen edge and height, moved off the keyboard if it would cover keys.
    static func capsuleOrigin(size: NSSize, onLeft: Bool, height: CGFloat, keyboard: NSRect, visible vf: NSRect) -> NSPoint {
        let x = onLeft ? vf.minX + 6 : vf.maxX - size.width - 6
        var y = min(max(vf.minY + height, vf.minY + 4), vf.maxY - size.height - 4)
        if NSRect(origin: NSPoint(x: x, y: y), size: size).intersects(keyboard) {
            let above = keyboard.maxY + 6
            y = above + size.height <= vf.maxY ? above : keyboard.minY - size.height - 6
        }
        return NSPoint(x: round(x), y: round(y))
    }

    private func updateEdgeCapsuleAppearance() {
        edgeCapsulePanel?.appearance = NSAppearance(named: effectiveDark ? .darkAqua : .aqua)
        edgeCapsulePanel?.alphaValue = 0.72
        edgeCapsuleHost?.rootView = OPDEdgeCapsuleView(isKeyboardVisible: isVisible, isDark: effectiveDark)
    }
}
