// SPDX-License-Identifier: BSD-2-Clause-Patent
// Apple HI-Aligned 4-Row Virtual Keyboard Layout Builder.
//
// Orientation & Mode Separation:
//   - Portrait docked: Control/Option/Command and the arrow keys in the bottom row.
//   - Landscape docked: also Tab and CapsLock at the side.
//   - Floating Mini: compact 4-row layout with prominent bottom Grabber capsule.
//   - Split Thumb: symmetric 40.5% / 19% / 40.5% dual wings.
//
// Every key is a HID usage of the US layout; nothing here types Unicode directly.
// STRICT VISUAL RULE: ZERO Emoji characters anywhere. Every icon is a native SF Symbol.

import CoreGraphics
import Foundation

enum OPDKeyboardLayer: Int {
    case letters = 0
    case numbers = 1
    case symbols = 2
}

struct OPDKeyVariant: Equatable {
    let display: String
    let usage: UInt8
    let mods: UInt8
}

enum OPDKeyRole: Equatable {
    case character(
        usage: UInt8,
        primaryShift: Bool,
        label: String,
        shiftedLabel: String?,
        flickLabel: String?,
        flickUsage: UInt8?,
        flickShift: Bool,
        variants: [OPDKeyVariant]
    )
    case modifier(bit: UInt8, symbol: String, compactLabel: String)
    case capsLock
    case backspace
    case forwardDelete
    case enter
    case tab
    case space
    case fn
    case globe
    case dismiss
    case layerSwitch(target: OPDKeyboardLayer, label: String)
    case marks   // 「@#」: a row of them in the place of the top bar
    case arrow(usage: UInt8, symbol: String)
    case spacer
}

enum OPDKeyStyle: Equatable {
    case standard
    case function
    case accent
    case spacebar
}

struct OPDKeySpec: Identifiable, Equatable {
    let id: String
    let role: OPDKeyRole
    let style: OPDKeyStyle
    let weight: CGFloat
    let sfSymbol: String?
    let secondaryHint: String?

    init(
        id: String,
        role: OPDKeyRole,
        style: OPDKeyStyle = .standard,
        weight: CGFloat = 1.0,
        sfSymbol: String? = nil,
        secondaryHint: String? = nil
    ) {
        self.id = id
        self.role = role
        self.style = style
        self.weight = weight
        self.sfSymbol = sfSymbol
        self.secondaryHint = secondaryHint
    }
}

// Standard USB HID Usage Page 0x07 modifier bits & key codes
enum OPDHidMod {
    static let ctrl:  UInt8 = 0x01
    static let shift: UInt8 = 0x02
    static let opt:   UInt8 = 0x04
    static let cmd:   UInt8 = 0x08
}

enum OPDHidKey {
    static let a: UInt8 = 0x04
    static let c: UInt8 = 0x06
    static let d: UInt8 = 0x07
    static let e: UInt8 = 0x08
    static let f: UInt8 = 0x09
    static let h: UInt8 = 0x0B
    static let k: UInt8 = 0x0E
    static let l: UInt8 = 0x0F
    static let m: UInt8 = 0x10
    static let n: UInt8 = 0x11
    static let p: UInt8 = 0x13
    static let q: UInt8 = 0x14
    static let r: UInt8 = 0x15
    static let s: UInt8 = 0x16
    static let t: UInt8 = 0x17
    static let v: UInt8 = 0x19
    static let w: UInt8 = 0x1A
    static let x: UInt8 = 0x1B
    static let z: UInt8 = 0x1D

    static let num1: UInt8 = 0x1E
    static let num2: UInt8 = 0x1F
    static let num3: UInt8 = 0x20
    static let num4: UInt8 = 0x21
    static let num5: UInt8 = 0x22
    static let num6: UInt8 = 0x23
    static let num7: UInt8 = 0x24
    static let num8: UInt8 = 0x25
    static let num9: UInt8 = 0x26
    static let num0: UInt8 = 0x27

    static let enter: UInt8 = 0x28
    static let escape: UInt8 = 0x29
    static let backspace: UInt8 = 0x2A
    static let tab: UInt8 = 0x2B
    static let space: UInt8 = 0x2C
    static let minus: UInt8 = 0x2D
    static let equal: UInt8 = 0x2E
    static let lBracket: UInt8 = 0x2F
    static let rBracket: UInt8 = 0x30
    static let backslash: UInt8 = 0x31
    static let semicolon: UInt8 = 0x33
    static let quote: UInt8 = 0x34
    static let grave: UInt8 = 0x35
    static let comma: UInt8 = 0x36
    static let period: UInt8 = 0x37
    static let slash: UInt8 = 0x38
    static let capsLock: UInt8 = 0x39

    static let f1: UInt8 = 0x3A
    static let home: UInt8 = 0x4A
    static let pageUp: UInt8 = 0x4B
    static let forwardDelete: UInt8 = 0x4C
    static let end: UInt8 = 0x4D
    static let pageDown: UInt8 = 0x4E
    static let rightArrow: UInt8 = 0x4F
    static let leftArrow: UInt8 = 0x50
    static let downArrow: UInt8 = 0x51
    static let upArrow: UInt8 = 0x52
}

// MARK: - Top Bar Action Model

enum OPDTopBarAction: Equatable {
    case combo(mods: UInt8, usage: UInt8)
    case openMoreMenu
    case nineKeys(Bool)
    case putAway
    case fn
    case mark(String)
    case closeMarks
    case spacer
}

struct OPDTopBarItem: Identifiable, Equatable {
    let id: String
    let label: String
    let symbol: String?
    let action: OPDTopBarAction
    let isEmphasized: Bool
    let isFlexible: Bool
    let minWidth: CGFloat

    init(
        id: String,
        label: String = "",
        symbol: String? = nil,
        action: OPDTopBarAction,
        isEmphasized: Bool = false,
        isFlexible: Bool = false,
        minWidth: CGFloat = 44.0
    ) {
        self.id = id
        self.label = label
        self.symbol = symbol
        self.action = action
        self.isEmphasized = isEmphasized
        self.isFlexible = isFlexible
        self.minWidth = minWidth
    }
}

enum OPDKeyboardLayoutBuilder {
    /// Top bar items (rendered independently by OPDTopBarView).
    static func topBarItems(compact: Bool, highlightUndo: Bool = false, typesOnly: Bool = false, hasNine: Bool = false, isNine: Bool = false, showsMarks: Bool = false) -> [OPDTopBarItem] {
        let undo = OPDTopBarItem(
            id: "tb_undo",
            label: (highlightUndo && !compact) ? "撤销" : "",
            symbol: "arrow.uturn.backward",
            action: .combo(mods: OPDHidMod.cmd, usage: OPDHidKey.z),
            isEmphasized: highlightUndo,
            minWidth: highlightUndo && !compact ? 66 : 44
        )
        let paste = OPDTopBarItem(
            id: "tb_paste",
            label: compact ? "" : "粘贴",
            symbol: "doc.on.clipboard",
            action: .combo(mods: OPDHidMod.cmd, usage: OPDHidKey.v),
            minWidth: compact ? 44 : 62
        )
        let gap = OPDTopBarItem(id: "tb_sp", action: .spacer, isFlexible: true, minWidth: 0)
        let more = OPDTopBarItem(id: "more", symbol: "ellipsis", action: .openMoreMenu, minWidth: 44)
        let escape = OPDTopBarItem(id: "tb_esc", label: "Esc", action: .combo(mods: 0, usage: OPDHidKey.escape), minWidth: 48)
        let tab = OPDTopBarItem(id: "tb_tab", label: "Tab", action: .combo(mods: 0, usage: OPDHidKey.tab), minWidth: 48)
        if typesOnly { return [escape, tab] }
        if showsMarks {
            return WujiMarks.row.enumerated().map { OPDTopBarItem(id: "tb_mark\($0)", label: $1, action: .mark($1), isEmphasized: $0 == 0, minWidth: 42) }
                + [OPDTopBarItem(id: "gap", action: .spacer, isFlexible: true, minWidth: 0), OPDTopBarItem(id: "tb_close", symbol: "xmark", action: .closeMarks)]
        }
        let nine = hasNine ? [OPDTopBarItem(id: "tb_nine", label: isNine ? "26 键" : "九宫格", action: .nineKeys(!isNine), minWidth: 56)] : []
        if isNine {   // OPDTopBarView puts the one between the gaps in the very middle, if there is room
            return [OPDTopBarItem(id: "tb_fn", label: "fn", action: .fn, minWidth: 80), escape, undo, gap] + nine
                + [gap, paste, OPDTopBarItem(id: "tb_away", symbol: "keyboard.chevron.compact.down", action: .putAway)]
        }
        if compact { return [escape, undo, gap] + nine + [paste, more] }
        return [
            escape,
            tab,
            undo,
            OPDTopBarItem(id: "tb_redo", symbol: "arrow.uturn.forward", action: .combo(mods: OPDHidMod.cmd | OPDHidMod.shift, usage: OPDHidKey.z)),
            gap,
        ] + nine + [
            // The system's character viewer
            OPDTopBarItem(id: "tb_emoji", symbol: "face.smiling", action: .combo(mods: OPDHidMod.ctrl | OPDHidMod.cmd, usage: OPDHidKey.space)),
            paste,
            more,
        ]
    }

    private static func normalizeSplitRow(left: [OPDKeySpec], right: [OPDKeySpec], gapID: String) -> [OPDKeySpec] {
        let targetWing: CGFloat = 40.5
        let gapWeight: CGFloat = 19.0
        let leftSum = max(0.01, left.reduce(0) { $0 + $1.weight })
        let rightSum = max(0.01, right.reduce(0) { $0 + $1.weight })
        let scaledLeft = left.map { k in
            OPDKeySpec(id: k.id, role: k.role, style: k.style, weight: k.weight * (targetWing / leftSum), sfSymbol: k.sfSymbol, secondaryHint: k.secondaryHint)
        }
        let scaledRight = right.map { k in
            OPDKeySpec(id: k.id, role: k.role, style: k.style, weight: k.weight * (targetWing / rightSum), sfSymbol: k.sfSymbol, secondaryHint: k.secondaryHint)
        }
        let gap = OPDKeySpec(id: gapID, role: .spacer, style: .standard, weight: gapWeight)
        return scaledLeft + [gap] + scaledRight
    }

    /// Build the 4 main keyboard rows (below the independent OPDTopBarView).
    static func mainRows(
        layer: OPDKeyboardLayer,
        isChinese: Bool,
        compact: Bool,
        isSplit: Bool = false,
        isPortrait: Bool = true,
        typesOnly: Bool = false
    ) -> [[OPDKeySpec]] {
        let showDesktopSideKeys = !compact && !isPortrait && !isSplit
        var baseRows: [[OPDKeySpec]]
        switch layer {
        case .letters:
            baseRows = letterRows(isChinese: isChinese, compact: compact, showSideKeys: showDesktopSideKeys, isPortrait: isPortrait)
        case .numbers:
            baseRows = numberRows(isChinese: isChinese, compact: compact, showSideKeys: showDesktopSideKeys, isPortrait: isPortrait)
        case .symbols:
            baseRows = symbolRows(isChinese: isChinese, compact: compact, showSideKeys: showDesktopSideKeys, isPortrait: isPortrait)
        }
        if typesOnly {   // no shortcut goes out, so no ⌘ or ⌃ either: locked by a double tap they would swallow the letters. Nor is there anybody to hear FN,
            // and without it the space bar is as wide as it was before FN came
            baseRows = baseRows.map { row in
                row.filter { if case .modifier(let bit, _, _) = $0.role { return bit & (OPDHidMod.cmd | OPDHidMod.ctrl) == 0 }; return $0.role != .fn }
                    .map { $0.role != .space || compact ? $0 : OPDKeySpec(id: $0.id, role: .space, style: .spacebar, weight: isPortrait ? 3.60 : 5.00) }
            }
        }
        guard isSplit && !compact else { return baseRows }
        return baseRows.enumerated().map { (rIdx, row) in
            let filtered = row.filter { $0.role != .spacer }
            var left: [OPDKeySpec] = []
            var right: [OPDKeySpec] = []
            if rIdx == 3 {
                let spaceIdx = filtered.firstIndex(where: { $0.role == .space }) ?? (filtered.count / 2)
                left = Array(filtered.prefix(spaceIdx)) + [OPDKeySpec(id: "space_l", role: .space, style: .spacebar, weight: 2.3)]
                right = [OPDKeySpec(id: "space_r", role: .space, style: .spacebar, weight: 2.3)] + Array(filtered.suffix(from: min(filtered.count, spaceIdx + 1)))
            } else {
                let splitIdx = max(1, (filtered.count + 1) / 2)
                left = Array(filtered.prefix(splitIdx))
                right = Array(filtered.suffix(filtered.count - splitIdx))
            }
            return normalizeSplitRow(left: left, right: right, gapID: "split_gap_\(rIdx)")
        }
    }

    private static func returnKey(compact: Bool, weight: CGFloat) -> OPDKeySpec {
        OPDKeySpec(
            id: "ret",
            role: .enter,
            style: .accent,
            weight: weight,
            sfSymbol: "return",
            secondaryHint: compact ? nil : "换行"
        )
    }

    /// The nine keys' three pages are one grid, so what they share stays where it is: the place of WujiNineColumn, Return two rows high, the bottom row.
    /// The pinyin digits go out as a keypad's: the input method tells them from those of the page 「123」 by that. A mark has no usage, but is written by it.
    static func nineCells(layer: OPDKeyboardLayer, isComposing: Bool, marks: [String], in area: NSRect, rowHeight: CGFloat, gap: NSSize) -> [OPDKeyCell] {
        func split(_ all: NSRect, _ weights: [CGFloat]) -> [NSRect] {
            let unit = (all.width - gap.width * CGFloat(weights.count - 1)) / weights.reduce(0, +)
            var x = all.minX
            return weights.map { weight in
                defer { x += unit * weight + gap.width }
                return NSRect(x: round(x), y: 0, width: round(x + unit * weight) - round(x), height: 0)
            }
        }
        func cell(_ key: OPDKeySpec, _ place: NSRect, _ row: Int, high: CGFloat = 1) -> OPDKeyCell {
            OPDKeyCell(spec: key, frame: NSRect(x: place.minX, y: area.minY + CGFloat(row) * (rowHeight + gap.height), width: place.width, height: high * (rowHeight + gap.height) - gap.height))
        }
        func page(_ id: String, _ target: OPDKeyboardLayer, _ label: String) -> OPDKeySpec { OPDKeySpec(id: id, role: .layerSwitch(target: target, label: label), style: .function) }
        func digit(_ n: UInt8) -> OPDKeySpec { sym("\(n)", n == 0 ? OPDHidKey.num0 : OPDHidKey.num1 + n - 1, false, "\(n)") }

        let columns = split(area, [0.84] + [CGFloat](repeating: 0.625, count: 6) + [1]), middle = NSRect(x: columns[1].minX, y: 0, width: columns[6].maxX - columns[1].minX, height: 0)
        let keys: [OPDKeySpec]
        switch layer {
        case .letters:
            keys = [isComposing ? sym("n1", 0x59, false, "分词") : OPDKeySpec(id: "n1", role: .marks, style: .function, secondaryHint: "@#")]
                + ["ABC", "DEF", "GHI", "JKL", "MNO", "PQRS", "TUV", "WXYZ"].enumerated().map { sym("n\($0 + 2)", 0x5A + UInt8($0), false, $1) }
        case .numbers: keys = (1...9).map(digit)
        case .symbols: keys = marks.enumerated().map { sym("mark\($0)", 0, false, $1) }
        }
        let back = page("back", .letters, "返回"), space = OPDKeySpec(id: "space", role: .space, style: layer == .numbers ? .function : .spacebar, secondaryHint: "空格")
        let low = layer == .numbers ? [back, digit(0), space] : [page("digits", .numbers, "123"), space, OPDKeySpec(id: "globe", role: .globe, style: .function, secondaryHint: "中/英")]
        let row = keys.count / 3, places = split(middle, [CGFloat](repeating: 1, count: row))
        return [
            cell(OPDKeySpec(id: "column", role: .spacer), columns[0], 0, high: 3),
            cell(layer == .symbols ? back : page("symbols", .symbols, "符号"), columns[0], 3),
            cell(OPDKeySpec(id: "bs", role: .backspace, style: .function, sfSymbol: "delete.left"), columns[7], 0),
            cell(sym("newline", OPDHidKey.enter, true, "换行", style: .function), columns[7], 1),
            cell(OPDKeySpec(id: "ret", role: .enter, style: .accent, sfSymbol: "return", secondaryHint: "回车"), columns[7], 2, high: 2),
        ] + keys.enumerated().map { cell($1, places[$0 % row], $0 / row) } + zip(low, split(middle, [1, 1.95, 1])).map { cell($0, $1, 3) }
    }

    private static func letterRows(
        isChinese: Bool,
        compact: Bool,
        showSideKeys: Bool,
        isPortrait: Bool
    ) -> [[OPDKeySpec]] {
        let r1: [OPDKeySpec] = (showSideKeys ? [
            OPDKeySpec(id: "tab", role: .tab, style: .function, weight: 1.25, sfSymbol: "arrow.right.to.line"),
        ] : []) + [
            flick("q", 0x14, "q", "Q", "1", OPDHidKey.num1, false, [v("1", OPDHidKey.num1, 0), v("`", OPDHidKey.grave, 0)]),
            flick("w", 0x1A, "w", "W", "2", OPDHidKey.num2, false),
            flick("e", 0x08, "e", "E", "3", OPDHidKey.num3, false, [v("3", OPDHidKey.num3, 0), v("=", OPDHidKey.equal, 0)]),
            flick("r", 0x15, "r", "R", "4", OPDHidKey.num4, false),
            flick("t", 0x17, "t", "T", "5", OPDHidKey.num5, false),
            flick("y", 0x1C, "y", "Y", "6", OPDHidKey.num6, false),
            flick("u", 0x18, "u", "U", "7", OPDHidKey.num7, false),
            flick("i", 0x0C, "i", "I", "8", OPDHidKey.num8, false),
            flick("o", 0x12, "o", "O", "9", OPDHidKey.num9, false),
            flick("p", 0x13, "p", "P", "0", OPDHidKey.num0, false),
        ] + [
            OPDKeySpec(id: "bs", role: .backspace, style: .function, weight: compact ? 1.35 : (showSideKeys ? 1.45 : 1.30), sfSymbol: "delete.left"),
        ]

        let r2Lead: [OPDKeySpec]
        if showSideKeys {
            r2Lead = [OPDKeySpec(id: "caps", role: .capsLock, style: .function, weight: 1.55, sfSymbol: "capslock")]
        } else if !compact {
            // Subtle iPadOS stagger indent on home row without wasting a full CapsLock column
            r2Lead = [OPDKeySpec(id: "r2_pad", role: .spacer, style: .standard, weight: 0.42)]
        } else {
            r2Lead = [OPDKeySpec(id: "r2_pad", role: .spacer, style: .standard, weight: 0.30)]
        }
        let r2: [OPDKeySpec] = r2Lead + [
            flick("a", 0x04, "a", "A", "@", OPDHidKey.num2, true),
            flick("s", 0x16, "s", "S", "#", OPDHidKey.num3, true),
            flick("d", 0x07, "d", "D", "$", OPDHidKey.num4, true),
            flick("f", 0x09, "f", "F", "&", OPDHidKey.num7, true),
            flick("g", 0x0A, "g", "G", "*", OPDHidKey.num8, true),
            flick("h", 0x0B, "h", "H", isChinese ? "（" : "(", OPDHidKey.num9, true, [v("(", OPDHidKey.num9, OPDHidMod.shift), v("[", OPDHidKey.lBracket, 0), v("{", OPDHidKey.lBracket, OPDHidMod.shift)]),
            flick("j", 0x0D, "j", "J", isChinese ? "）" : ")", OPDHidKey.num0, true, [v(")", OPDHidKey.num0, OPDHidMod.shift), v("]", OPDHidKey.rBracket, 0), v("}", OPDHidKey.rBracket, OPDHidMod.shift)]),
            flick("k", 0x0E, "k", "K", "'", OPDHidKey.quote, false),
            flick("l", 0x0F, "l", "L", isChinese ? "“" : "\"", OPDHidKey.quote, true),
        ] + [
            returnKey(compact: compact, weight: compact ? 1.45 : (showSideKeys ? 1.65 : 1.72)),
        ]

        let commaLbl = isChinese ? "，" : ","
        let dotLbl   = isChinese ? "。" : "."
        let exclamLbl = isChinese ? "！" : "!"
        let questLbl  = isChinese ? "？" : "?"

        var r3: [OPDKeySpec] = [
            OPDKeySpec(id: "lshift", role: .modifier(bit: OPDHidMod.shift, symbol: "shift", compactLabel: "⇧"), style: .function, weight: compact ? 1.30 : (showSideKeys ? 1.45 : 1.25), sfSymbol: "shift"),
            flick("z", 0x1D, "z", "Z", "%", OPDHidKey.num5, true),
            flick("x", 0x1B, "x", "X", "-", OPDHidKey.minus, false),
            flick("c", 0x06, "c", "C", "+", OPDHidKey.equal, true),
            flick("v", 0x19, "v", "V", "=", OPDHidKey.equal, false),
            flick("b", 0x05, "b", "B", isChinese ? "、" : "/", OPDHidKey.slash, false),
            flick("n", 0x11, "n", "N", isChinese ? "；" : ";", OPDHidKey.semicolon, false),
            flick("m", 0x10, "m", "M", isChinese ? "：" : ":", OPDHidKey.semicolon, true),
        ]
        if !compact {
            r3 += [
                OPDKeySpec(id: "comma", role: .character(usage: OPDHidKey.comma, primaryShift: false, label: commaLbl, shiftedLabel: isChinese ? "《" : "<", flickLabel: exclamLbl, flickUsage: OPDHidKey.num1, flickShift: true, variants: [
                    v(commaLbl, OPDHidKey.comma, 0),
                    v(isChinese ? "《" : "<", OPDHidKey.comma, OPDHidMod.shift),
                    v(exclamLbl, OPDHidKey.num1, OPDHidMod.shift),
                    v(isChinese ? "；" : ";", OPDHidKey.semicolon, 0),
                ]), weight: 0.92),
                OPDKeySpec(id: "dot", role: .character(usage: OPDHidKey.period, primaryShift: false, label: dotLbl, shiftedLabel: isChinese ? "》" : ">", flickLabel: questLbl, flickUsage: OPDHidKey.slash, flickShift: true, variants: [
                    v(dotLbl, OPDHidKey.period, 0),
                    v(isChinese ? "》" : ">", OPDHidKey.period, OPDHidMod.shift),
                    v(questLbl, OPDHidKey.slash, OPDHidMod.shift),
                    v(isChinese ? "：" : ":", OPDHidKey.semicolon, OPDHidMod.shift),
                ]), weight: 0.92),
            ]
        }
        r3.append(OPDKeySpec(id: "rshift", role: .modifier(bit: OPDHidMod.shift, symbol: "shift", compactLabel: "⇧"), style: .function, weight: compact ? 1.30 : (showSideKeys ? 1.45 : 1.25), sfSymbol: "shift"))

        let r4 = bottomRow(layer: .letters, compact: compact, isPortrait: isPortrait)
        return [r1, r2, r3, r4]
    }

    private static func numberRows(
        isChinese: Bool,
        compact: Bool,
        showSideKeys: Bool,
        isPortrait: Bool
    ) -> [[OPDKeySpec]] {
        let r1: [OPDKeySpec] = (showSideKeys ? [
            OPDKeySpec(id: "tab", role: .tab, style: .function, weight: 1.25, sfSymbol: "arrow.right.to.line"),
        ] : []) + [
            sym("1", OPDHidKey.num1, false, "1", "!"),
            sym("2", OPDHidKey.num2, false, "2", "@"),
            sym("3", OPDHidKey.num3, false, "3", "#"),
            sym("4", OPDHidKey.num4, false, "4", "$"),
            sym("5", OPDHidKey.num5, false, "5", "%"),
            sym("6", OPDHidKey.num6, false, "6", "^"),
            sym("7", OPDHidKey.num7, false, "7", "&"),
            sym("8", OPDHidKey.num8, false, "8", "*"),
            sym("9", OPDHidKey.num9, false, "9", "("),
            sym("0", OPDHidKey.num0, false, "0", ")"),
        ] + [
            OPDKeySpec(id: "bs", role: .backspace, style: .function, weight: compact ? 1.35 : 1.35, sfSymbol: "delete.left"),
        ]

        let r2: [OPDKeySpec] = (showSideKeys ? [
            OPDKeySpec(id: "sym_sw1", role: .layerSwitch(target: .symbols, label: "#+="), style: .function, weight: 1.55),
        ] : []) + [
            sym("at",     OPDHidKey.num2,      true,  "@"),
            sym("hash",   OPDHidKey.num3,      true,  "#"),
            sym("dollar", OPDHidKey.num4,      true,  isChinese ? "¥" : "$"),
            sym("amp",    OPDHidKey.num7,      true,  "&"),
            sym("star",   OPDHidKey.num8,      true,  "*"),
            sym("lparen", OPDHidKey.num9,      true,  isChinese ? "（" : "("),
            sym("rparen", OPDHidKey.num0,      true,  isChinese ? "）" : ")"),
            sym("quote",  OPDHidKey.quote,     false, "'"),
            sym("dquote", OPDHidKey.quote,     true,  isChinese ? "“”" : "\""),
        ] + [
            returnKey(compact: compact, weight: compact ? 1.45 : 1.65),
        ]

        var r3: [OPDKeySpec] = [
            OPDKeySpec(id: "sym_sw2", role: .layerSwitch(target: .symbols, label: "#+="), style: .function, weight: compact ? 1.30 : 1.30),
            sym("pct",   OPDHidKey.num5,      true,  "%"),
            sym("minus", OPDHidKey.minus,     false, "-"),
            sym("plus",  OPDHidKey.equal,     true,  "+"),
            sym("eq",    OPDHidKey.equal,     false, "="),
            sym("slash", OPDHidKey.slash,     false, isChinese ? "、" : "/"),
            sym("semi",  OPDHidKey.semicolon, false, isChinese ? "；" : ";"),
            sym("colon", OPDHidKey.semicolon, true,  isChinese ? "：" : ":"),
        ]
        if !compact {
            r3 += [
                sym("bang",  OPDHidKey.num1,   true,  isChinese ? "！" : "!"),
                sym("quest", OPDHidKey.slash,  true,  isChinese ? "？" : "?"),
            ]
        }
        r3.append(OPDKeySpec(id: "sym_sw3", role: .layerSwitch(target: .symbols, label: "#+="), style: .function, weight: compact ? 1.30 : 1.30))

        return [r1, r2, r3, bottomRow(layer: .numbers, compact: compact, isPortrait: isPortrait)]
    }

    private static func symbolRows(
        isChinese: Bool,
        compact: Bool,
        showSideKeys: Bool,
        isPortrait: Bool
    ) -> [[OPDKeySpec]] {
        let r1: [OPDKeySpec] = (showSideKeys ? [
            OPDKeySpec(id: "tab", role: .tab, style: .function, weight: 1.25, sfSymbol: "arrow.right.to.line"),
        ] : []) + [
            sym("lb",    OPDHidKey.lBracket,  false, isChinese ? "【" : "["),
            sym("rb",    OPDHidKey.rBracket,  false, isChinese ? "】" : "]"),
            sym("lbr",   OPDHidKey.lBracket,  true,  "{"),
            sym("rbr",   OPDHidKey.rBracket,  true,  "}"),
            sym("hash2", OPDHidKey.num3,      true,  "#"),
            sym("pct2",  OPDHidKey.num5,      true,  "%"),
            sym("caret", OPDHidKey.num6,      true,  "^"),
            sym("star2", OPDHidKey.num8,      true,  "*"),
            sym("plus2", OPDHidKey.equal,     true,  "+"),
            sym("eq2",   OPDHidKey.equal,     false, "="),
        ] + [
            OPDKeySpec(id: "bs", role: .backspace, style: .function, weight: compact ? 1.35 : 1.35, sfSymbol: "delete.left"),
        ]

        let r2: [OPDKeySpec] = (showSideKeys ? [
            OPDKeySpec(id: "num_sw1", role: .layerSwitch(target: .numbers, label: "123"), style: .function, weight: 1.55),
        ] : []) + [
            sym("under", OPDHidKey.minus,     true,  "_"),
            sym("bsl",   OPDHidKey.backslash, false, "\\"),
            sym("pipe",  OPDHidKey.backslash, true,  "|"),
            sym("tilde", OPDHidKey.grave,     true,  "~"),
            sym("lt",    OPDHidKey.comma,     true,  isChinese ? "《" : "<"),
            sym("gt",    OPDHidKey.period,    true,  isChinese ? "》" : ">"),
            sym("grave", OPDHidKey.grave,     false, "`"),
            sym("dot2",  OPDHidKey.period,    false, isChinese ? "。" : "."),
            sym("cma2",  OPDHidKey.comma,     false, isChinese ? "，" : ","),
        ] + [
            returnKey(compact: compact, weight: compact ? 1.45 : 1.65),
        ]

        var r3: [OPDKeySpec] = [
            OPDKeySpec(id: "num_sw2", role: .layerSwitch(target: .numbers, label: "123"), style: .function, weight: compact ? 1.30 : 1.30),
            sym("s_bang", OPDHidKey.num1,      true,  isChinese ? "！" : "!"),
            sym("s_qst",  OPDHidKey.slash,     true,  isChinese ? "？" : "?"),
            sym("s_at",   OPDHidKey.num2,      true,  "@"),
            sym("s_dlr",  OPDHidKey.num4,      true,  "$"),
            sym("s_amp",  OPDHidKey.num7,      true,  "&"),
            sym("s_qt",   OPDHidKey.quote,     false, "'"),
            sym("s_dqt",  OPDHidKey.quote,     true,  "\""),
        ]
        if !compact {
            r3 += [
                sym("s_sl",  OPDHidKey.slash,     false, "/"),
                sym("s_col", OPDHidKey.semicolon, true,  ":"),
            ]
        }
        r3.append(OPDKeySpec(id: "num_sw3", role: .layerSwitch(target: .numbers, label: "123"), style: .function, weight: compact ? 1.30 : 1.30))

        return [r1, r2, r3, bottomRow(layer: .symbols, compact: compact, isPortrait: isPortrait)]
    }

    private static func bottomRow(layer: OPDKeyboardLayer, compact: Bool, isPortrait: Bool) -> [OPDKeySpec] {
        let swTarget: OPDKeyboardLayer = (layer == .letters) ? .numbers : .letters
        let swLabel = (layer == .letters) ? ".?123" : "ABC"
        let fn = OPDKeySpec(id: "fn", role: .fn, style: .function, weight: compact ? 0.95 : 0.88)

        if compact {
            return [
                fn,
                OPDKeySpec(id: "layer_l", role: .layerSwitch(target: swTarget, label: swLabel), style: .function, weight: 1.30),
                OPDKeySpec(id: "globe",   role: .globe, style: .function, weight: 1.0, sfSymbol: "globe"),
                OPDKeySpec(id: "cmd_l",   role: .modifier(bit: OPDHidMod.cmd, symbol: "command", compactLabel: "⌘"), style: .function, weight: 0.95, sfSymbol: "command"),
                OPDKeySpec(id: "space",   role: .space, style: .spacebar, weight: 4.50),
                OPDKeySpec(id: "dismiss", role: .dismiss, style: .function, weight: 1.20, sfSymbol: "keyboard.chevron.compact.down"),
            ]
        }

        return [
            fn,
            OPDKeySpec(id: "layer_l", role: .layerSwitch(target: swTarget, label: swLabel), style: .function, weight: 1.18),
            OPDKeySpec(id: "globe",   role: .globe, style: .function, weight: 0.98, sfSymbol: "globe"),
            OPDKeySpec(id: "ctrl_l",  role: .modifier(bit: OPDHidMod.ctrl, symbol: "control", compactLabel: "⌃"), style: .function, weight: 0.88, sfSymbol: "control"),
            OPDKeySpec(id: "opt_l",   role: .modifier(bit: OPDHidMod.opt,  symbol: "option",  compactLabel: "⌥"), style: .function, weight: 0.88, sfSymbol: "option"),
            OPDKeySpec(id: "cmd_l",   role: .modifier(bit: OPDHidMod.cmd,  symbol: "command", compactLabel: "⌘"), style: .function, weight: 0.96, sfSymbol: "command"),
            OPDKeySpec(id: "space",   role: .space, style: .spacebar, weight: isPortrait ? 4.00 : 5.50),
            OPDKeySpec(id: "arr_l",   role: .arrow(usage: OPDHidKey.leftArrow,  symbol: "arrow.left"),  style: .function, weight: 0.82, sfSymbol: "arrow.left"),
            OPDKeySpec(id: "arr_u",   role: .arrow(usage: OPDHidKey.upArrow,    symbol: "arrow.up"),    style: .function, weight: 0.82, sfSymbol: "arrow.up"),
            OPDKeySpec(id: "arr_d",   role: .arrow(usage: OPDHidKey.downArrow,  symbol: "arrow.down"),  style: .function, weight: 0.82, sfSymbol: "arrow.down"),
            OPDKeySpec(id: "arr_r",   role: .arrow(usage: OPDHidKey.rightArrow, symbol: "arrow.right"), style: .function, weight: 0.82, sfSymbol: "arrow.right"),
            OPDKeySpec(id: "dismiss", role: .dismiss, style: .function, weight: 1.15, sfSymbol: "keyboard.chevron.compact.down"),
        ]
    }

    private static func flick(
        _ id: String,
        _ usage: UInt8,
        _ lower: String,
        _ upper: String,
        _ flickLbl: String,
        _ flickUsage: UInt8,
        _ flickShift: Bool,
        _ variants: [OPDKeyVariant] = []
    ) -> OPDKeySpec {
        OPDKeySpec(
            id: id,
            role: .character(
                usage: usage,
                primaryShift: false,
                label: lower,
                shiftedLabel: upper,
                flickLabel: flickLbl,
                flickUsage: flickUsage,
                flickShift: flickShift,
                variants: variants
            ),
            style: .standard,
            weight: 1.0
        )
    }

    private static func sym(
        _ id: String,
        _ usage: UInt8,
        _ shift: Bool,
        _ label: String,
        _ flickLbl: String? = nil,
        style: OPDKeyStyle = .standard
    ) -> OPDKeySpec {
        OPDKeySpec(
            id: id,
            role: .character(
                usage: usage,
                primaryShift: shift,
                label: label,
                shiftedLabel: label,
                flickLabel: flickLbl,
                flickUsage: flickLbl == nil ? nil : usage,
                flickShift: flickLbl != nil,
                variants: []
            ),
            style: style,
            weight: 1.0
        )
    }

    private static func v(_ display: String, _ usage: UInt8, _ mods: UInt8) -> OPDKeyVariant {
        OPDKeyVariant(display: display, usage: usage, mods: mods)
    }
}
