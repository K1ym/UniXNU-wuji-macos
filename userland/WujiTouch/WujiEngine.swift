// SPDX-License-Identifier: BSD-2-Clause-Patent
// In-process pinyin engine and direct text writer on one serial queue: preserves order, never blocks UI, drops stale tasks on epoch/focus/password change.
import AppKit
import Carbon.HIToolbox
import Foundation
import os

final class WujiEngine: @unchecked Sendable, WujiNineEngine {
    static let manifestVersion = 1, defaultRoot = "/Library/Application Support/WujiTouch"
    static let defaultEngineDir = defaultRoot + "/engine", defaultDictionaryDir = defaultRoot + "/rime"
    static let defaultWordsDir = NSHomeDirectory() + "/Library/Application Support/WujiTouch/words", defaultCrashGuard = NSHomeDirectory() + "/Library/Application Support/WujiTouch/.starting"
    static var live: () -> WujiNineEngine { { WujiEngine(words: defaultWordsDir) } }
    private let queue = DispatchQueue(label: "org.unixnu.wuji-touch.engine", qos: .userInteractive), rime: OPDRimeBridge, dictionary: String
    private let gate = OSAllocatedUnfairLock(initialState: WujiTurn())
    private var current = OPDRimeState(), picks: [(before: String, after: String, start: Int)] = [], generation: UInt64 = 0, syllableMap: [(word: String, digits: String)] = []
    var onState: ((OPDRimeState) -> Void)?
    nonisolated(unsafe) var onSnapshot: (@MainActor (UInt64, OPDCandidateSnapshot) -> Void)?

    init(dictionary: String = defaultDictionaryDir, words: String, engineDir: String = defaultEngineDir) {
        self.dictionary = dictionary; rime = OPDRimeBridge(sharedDataDir: dictionary, userDataDir: words, logDir: "")
        rime.engineDir = engineDir; rime.isCompiled = true
    }
    // Page turns follow all accepted keys. A focus/session change invalidates even queued turns immediately.
    func advance(_ turn: WujiTurn, clear: Bool, ordered: Bool) {
        if !ordered { gate.withLock { $0 = turn } }
        queue.async {
            if ordered { self.gate.withLock { if $0.epoch < turn.epoch { $0 = turn } } }
            if clear { self.resetState(turn.epoch) }
            else if self.isCurrent(turn.epoch) { self.snapshot(turn.epoch) }
        }
    }
    private func isCurrent(_ ep: UInt64) -> Bool { gate.withLock { $0.epoch == ep } }
    private func canWrite(_ t: WujiTicket) -> Bool {
        t.writable && t.pid > 0 && WujiWriter.frontPid() == t.pid && !WujiWriter.isSecure() && gate.withLock { $0 == t.turn }
    }
    func run(_ act: @escaping (OPDRimeBridge) -> Void) { queue.async { [rime] in act(rime) } }
    func shutdown() {
        let end = DispatchSemaphore(value: 0)
        run { $0.shutdown(); end.signal() }
        _ = end.wait(timeout: .now() + 0.2)
    }

    static func checkManifest(in dir: String) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: dir + "/manifest.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ver = obj["version"] as? Int, let files = obj["files"] as? [String: String], !files.isEmpty else { return "词库清单缺失或损坏" }
        guard ver == manifestVersion else { return "词库版本不符（\(ver)）" }
        guard obj["schema"] as? String == "t9" else { return "词库方案不是 t9" }
        let required = ["syllables.txt", "build/default.yaml", "build/t9.schema.yaml", "build/t9.prism.bin", "build/rime_ice.table.bin", "build/rime_ice.reverse.bin"]
        if let missing = required.first(where: { files[$0] == nil }) { return "词库文件缺失：\(missing)" }
        if let bad = files.keys.first(where: { $0.hasPrefix("/") || $0.contains("..") || ((try? FileManager.default.attributesOfItem(atPath: dir + "/" + $0)[.size] as? NSNumber)?.int64Value ?? 0) <= 0 }) { return "词库文件缺失：\(bad)" }
        return nil
    }
    func start(epoch: UInt64, _ done: @escaping @MainActor (UInt64, String?) -> Void) { start { err in DispatchQueue.main.async { MainActor.assumeIsolated { done(epoch, err) } } } }
    func start(_ done: @escaping (String?) -> Void) {
        run { [weak self] rime in
            guard let self else { return }
            if let bad = Self.checkManifest(in: self.dictionary) { return done(bad) }
            guard rime.start() else { return done("引擎库未加载：\(rime.refusal ?? "it does not start")") }
            var tried: OPDRimeState?, ok = rime.selectSchema("t9")
            for u in "64426".unicodeScalars where ok { ok = rime.processKeyCode(Int32(u.value), modifiers: 0, state: &tried) }
            guard ok, tried?.candidates.contains("你好") == true, tried?.preedit.isEmpty == false else { rime.shutdown(); return done("词库无效（no dictionary）") }
            rime.clearComposition()
            let d = Dictionary(uniqueKeysWithValues: Self.letters.enumerated().flatMap { n, r in r.map { ($0, Character("\(n + 2)")) } })
            self.syllableMap = ((try? String(contentsOfFile: self.dictionary + "/syllables.txt", encoding: .utf8)) ?? "").split(separator: "\n").map { ($0.lowercased(), String($0.compactMap { d[$0] })) }
            self.current = OPDRimeState(); self.picks = []; done(nil)
        }
    }

    func send(_ op: WujiNineOp, ticket t: WujiTicket, done: @escaping @MainActor (Bool) -> Void) {
        queue.async { [self] in
            var accepted = false
            defer {
                let ok = accepted && canWrite(t)
                DispatchQueue.main.async { done(ok) }
            }
            guard canWrite(t) else { return }
            accepted = true
            switch op {
            case .endWord: accepted = settle(t)
            case .key(let mods, let usage): handleKey(mods, usage, t)
            case .pick(let i, let g) where g == generation && current.candidates.indices.contains(i): ask(t) { $0.selectCandidate(onCurrentPage: UInt(i), state: &$1) }
            case .syllable(let i, let g) where g == generation:
                let open = Self.openDigits(current), list = syllables(for: open.digits)
                guard list.indices.contains(i) else { accepted = false; return }
                let rest = current.input.dropFirst(open.at + list[i].count)
                let next = rime.replaceInput(current.input.prefix(open.at) + list[i] + (rest.hasPrefix("'") ? "" : "'") + rest)
                picks.append((current.input, next.input, next.start)); publish(next, t.turn.epoch)
            case .raw: commitRawNow(t)
            case .mark(let m) where WujiMarks.all.contains(m): if settle(t) { _ = emit(m, rime.snapshotState(withCommit: m), t) }
            default: accepted = false
            }
        }
    }
    private func handleKey(_ mods: UInt8, _ usage: UInt8, _ t: WujiTicket) {
        let ep = t.turn.epoch
        func sendKey(_ vk: Int, _ f: CGEventFlags = []) { _ = WujiWriter.press(vk, f, allow: { self.canWrite(t) }); publish(current, ep) }
        switch usage {
        case 0x5A...0x61: ask(t) { $0.processKeyCode(Int32(0x32 + (usage - 0x5A)), modifiers: 0, state: &$1) }
        case 0x59: if current.isComposing && !current.input.hasSuffix("'") { ask(t) { $0.processKeyCode(0x27, modifiers: 0, state: &$1) } } else { publish(current, ep) }
        case 0x1E...0x27: let d = usage == 0x27 ? "0" : "\(usage - 0x1D)"; if settle(t) { _ = emit(d, rime.snapshotState(withCommit: d), t) }
        case 0x2A where mods & 4 != 0: if current.isComposing { resetState(ep) } else { sendKey(kVK_Delete, .maskAlternate) }
        case 0x2A:
            guard current.isComposing else { return sendKey(kVK_Delete) }
            if let last = picks.last, last.after == current.input, last.start == current.start { picks.removeLast(); publish(rime.replaceInput(last.before), ep) }
            else { ask(t, highlight: true) { $0.processKeyCode(0xff08, modifiers: 0, state: &$1) } }
        case 0x2C: if current.isComposing { ask(t) { $0.processKeyCode(0x20, modifiers: 0, state: &$1) } } else { sendKey(kVK_Space) }
        case 0x28 where mods & 2 != 0: if settle(t) { sendKey(kVK_Return, .maskShift) }
        case 0x28: if current.isComposing { commitRawNow(t) } else { sendKey(kVK_Return) }
        case 0x4F...0x52: if !current.isComposing { sendKey([kVK_RightArrow, kVK_LeftArrow, kVK_DownArrow, kVK_UpArrow][Int(usage - 0x4F)], Self.cgFlags(mods)) } else { publish(current, ep) }
        case 0x29: sendKey(kVK_Escape)
        case 0x1D where mods == 8: sendKey(kVK_ANSI_Z, .maskCommand)
        case 0x19 where mods == 8: sendKey(kVK_ANSI_V, .maskCommand)
        default: break
        }
    }

    private static let letters = ["abc", "def", "ghi", "jkl", "mno", "pqrs", "tuv", "wxyz"]
    private static func openDigits(_ st: OPDRimeState) -> (at: Int, digits: Substring) {
        let rest = st.input.dropFirst(st.start), chosen = rest.prefix { !("2"..."9").contains($0) }.count
        return (st.start + chosen, rest.dropFirst(chosen).prefix { ("2"..."9").contains($0) })
    }
    private func syllables(for digits: Substring) -> [String] {
        guard let first = digits.first?.wholeNumberValue, (2...9).contains(first) else { return [] }
        let fits = syllableMap.filter { digits.hasPrefix($0.digits) }.map(\.word)
        return (1...6).reversed().flatMap { n in fits.filter { $0.count == n } } + Self.letters[first - 2].map(String.init).filter { !fits.contains($0) }
    }
    private func settle(_ t: WujiTicket) -> Bool {
        guard current.isComposing else { return true }
        var st: OPDRimeState?
        guard canWrite(t), rime.commitComposition(&st), let st else { return false }
        return emit(st.commitText, st, t)
    }
    private func commitRawNow(_ t: WujiTicket) {
        let raw = current.preedit.replacingOccurrences(of: " ", with: "")
        rime.clearComposition(); picks = []
        _ = emit(raw, rime.snapshotState(withCommit: raw.isEmpty ? nil : raw), t)
    }
    private func ask(_ t: WujiTicket, highlight: Bool = false, _ q: (OPDRimeBridge, inout OPDRimeState?) -> Bool) {
        var st: OPDRimeState?
        _ = q(rime, &st)
        if highlight, let s = st, s.commitText == nil, s.highlightedIndex != 0 { st = rime.highlightFirst() }
        if let st { _ = emit(st.commitText, st, t) }
    }
    private func emit(_ text: String?, _ st: OPDRimeState, _ t: WujiTicket) -> Bool {
        if let text, !text.isEmpty, !WujiWriter.write(text, allow: { self.canWrite(t) }) { resetState(t.turn.epoch); return false }
        publish(st, t.turn.epoch); return true
    }
    private func resetState(_ ep: UInt64) { rime.clearComposition(); picks = []; publish(rime.snapshotState(withCommit: nil), ep) }
    private func publish(_ st: OPDRimeState, _ ep: UInt64) {
        current = st; if !st.isComposing { picks = [] }; generation &+= 1; onState?(st)
        snapshot(ep)
    }
    private func snapshot(_ ep: UInt64) {
        guard isCurrent(ep), let onSnapshot else { return }
        let st = current
        let snap = OPDCandidateSnapshot(isComposing: st.isComposing, isAsciiMode: st.isAsciiMode, preedit: String(st.preedit.prefix(256)), caretIndex: st.caretIndex,
            candidates: st.candidates.prefix(100).map { String($0.prefix(64)) }, highlightedIndex: st.highlightedIndex, page: st.pageNo, isLastPage: st.isLastPage,
            generation: generation, syllables: st.isComposing ? Array(syllables(for: Self.openDigits(st).digits).prefix(64)) : nil)
        DispatchQueue.main.async { MainActor.assumeIsolated { onSnapshot(ep, snap) } }
    }
    private static func cgFlags(_ m: UInt8) -> CGEventFlags { CGEventFlags(rawValue: (m & 1 != 0 ? CGEventFlags.maskControl.rawValue : 0) | (m & 2 != 0 ? CGEventFlags.maskShift.rawValue : 0) | (m & 4 != 0 ? CGEventFlags.maskAlternate.rawValue : 0) | (m & 8 != 0 ? CGEventFlags.maskCommand.rawValue : 0)) }
}

/// Into whatever has the focus, whichever input source is selected. Aborts immediately if password mode, epoch, or frontmost PID changes between batches.
enum WujiWriter {
    nonisolated(unsafe) static var isSecure: () -> Bool = { IsSecureEventInputEnabled() }
    nonisolated(unsafe) static var frontPid: () -> pid_t = { NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0 }
    @discardableResult static func write(_ text: String, allow: () -> Bool = { !isSecure() }) -> Bool {
        var piece: [UniChar] = []
        for character in text {
            let units = Array(String(character).utf16)
            if piece.count + units.count > 20 { guard send(0, [], piece, allow: allow) else { return false }; piece = [] }
            piece += units
        }
        return piece.isEmpty || send(0, [], piece, allow: allow)
    }
    @discardableResult static func press(_ key: Int, _ flags: CGEventFlags = [], allow: () -> Bool = { !isSecure() }) -> Bool { send(CGKeyCode(key), flags, nil, allow: allow) }
    private static func send(_ key: CGKeyCode, _ flags: CGEventFlags, _ text: [UniChar]?, allow: () -> Bool) -> Bool {
        guard !IsSecureEventInputEnabled(), allow() else { return false }
        for isDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: isDown) else { return false }
            event.flags = flags
            if let text { event.keyboardSetUnicodeString(stringLength: isDown ? text.count : 0, unicodeString: text) }
            event.post(tap: .cgSessionEventTap)
        }
        return true
    }
}
