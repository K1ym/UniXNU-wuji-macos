// SPDX-License-Identifier: BSD-2-Clause-Patent
// Candidate snapshot, nine-key mark tables, and engine interface shared between the keyboard UI and WujiEngine.

import Foundation

public struct OPDCandidateSnapshot: Codable, Equatable, Sendable {
    public let isComposing: Bool
    public let isAsciiMode: Bool
    public fileprivate(set) var preedit: String
    public let caretIndex: Int
    public fileprivate(set) var candidates: [String]
    public let highlightedIndex: Int
    public let page: Int
    public let isLastPage: Bool
    public let generation: UInt64
    /// What the next digits can be read as; nil or empty: there are none left. Optional, so that either program may be the older one.
    public fileprivate(set) var syllables: [String]?

    public init(
        isComposing: Bool = false,
        isAsciiMode: Bool = false,
        preedit: String = "",
        caretIndex: Int = 0,
        candidates: [String] = [],
        highlightedIndex: Int = 0,
        page: Int = 0,
        isLastPage: Bool = true,
        generation: UInt64 = 0,
        syllables: [String]? = nil
    ) {
        self.isComposing = isComposing
        self.isAsciiMode = isAsciiMode
        self.preedit = preedit
        self.caretIndex = caretIndex
        self.candidates = candidates
        self.highlightedIndex = highlightedIndex
        self.page = page
        self.isLastPage = isLastPage
        self.generation = generation
        self.syllables = syllables
    }

    public static let empty = OPDCandidateSnapshot()
}

/// What the nine keys' pages have that is not a pinyin key or a digit. No key of the US layout types most of it, so the input method writes it.
enum WujiMarks {
    static let row = "@#*+…～（、/".map(String.init)      // over the keys, after 「@#」
    static let text = "，。？！、：；…".map(String.init), math = ".+-*/=%:".map(String.init)   // in the column, beside the pinyin and beside the digits
    static let sets: [(name: String, marks: [String])] = [
        ("常用", "@ # ¥ % & “” ‘’ （ ） 《 》 、 ： ； —"), ("英文", ". , ? ! _ - / \\ | ~ ( ) [ ] `"),
        ("数学", "+ - × ÷ = < > ≤ ≥ ≠ ± % ^ ° π"), ("括号", "（ ） 【 】 《 》 「 」 { } [ ] < > “”"),
    ].map { ($0, $1.split(separator: " ").map(String.init)) }
    static let all = Set(row + text + math + sets.flatMap(\.marks))
}

enum WujiNineOp { case key(UInt8, UInt8), pick(Int, UInt64), syllable(Int, UInt64), raw, mark(String), endWord }

struct WujiTurn: Equatable, Sendable {
    var epoch: UInt64 = 0, focus: UInt64 = 0
}

struct WujiTicket: Sendable {
    var number: UInt64
    let turn: WujiTurn, pid: pid_t, writable: Bool
}

protocol WujiNineEngine: AnyObject {
    var onSnapshot: (@MainActor (UInt64, OPDCandidateSnapshot) -> Void)? { get set }
    func advance(_ turn: WujiTurn, clear: Bool, ordered: Bool)
    func start(epoch: UInt64, _ done: @escaping @MainActor (UInt64, String?) -> Void)
    func send(_ op: WujiNineOp, ticket: WujiTicket, done: @escaping @MainActor (Bool) -> Void)
    func shutdown()
}
