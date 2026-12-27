// SPDX-License-Identifier: BSD-2-Clause-Patent
// Native macOS Carbon Text Input Source (TIS) manager for OPD2515 Virtual Keyboard.
// Driven by kTISNotifySelectedKeyboardInputSourceChanged and kTISNotifyEnabledKeyboardInputSourcesChanged; only while a switch to Chinese is under way
// is the selected one looked at every 0.1 s. No global key monitor: that would need authorization.

import AppKit
import Carbon
import Combine
import Foundation

struct OPDInputSourceItem: Identifiable, Equatable {
    let id: String
    let localizedName: String
    let shortName: String
    let isChinese: Bool
    let isSelected: Bool
}

/// What the switching goes by, read again before every key.
struct OPDSwitchSystem {
    /// What has the focus, only to compare it with what has it later, and whether switching may go on: not in a password field, and not when the focus was
    /// asked for in vain. Nil and true: nothing has it, or there is no permission to ask.
    typealias FocusAnswer = @MainActor (_ focus: CFTypeRef?, _ maySwitch: Bool) -> Void

    var globeJob: @MainActor () -> Int = { OPDSwitchSystem.whole(OPDSwitchSystem.preference("AppleFnUsageType", of: "com.apple.HIToolbox")) ?? -1 }
    var hotKeys: @MainActor () -> [String: Any] = { OPDSwitchSystem.preference("AppleSymbolicHotKeys", of: "com.apple.symbolichotkeys") as? [String: Any] ?? [:] }
    var front: @MainActor () -> pid_t = { NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0 }
    var asksForPassword: @MainActor () -> Bool = { IsSecureEventInputEnabled() }
    var focus: @MainActor (@escaping FocusAnswer) -> Void = { $0(nil, true) }
    var sources: @MainActor () -> [OPDInputSourceItem] = { OPDInputSourceManager.enabledSources() }
    var selectedID: @MainActor () -> String = { OPDInputSourceManager.selectedSource()?.id ?? "" }
    var select: @MainActor (String) -> Bool = { OPDInputSourceManager.select($0) }

    private static func preference(_ key: String, of domain: String) -> Any? {
        CFPreferencesAppSynchronize(domain as CFString)
        return CFPreferencesCopyAppValue(key as CFString, domain as CFString)
    }

    /// `defaults` may have left a string in the place of a number.
    private static func whole(_ value: Any?) -> Int? { (value as? NSNumber)?.intValue ?? (value as? NSString)?.integerValue }

    /// Whether the system's shortcut of this number is certainly on, and still Space with these modifiers: any other combination would be typed. An entry
    /// that does not say all of it is off.
    static func isOn(_ number: Int, with flags: NSEvent.ModifierFlags, in hotKeys: [String: Any]) -> Bool {
        guard let entry = hotKeys[String(number)] as? [String: Any], whole(entry["enabled"]) == 1 else { return false }
        guard let keys = (entry["value"] as? [String: Any])?["parameters"] as? [Any] else { return false }
        return keys.count == 3 && whole(keys[1]) == kVK_Space && whole(keys[2]) == Int(flags.rawValue)
    }
}

@MainActor
final class OPDInputSourceManager: ObservableObject {
    @Published private(set) var sources: [OPDInputSourceItem] = []
    @Published private(set) var currentSourceID: String = ""
    @Published private(set) var currentSourceName: String = "ABC"
    @Published private(set) var isChineseActive: Bool = false
    @Published private(set) var isCapsLockOn: Bool = false

    var onChange: (() -> Void)?
    /// Where a switch that is still trying wants to go. Nil again once it is there, was refused or given up.
    private(set) var goal: String?
    var onSwitchEnded: (() -> Void)?   // a moment later, when whoever ended it is done

    private var dncObservers: [NSObjectProtocol] = []
    private var hopGeneration: UInt64 = 0
    private var focusAtFirst: CFTypeRef?   // when the latest request began
    var system = OPDSwitchSystem()   // a test puts its own in its place
    /// Globe was tried, its setting cannot be read, and nothing changed. Counts until that setting does.
    private var globeFailed = false
    private var knownJob = -1
    /// Sends the system's own key for switching.
    var sendSwitchKey: ((WujiSwitch) -> Void)?
    /// Whether such a key would go out at once and alone.
    var keysAreFree: () -> Bool = { true }
    /// The keyboard is up for a password field.
    var isForPassword = false
    var asksForPassword: Bool { isForPassword || system.asksForPassword() }

    init() {
        refresh()
    }

    func start() {
        refresh()
        let dnc = DistributedNotificationCenter.default()
        let names = [
            Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            Notification.Name(kTISNotifyEnabledKeyboardInputSourcesChanged as String),
        ]
        for name in names {
            let obs = dnc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refresh()
                }
            }
            dncObservers.append(obs)
        }
    }

    func stop() {
        let dnc = DistributedNotificationCenter.default()
        for obs in dncObservers { dnc.removeObserver(obs) }
        dncObservers.removeAll()
    }

    fileprivate static func selectedSource() -> OPDInputSourceItem? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return nil }
        let id = stringProperty(source, key: kTISPropertyInputSourceID) ?? "", isZh = isChineseSource(id: id, src: source)
        let name = stringProperty(source, key: kTISPropertyLocalizedName) ?? "ABC"
        return OPDInputSourceItem(id: id, localizedName: name, shortName: makeShortName(id: id, localized: name, isChinese: isZh), isChinese: isZh, isSelected: true)
    }

    static func isLegacyNine(_ id: String) -> Bool { id.hasPrefix("org.unixnu.inputmethod.OPDRime") }

    fileprivate static func enabledSources() -> [OPDInputSourceItem] {
        let curID = selectedSource()?.id ?? ""
        let filter: [CFString: Any] = [
            kTISPropertyInputSourceCategory: kTISCategoryKeyboardInputSource as Any,
            kTISPropertyInputSourceIsEnabled: kCFBooleanTrue as Any,
            kTISPropertyInputSourceIsSelectCapable: kCFBooleanTrue as Any,
        ]
        var list: [OPDInputSourceItem] = []
        if let rawList = TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource] {
            for src in rawList {
                guard let sid = stringProperty(src, key: kTISPropertyInputSourceID) else { continue }
                // Skip non-typing utility modes and legacy nine-key IME if any appear
                if sid.contains("PressAndHold") || sid.contains("CharacterPalette") || isLegacyNine(sid) { continue }
                let fullName = stringProperty(src, key: kTISPropertyLocalizedName) ?? sid
                let isZh = isChineseSource(id: sid, src: src)
                let item = OPDInputSourceItem(
                    id: sid,
                    localizedName: fullName,
                    shortName: makeShortName(id: sid, localized: fullName, isChinese: isZh),
                    isChinese: isZh,
                    isSelected: sid == curID
                )
                list.append(item)
            }
        }

        return list
    }

    func refresh() {
        sources = system.sources()
        currentSourceID = system.selectedID()
        if !isLocked && !isAsLocked { sourceWhileLocked = "" }   // another one since: English is only English again when it comes back
        if let active = sources.first(where: { $0.isSelected }) ?? Self.selectedSource() {
            currentSourceName = active.shortName
            isChineseActive = active.isChinese
        }

        isCapsLockOn = NSEvent.modifierFlags.contains(.capsLock)
        onChange?()
    }

    // MARK: - Switching

    /// A wish to switch the input source, for the program and the field that have the focus as it begins. Everything that switches goes this way: the Globe key,
    /// its menu, the combination deck, what is put back after unlocking, and every further try. Only the lock screen's English does not.
    /// It ends with the next one, with `cancelSwitch`, and when its next step would go to another field or into a password.
    struct Request {
        fileprivate let number: UInt64
        fileprivate let front: pid_t?   // nil while unlocking: the front program changes by itself then, which is no reason to stop
    }

    func beginSwitch(unlocking: Bool = false) -> Request {
        cancelSwitch()
        let request = Request(number: hopGeneration, front: unlocking ? nil : system.front())
        focusAtFirst = nil
        if !unlocking {
            system.focus { [weak self] focus, maySwitch in
                guard let self, self.hopGeneration == request.number else { return }
                self.focusAtFirst = focus
                if !maySwitch { self.cancelSwitch() }
            }
        }
        return request
    }

    /// A switch that is still trying must not go on: its keys would go to another window.
    func cancelSwitch() {
        hopGeneration &+= 1
        endGoal()
    }

    private func end(_ request: Request) { if request.number == hopGeneration { endGoal() } }
    private func endGoal() {
        guard goal != nil else { return }
        goal = nil
        DispatchQueue.main.async { [weak self] in self?.onSwitchEnded?() }
    }

    private func isValid(_ request: Request) -> Bool {
        request.number == hopGeneration && !asksForPassword && (request.front == nil || request.front == system.front())
    }

    /// Looks once more at everything the wish goes by, and takes the step if all of it is still so. If not, there is no other step.
    private func step(_ request: Request, _ take: @escaping @MainActor () -> Void) {
        guard isValid(request), keysAreFree() else { return end(request) }
        system.focus { [weak self] focus, maySwitch in
            guard let self else { return }
            guard self.isValid(request), self.keysAreFree(), maySwitch else { return self.end(request) }
            let first = request.front == nil ? focus : self.focusAtFirst   // while unlocking it may move
            guard (focus == nil) == (first == nil) else { return self.end(request) }
            if let focus, let first, !CFEqual(focus, first) { return self.end(request) }
            if request.front == nil {
                guard self.isAsLocked else { return self.end(request) }
                self.sourceWhileLocked = nil   // from here on it changes by the switching itself
            }
            take()
        }
    }

    /// Short press on the Globe key: the next input source in the menu's order.
    func cycleNextInputSource(for request: Request? = nil) {
        let request = request ?? beginSwitch()
        refresh()
        guard sources.count > 1 else { return }
        let current = sources.firstIndex(where: { $0.id == currentSourceID }) ?? -1
        switchTo(sources[(current + 1) % sources.count], for: request)
    }

    /// On macOS 27, TISSelectInputSource from a background app can update the menu bar without
    /// starting a Chinese input method in the front app, so those are reached with the system's own key, if there is one.
    func switchTo(_ target: OPDInputSourceItem, for request: Request) {
        if target.id == system.selectedID() { return }   // the system's keys would lead away from it
        if request.number == hopGeneration { goal = target.id }
        if target.isChinese { return hop(to: target.id, remaining: 4, for: request) }
        step(request) {
            if !self.selectInputSource(id: target.id) { self.sendKey(self.howToSwitch()) }
            self.end(request)
        }
    }

    private func howToSwitch() -> WujiSwitch {
        let job = system.globeJob(), hotKeys = system.hotKeys()
        if job != knownJob {
            knownJob = job
            globeFailed = false
        }
        return WujiHowToSwitch(Int32(clamping: job), globeFailed, OPDSwitchSystem.isOn(60, with: .control, in: hotKeys),
                               OPDSwitchSystem.isOn(61, with: [.control, .option], in: hotKeys), Int32(clamping: sources.count))
    }

    private func sendKey(_ key: WujiSwitch) {
        if key != WujiSwitchByName { sendSwitchKey?(key) }
    }

    /// Chinese is only reached by its name, which may not start it in the front app: the menu then says which shortcut to turn on.
    var lacksKey: Bool { sources.count > 1 && howToSwitch() == WujiSwitchByName }

    // MARK: - Lock screen

    private var sourceBeforeLock: String?
    private var sourceWhileLocked: String?   // until the first step back from it
    /// Otherwise the user has chosen another one since, or is back at the one from before the lock.
    private var isAsLocked: Bool { sourceWhileLocked == nil || sourceWhileLocked == system.selectedID() }

    static func englishSource(in sources: [OPDInputSourceItem]) -> OPDInputSourceItem? {
        sources.first { $0.id == "com.apple.keylayout.ABC" } ?? sources.first { !$0.isChinese }
    }

    var english: OPDInputSourceItem? { Self.englishSource(in: sources) }
    private(set) var isLocked = false
    /// The selected source is only the one for the lock screen.
    var isForLock: Bool { isLocked || sourceWhileLocked != nil && isAsLocked }

    /// Also in a password field, where no request gets through.
    func useEnglishNow() {
        cancelSwitch()
        if let english { _ = selectInputSource(id: english.id) }
    }

    /// May be called again while locked: what was selected before the lock is kept.
    func useEnglishWhileLocked() {
        isLocked = true
        cancelSwitch()
        refresh()
        guard let english = Self.englishSource(in: sources), english.id != currentSourceID else { return }
        sourceBeforeLock = currentSourceID
        sourceWhileLocked = english.id
        if !selectInputSource(id: english.id) { NSLog("wuji-touch: the system kept its input source on the lock screen") }
    }

    func restoreAfterLock() {
        isLocked = false
        guard let id = sourceBeforeLock else { return refresh() }
        sourceBeforeLock = nil
        restore(id, for: beginSwitch(unlocking: true), tries: 10)
    }

    /// The lock screen's own password field may take a moment to go, and the program behind it one to answer.
    private func restore(_ id: String, for request: Request, tries: Int) {
        guard tries > 0, hopGeneration == request.number, isAsLocked else { return }
        system.focus { [weak self] _, maySwitch in
            guard let self, self.hopGeneration == request.number else { return }
            if self.asksForPassword || !maySwitch {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.restore(id, for: request, tries: tries - 1) }
                return
            }
            self.refresh()
            if let source = self.sources.first(where: { $0.id == id }) { self.switchTo(source, for: request) }
        }
    }

    /// `failed`: a key that has changed nothing, and is not sent a second time.
    private func hop(to targetID: String, remaining: Int, after failed: WujiSwitch? = nil, for request: Request) {
        step(request) {
            let key = remaining > 0 ? self.howToSwitch() : WujiSwitchByName
            guard key != WujiSwitchByName && key != failed else {
                if !self.selectInputSource(id: targetID) || self.system.selectedID() != targetID { NSLog("wuji-touch: the system kept its input source") }
                return self.end(request)
            }
            let before = self.system.selectedID()
            if before == targetID {   // it came while the focus was asked for
                self.refresh()
                return self.end(request)
            }
            self.sendKey(key)
            self.awaitChange(from: before, to: targetID, by: key, checks: 8, remaining: remaining, for: request)
        }
    }

    private func awaitChange(from before: String, to targetID: String, by key: WujiSwitch, checks: Int, remaining: Int, for request: Request) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) { [weak self] in
            guard let self else { return }
            guard self.isValid(request) else { return self.end(request) }
            let now = self.system.selectedID()
            if now == targetID {
                self.refresh()
                self.end(request)
            } else if now == before && checks > 1 {
                self.awaitChange(from: before, to: targetID, by: key, checks: checks - 1, remaining: remaining, for: request)
            } else {
                if now == before && key == WujiSwitchByGlobe { self.globeFailed = true }
                self.hop(to: targetID, remaining: remaining - 1, after: now == before ? key : nil, for: request)
            }
        }
    }

    private func selectInputSource(id: String) -> Bool {
        guard system.select(id) else { return false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
            self?.refresh()
        }
        return true
    }

    fileprivate static func select(_ targetID: String) -> Bool {
        let filter: [CFString: Any] = [
            kTISPropertyInputSourceID: targetID,
        ]
        guard let rawList = TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource],
              let target = rawList.first else {
            return false
        }
        return TISSelectInputSource(target) == noErr
    }

    private static func stringProperty(_ src: TISInputSource, key: CFString) -> String? {
        guard let ptr = TISGetInputSourceProperty(src, key) else { return nil }
        return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
    }

    private static func isChineseSource(id: String, src: TISInputSource) -> Bool {
        let low = id.lowercased()
        if low.contains("scim") || low.contains("tcim") || low.contains("pinyin") ||
           low.contains("wubi") || low.contains("shuangpin") || low.contains("chinese") || low.contains("rime") {
            return true
        }
        if let ptr = TISGetInputSourceProperty(src, kTISPropertyInputSourceLanguages) {
            let langs = Unmanaged<CFArray>.fromOpaque(ptr).takeUnretainedValue() as? [String] ?? []
            if langs.contains(where: { $0.hasPrefix("zh") }) { return true }
        }
        return false
    }

    private static func makeShortName(id: String, localized: String, isChinese: Bool) -> String {
        let low = id.lowercased()
        if low.contains("itabc") || low.contains("pinyin") { return "简体拼音" }
        if low.contains("wubi") { return "五笔" }
        if low.hasSuffix(".abc") || localized == "ABC" { return "ABC" }
        if low.hasSuffix(".us") || localized == "U.S." { return "English" }
        if isChinese && localized.count > 8 { return "中文" }
        return localized
    }
}
