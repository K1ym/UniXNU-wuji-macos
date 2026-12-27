// SPDX-License-Identifier: BSD-2-Clause-Patent
// OPDUnlockSettingsView — Liquid Glass settings for PIN and pattern unlock, from UniXNU OPDTouchControl.
// Talks directly to root LaunchDaemon opd-unlockd over /var/run/org.unixnu.opdunlock.sock
// (zero sudo popups, zero plaintext storage, zero extra menu bar icons, 100% native SF Symbols).

import AppKit
import Combine
import Darwin
import Foundation
import SwiftUI

private let kUnlockBlue = Color(red: 0.04, green: 0.52, blue: 1.0)
private let kUnlockGlassTint = Color.black.opacity(0.18)

// MARK: - Unix Domain Socket Client to opd-unlockd + the calls that lock

final class OPDUnlockDaemonClient {
    static let sockPath = "/var/run/org.unixnu.opdunlock.sock"

    static func send(_ payload: [String: Any], timeout: Int = 12) -> [String: Any]? {
        guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
              var jsonStr = String(data: jsonData, encoding: .utf8) else {
            return nil
        }
        jsonStr.append("\n")

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        if fd < 0 { return nil }
        defer { Darwin.close(fd) }

        var one: Int32 = 1
        Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: timeout, tv_usec: 0)
        Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = sockPath.utf8CString
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        if pathBytes.count > maxLen { return nil }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                for i in 0..<pathBytes.count { dst[i] = pathBytes[i] }
            }
        }

        let connectRc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connectRc != 0 { return nil }

        let sendBytes = Array(jsonStr.utf8)
        var off = 0
        while off < sendBytes.count {
            let w = sendBytes.withUnsafeBytes { raw in
                Darwin.write(fd, raw.baseAddress!.advanced(by: off), sendBytes.count - off)
            }
            if w <= 0 { return nil }
            off += w
        }

        var respData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n <= 0 { break }
            respData.append(buf, count: n)
            if buf[0..<n].contains(UInt8(ascii: "\n")) || respData.count > 16384 { break }
        }
        guard !respData.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: respData) as? [String: Any] else {
            return nil
        }
        return obj
    }

    /// The two calls of login.framework; no public header has them. False: this system lacks the call.
    private static func call(_ name: String) -> Bool {
        guard let login = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/A/login", RTLD_LAZY),
              let symbol = dlsym(login, name) else { return false }
        unsafeBitCast(symbol, to: (@convention(c) () -> Void).self)()
        return true
    }

    /// Leaves this session running behind the login window, where the PIN screen is.
    static func switchToLoginWindow() -> Bool { call("SACSwitchToLoginWindow") }

    /// The lock notification that follows takes it from there, as for every other way to lock.
    static func lockScreen() { if !call("SACLockScreenImmediate") { NSLog("wuji-touch: cannot lock the screen") } }
}

// MARK: - Observable Store for Unlock Settings

@MainActor
final class OPDUnlockSettingsStore: ObservableObject {
    @Published var daemonReachable: Bool = false
    @Published var authdbKnown: Bool = false     // false: not to be read, being written or no good, so neither on nor off
    @Published var authdbEnabled: Bool = false
    @Published var autoLoginEnabled: Bool = false
    @Published var pinEnabled: Bool = false
    @Published var pinLength: Int = 4
    @Published var patternEnabled: Bool = false
    @Published var defaultMode: String = "pin"     // "pin" | "pattern"
    @Published var handedness: String = "center"   // "left" | "center" | "right"
    @Published var hidePattern: Bool = false
    @Published var failCount: Int = 0
    @Published var cooldownRemaining: Int = 0
    @Published var forceNativePassword: Bool = false
    @Published var feedbackText: String = ""
    @Published var feedbackIsError: Bool = false
    @Published var busy: Bool = false
    @Published var pinStale: Bool = false       // the system password changed: to be set again
    @Published var patternStale: Bool = false
    @Published var notice: String = ""          // what the user has to know before anything else

    func refresh() {
        Task.detached(priority: .userInitiated) {
            let resp = OPDUnlockDaemonClient.send(["cmd": "status"])
            await MainActor.run {
                self.apply(resp)
            }
        }
    }

    private func apply(_ resp: [String: Any]?) {
        guard let resp, (resp["ok"] as? Bool) == true else {
            daemonReachable = false
            authdbKnown = false
            return
        }
        daemonReachable = true
        authdbKnown = (resp["authdbKnown"] as? Bool) ?? false
        authdbEnabled = authdbKnown && (resp["authdbEnabled"] as? Bool) ?? false
        autoLoginEnabled = (resp["autoLoginEnabled"] as? Bool) ?? false
        pinEnabled = (resp["pinEnabled"] as? Bool) ?? false
        pinLength = (resp["pinLength"] as? Int) ?? 4
        patternEnabled = (resp["patternEnabled"] as? Bool) ?? false
        defaultMode = (resp["defaultMode"] as? String) ?? "pin"
        handedness = (resp["handedness"] as? String) ?? "center"
        hidePattern = (resp["hidePattern"] as? Bool) ?? false
        failCount = (resp["failCount"] as? Int) ?? 0
        cooldownRemaining = (resp["cooldownRemaining"] as? Int) ?? 0
        forceNativePassword = (resp["forceNativePassword"] as? Bool) ?? false
        pinStale = (resp["pinStale"] as? Bool) ?? false
        patternStale = (resp["patternStale"] as? Bool) ?? false
        if !authdbKnown {
            notice = Self.undecided
        } else if let why = resp["autoRestored"] as? String, !why.isEmpty, !authdbEnabled {
            notice = "已自动换回系统登录界面：" + (Self.restoredText[why] ?? why)
        } else if (resp["vaultCorrupt"] as? Bool) == true {
            notice = "PIN 和手势的数据坏了，请重新设置"
        } else if (resp["vaultSaveFailed"] as? Bool) == true {
            notice = "系统密码改过，旧的 PIN 和手势已经停用，但没能记到磁盘上，请检查磁盘空间"
        } else if autoLoginEnabled && !authdbEnabled {
            notice = Self.errorText["auto_login_on"] ?? ""
        } else if (resp["autoLoginKnown"] as? Bool) == false && !authdbEnabled {
            notice = Self.errorText["auto_login_unknown"] ?? ""
        } else if pinStale || patternStale {
            notice = "系统密码改过，" + (pinStale && patternStale ? "PIN 和手势" : pinStale ? "PIN" : "手势") + "已失效，请重新设置"
        } else {
            notice = ""
        }
    }

    private static let restoredText = [
        "not_shown": "上次没有登录成功，PIN 界面没有显示出来",
        "not_logged_in": "上次有人试过解锁，但没能登录就断电了",
        "never_logged_in": "连续三次开机，都停在 PIN 界面没登录就断电了",
        "plugin_damaged": "PIN 界面的插件缺失、损坏或加载不了",
        "switch_interrupted": "上次启用到一半就断电了",
        "rule_damaged": "系统登录规则坏了，已经用备份还原",
    ]

    private static let undecided = "还不能确定现在是不是用 PIN 登录。先别锁屏，也别重启，从电脑核对"

    private static let errorText = [
        "invalid_macos_password": "系统登录密码不对",
        "directory_unavailable": "系统暂时核对不了密码，请稍后再试",
        "auto_login_on": "系统开着自动登录，开机会跳过 PIN。请先到「系统设置 → 用户与群组」关掉自动登录，再启用",
        "auto_login_unknown": "读不出系统的自动登录设置，没有启用。请稍后再试",
        "guard_not_running": "开机守卫没有在工作，万一登录不了就没有退路，所以没有启用。请过半分钟再试，还是不行就重启平板",
        "plugin_not_usable": "PIN 界面的插件不完整或加载不了，没有启用",
        "nothing_set_up": "还没有设好 PIN 或手势",
        "invalid_format": "PIN 要 4–8 位数字，手势至少连 4 个点",
        "authdb_unreadable": "读不出系统登录规则，没有改动",
        "authdb_busy": "系统登录规则正在被改动，请过一分钟再试",
        "authdb_unexpected": "系统登录规则和预期的不一样，没有改动",
        "backup_failed": "没能先把系统登录规则备份好，没有改动",
        "backup_invalid": "系统登录规则已经不是认识的样子，备份也不能用，没能停用",
        "authdb_write_failed": "系统登录规则没有写成，请再试一次",
        "rollback_failed": "写入失败，也没能还原。先别锁屏，从电脑核对。电脑不在手边就重启，开机会自动换回系统登录界面，可能要重启两次",
        "save_unanswered": "没有收到保存的结果，不知道新的 PIN 或手势存好没有，请再设一次",
        "counter_unavailable": "输错次数存不下来，没有保存",
        "vault_save_failed": "没能写到磁盘上，没有保存，请检查磁盘空间",
        "unauthorized": "锁屏服务不认这个程序，请检查 WujiTouch 是否装在“应用程序”里",
        "no_answer": "锁屏服务没有响应",
    ]

    /// Sends the steps in order, then asks how things stand until the login rule is one or the other, and believes only that:
    /// an answer that got lost says neither yes nor no. `wantOn`: what the login screen should be afterwards.
    private func run(_ steps: [[String: String]], wantOn: Bool?, success: String, completion: @escaping (Bool, String) -> Void = { _, _ in }) {
        busy = true
        Task.detached(priority: .userInitiated) {
            var failure: String?
            var finished = 0
            for step in steps {
                let resp = OPDUnlockDaemonClient.send(step, timeout: 60)   // switching on tries the plugin first
                if (resp?["ok"] as? Bool) != true {
                    failure = (resp?["error"] as? String) ?? (step["cmd"]?.hasPrefix("setup_") == true ? "save_unanswered" : "no_answer")
                    break
                }
                finished += 1
            }
            let (code, saved) = (failure, steps.count > 1 && finished > 0)
            let end = Date().addingTimeInterval(120)
            var waiting = true
            while waiting {
                let status = OPDUnlockDaemonClient.send(["cmd": "status"])
                await MainActor.run { self.apply(status) }
                waiting = wantOn != nil && (code ?? "no_answer") == "no_answer" && (status?["authdbKnown"] as? Bool) == false && Date() < end
                if waiting { try? await Task.sleep(for: .seconds(2)) }
            }
            await MainActor.run {
                self.busy = false
                let text: String
                if let code, code != "no_answer" || wantOn == nil {
                    text = (!saved ? "" : self.authdbKnown && !self.authdbEnabled ? "已保存，但没有启用：" : "已保存。") + (Self.errorText[code] ?? "没有成功（\(code)）")
                } else if wantOn != nil && !self.authdbKnown {
                    text = (saved ? "已保存。" : "") + Self.undecided
                } else if let wantOn, self.authdbEnabled != wantOn {
                    text = saved ? "已保存，但没有启用，请再试一次" : "没有生效，登录方式还是原来的，请再试一次"
                } else {
                    text = success
                }
                self.feedbackIsError = text != success
                self.feedbackText = text
                completion(!self.feedbackIsError, text)
            }
        }
    }

    func updatePrefs(defaultMode: String? = nil, handedness: String? = nil, hidePattern: Bool? = nil) {
        var req: [String: Any] = ["cmd": "set_prefs"]
        if let dm = defaultMode { req["defaultMode"] = dm; self.defaultMode = dm }
        if let h = handedness { req["handedness"] = h; self.handedness = h }
        if let hp = hidePattern { req["hidePattern"] = hp; self.hidePattern = hp }
        Task.detached(priority: .userInitiated) {
            let resp = OPDUnlockDaemonClient.send(req)
            await MainActor.run { self.apply(resp) }
        }
    }

    func disableUnlock() {
        run([["cmd": "disable_authdb"]], wantOn: false, success: "已换回系统登录界面")
    }

    func enableUnlock(password: String, completion: @escaping (Bool, String) -> Void) {
        run([["cmd": "enable_authdb", "password": password]], wantOn: true, success: "已启用 PIN / 手势锁屏", completion: completion)
    }

    func savePin(pin: String, password: String, autoEnable: Bool, completion: @escaping (Bool, String) -> Void) {
        save(["cmd": "setup_pin", "password": password, "secret": pin], what: "PIN", autoEnable: autoEnable, completion: completion)
    }

    func savePattern(nodes: [Int], password: String, autoEnable: Bool, completion: @escaping (Bool, String) -> Void) {
        save(["cmd": "setup_pattern", "password": password, "secret": nodes.map(String.init).joined(separator: "-")],
             what: "手势", autoEnable: autoEnable, completion: completion)
    }

    private func save(_ step: [String: String], what: String, autoEnable: Bool, completion: @escaping (Bool, String) -> Void) {
        let enable = ["cmd": "enable_authdb", "password": step["password"] ?? ""]
        run(autoEnable ? [step, enable] : [step], wantOn: autoEnable ? true : nil,
            success: autoEnable ? "已保存\(what)并启用" : "已更新\(what)", completion: completion)
    }

    func resetLockout(password: String, completion: @escaping (Bool, String) -> Void) {
        run([["cmd": "reset_lockout", "password": password]], wantOn: nil, success: "已清零输错次数", completion: completion)
    }
}

// MARK: - Interactive 3x3 Pattern Recorder

@available(macOS 26.0, *)
struct OPDMiniPatternRecorder: View {
    @Binding var recordedNodes: [Int]
    @State private var currentPoint: CGPoint? = nil
    @State private var dragging = false

    private let size: CGFloat = 270
    private var spacing: CGFloat { size / 3.0 }

    private func center(for i: Int) -> CGPoint {
        CGPoint(x: spacing * (CGFloat(i % 3) + 0.5), y: spacing * (CGFloat(i / 3) + 0.5))
    }

    private func midpoint(_ a: Int, _ b: Int) -> Int? {
        let ar = a / 3, ac = a % 3, br = b / 3, bc = b % 3
        let dr = ar - br, dc = ac - bc
        if (dr == 0 && abs(dc) == 2) || (dc == 0 && abs(dr) == 2) || (abs(dr) == 2 && abs(dc) == 2) {
            return ((ar + br) / 2) * 3 + ((ac + bc) / 2)
        }
        return nil
    }

    private func hit(_ pt: CGPoint) -> Int? {
        for i in 0..<9 {
            let c = center(for: i)
            let dx = pt.x - c.x, dy = pt.y - c.y
            if dx * dx + dy * dy <= 34 * 34 { return i }
        }
        return nil
    }

    var body: some View {
        ZStack {
            Canvas { ctx, _ in
                guard !recordedNodes.isEmpty else { return }
                var p = Path()
                p.move(to: center(for: recordedNodes[0]))
                for n in recordedNodes.dropFirst() { p.addLine(to: center(for: n)) }
                if dragging, let cp = currentPoint { p.addLine(to: cp) }
                ctx.stroke(p, with: .color(kUnlockBlue.opacity(0.9)),
                           style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
            }
            ForEach(0..<9, id: \.self) { i in
                let on = recordedNodes.contains(i)
                Circle()
                    .fill(on ? Color.white : Color.white.opacity(0.18))
                    .frame(width: 48, height: 48)
                    .overlay(
                        Circle()
                            .fill(on ? kUnlockBlue : Color.white.opacity(0.75))
                            .frame(width: on ? 17 : 11, height: on ? 17 : 11)
                    )
                    .position(center(for: i))
            }
        }
        .frame(width: size, height: size)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { v in
                    if !dragging {
                        dragging = true
                        recordedNodes = []
                    }
                    currentPoint = v.location
                    if let h = hit(v.location), !recordedNodes.contains(h) {
                        if let prev = recordedNodes.last, let m = midpoint(prev, h), !recordedNodes.contains(m) {
                            recordedNodes.append(m)
                        }
                        recordedNodes.append(h)
                    }
                }
                .onEnded { _ in
                    dragging = false
                    currentPoint = nil
                }
        )
    }
}

// MARK: - Inline Liquid Glass "触控解锁" Card inside OPDControlCenterPanelView

enum OPDUnlockEditorMode {
    case none
    case pin
    case pattern
    case enableAuth
    case resetCount
}

@available(macOS 26.0, *)
struct OPDUnlockControlCard: View {
    @ObservedObject var unlockStore: OPDUnlockSettingsStore
    @Binding var expanded: Bool
    let onDismissPanel: () -> Void

    @State private var editor: OPDUnlockEditorMode = .none
    @State private var macosPassword: String = ""
    @State private var newPin: String = ""
    @State private var recordedPattern: [Int] = []
    @State private var localMsg: String = ""
    @State private var localErr: Bool = false

    private var subtitleText: String {
        if !unlockStore.daemonReachable { return "后台服务未连接" }
        if !unlockStore.authdbKnown { return "还不能确定是否启用" }
        if !unlockStore.authdbEnabled {
            if unlockStore.pinStale || unlockStore.patternStale { return "已失效 · 未启用" }
            if unlockStore.pinEnabled || unlockStore.patternEnabled { return "已配置 · 未启用" }
            return "未配置"
        }
        if !unlockStore.pinEnabled && !unlockStore.patternEnabled { return "已启用 · 需要重新设置" }
        let modeName = unlockStore.defaultMode == "pattern" ? "九宫格手势" : "\(unlockStore.pinLength) 位 PIN"
        return "已启用 · \(modeName)"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(.snappy(duration: 0.22)) {
                        expanded.toggle()
                        if expanded { unlockStore.refresh() }
                    }
                } label: {
                    HStack(spacing: 10) {
                        ZStack {
                            Circle()
                                .fill(unlockStore.authdbEnabled ? Color.white : Color.white.opacity(0.18))
                                .frame(width: 44, height: 44)
                            Image(systemName: unlockStore.authdbEnabled ? "lock.shield.fill" : "lock.fill")
                                .font(.system(size: 20.5, weight: .semibold))
                                .foregroundStyle(unlockStore.authdbEnabled ? kUnlockBlue : Color.white.opacity(0.92))
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text("触控解锁")
                                .font(.system(size: 17.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .shadow(color: .black.opacity(0.28), radius: 2, y: 0.5)
                            Text(subtitleText)
                                .font(.system(size: 14.5, weight: .medium))
                                .foregroundStyle(.white.opacity(unlockStore.authdbEnabled ? 0.92 : 0.72))
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                // Quick Lock Screen button
                Button {
                    onDismissPanel()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        OPDUnlockDaemonClient.lockScreen()
                    }
                } label: {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .frame(width: 39, height: 39)
                        .background(Color.white.opacity(0.16), in: Circle())
                }
                .buttonStyle(.plain)
                .help("立即锁屏")

                Button {
                    withAnimation(.snappy(duration: 0.22)) {
                        expanded.toggle()
                        if expanded { unlockStore.refresh() }
                    }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.82))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .frame(width: 33, height: 39)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 17)
            .padding(.vertical, 18)

            if expanded {
                Rectangle()
                    .fill(Color.white.opacity(0.18))
                    .frame(height: 0.75)
                    .padding(.horizontal, 17)

                VStack(alignment: .leading, spacing: 9) {
                    if !unlockStore.notice.isEmpty {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 15.5))
                                .foregroundStyle(.orange)
                            Text(unlockStore.notice)
                                .font(.system(size: 15.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.95))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    // Master Enable / Disable switch
                    HStack {
                        Text("用 PIN / 手势登录和解锁")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(.white.opacity(0.95))
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { unlockStore.authdbEnabled },
                            set: { wantOn in
                                if !wantOn {
                                    unlockStore.disableUnlock()
                                } else if unlockStore.pinEnabled || unlockStore.patternEnabled {
                                    editor = .enableAuth
                                    wipe()
                                    localMsg = ""
                                } else {
                                    editor = .pin
                                    wipe()
                                    localMsg = ""
                                }
                            }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.large)
                        .disabled(!unlockStore.authdbKnown || unlockStore.busy)
                    }

                    // Default Unlock Method picker
                    HStack {
                        Text("默认方式")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(.white.opacity(0.92))
                        Spacer()
                        HStack(spacing: 4) {
                            modeChoiceChip("PIN 密码", icon: "circle.grid.3x3.fill",
                                           active: unlockStore.defaultMode == "pin",
                                           enabled: unlockStore.pinEnabled) {
                                unlockStore.updatePrefs(defaultMode: "pin")
                            }
                            modeChoiceChip("九宫格手势", icon: "point.3.connected.trianglepath.dotted",
                                           active: unlockStore.defaultMode == "pattern",
                                           enabled: unlockStore.patternEnabled) {
                                unlockStore.updatePrefs(defaultMode: "pattern")
                            }
                        }
                    }

                    // One-handed bias picker
                    HStack {
                        Text("单手偏置")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(.white.opacity(0.92))
                        Spacer()
                        HStack(spacing: 4) {
                            handChoiceChip("偏左", icon: "arrow.left.to.line", key: "left")
                            handChoiceChip("居中", icon: "align.horizontal.center.fill", key: "center")
                            handChoiceChip("偏右", icon: "arrow.right.to.line", key: "right")
                        }
                    }

                    // Hide pattern trail toggle
                    HStack {
                        Text("手势隐私模式（隐藏连线）")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(.white.opacity(0.92))
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { unlockStore.hidePattern },
                            set: { unlockStore.updatePrefs(hidePattern: $0) }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.large)
                    }

                    // Lockout status indicator if non-zero
                    if unlockStore.failCount > 0 || unlockStore.forceNativePassword {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 15.5))
                                .foregroundStyle(.orange)
                            Text(unlockStore.forceNativePassword
                                 ? "输错太多，PIN 和手势暂停使用。用系统密码登录一次或清零次数即可恢复"
                                 : "已输错 \(unlockStore.failCount) 次")
                                .font(.system(size: 14.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.88))
                            Spacer()
                        }
                    }

                    // Action buttons: Set PIN / Record Pattern / Clear the count
                    HStack(spacing: 6) {
                        actionPill(icon: "circle.grid.3x3.fill",
                                   label: unlockStore.pinStale ? "重设 PIN" : unlockStore.pinEnabled ? "改 PIN" : "设 PIN") {
                            editor = (editor == .pin) ? .none : .pin
                            wipe()
                            localMsg = ""
                        }
                        actionPill(icon: "point.3.connected.trianglepath.dotted",
                                   label: unlockStore.patternStale ? "重录手势" : unlockStore.patternEnabled ? "改手势" : "录手势") {
                            editor = (editor == .pattern) ? .none : .pattern
                            wipe()
                            localMsg = ""
                        }
                        actionPill(icon: "arrow.counterclockwise", label: "清零次数") {
                            editor = (editor == .resetCount) ? .none : .resetCount
                            wipe()
                            localMsg = ""
                        }
                    }

                    // Inline editor drawer
                    if editor != .none {
                        editorDrawer
                    }

                    if !unlockStore.feedbackText.isEmpty && editor == .none {
                        HStack(spacing: 5) {
                            Image(systemName: unlockStore.feedbackIsError ? "xmark.circle.fill" : "checkmark.circle.fill")
                                .font(.system(size: 15.5))
                                .foregroundStyle(unlockStore.feedbackIsError ? .red : .green)
                            Text(unlockStore.feedbackText)
                                .font(.system(size: 14.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.88))
                        }
                    }
                }
                .padding(.horizontal, 17)
                .padding(.vertical, 20)
            }
        }
        .glassEffect(.clear.tint(kUnlockGlassTint), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .onAppear {
            unlockStore.refresh()
        }
        .onChange(of: expanded) {
            if !expanded { editor = .none; wipe() }
        }
    }

    @ViewBuilder
    private var editorDrawer: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(editorTitle)
                .font(.system(size: 15.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))

            SecureField("输入当前 macOS 登录密码校验", text: $macosPassword)
                .textFieldStyle(.plain)
                .font(.system(size: 17))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))

            if editor == .pin {
                SecureField("输入 4–8 位数字 PIN", text: $newPin)
                    .textFieldStyle(.plain)
                    .font(.system(size: 17))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
            }

            if editor == .pattern {
                HStack {
                    Spacer()
                    OPDMiniPatternRecorder(recordedNodes: $recordedPattern)
                    Spacer()
                }
                Text(recordedPattern.count >= 4 ? "已录制 \(recordedPattern.count) 个节点" : "请至少连接 4 个节点")
                    .font(.system(size: 14.5))
                    .foregroundStyle(.white.opacity(0.75))
            }

            if !localMsg.isEmpty {
                Text(localMsg)
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(localErr ? Color.red.opacity(0.95) : Color.green)
            }

            HStack(spacing: 8) {
                Button("取消") {
                    editor = .none
                    wipe()
                }
                .buttonStyle(.plain)
                .font(.system(size: 15.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.82))
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color.white.opacity(0.14), in: Capsule())

                Spacer()

                Button(unlockStore.busy ? "处理中..." : "确认") {
                    commitEditor()
                }
                .buttonStyle(.plain)
                .disabled(unlockStore.busy)
                .font(.system(size: 15.5, weight: .semibold))
                .foregroundStyle(kUnlockBlue)
                .padding(.horizontal, 17)
                .padding(.vertical, 10)
                .background(Color.white, in: Capsule())
            }
        }
        .padding(10)
        .background(Color.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var editorTitle: String {
        switch editor {
        case .pin:          return "设置 / 修改数字 PIN（4–8 位）"
        case .pattern:      return "录制 3×3 九宫格解锁手势"
        case .enableAuth:   return "输入系统密码以启用"
        case .resetCount:   return "输入系统密码，把输错次数清零"
        case .none:         return ""
        }
    }

    private func wipe() {
        macosPassword = ""
        newPin = ""
        recordedPattern = []
    }

    private func commitEditor() {
        localMsg = ""
        localErr = false
        guard !macosPassword.isEmpty else {
            localErr = true; localMsg = "请先输入当前 macOS 登录密码"; return
        }
        let (pw, pin, nodes) = (macosPassword, newPin, recordedPattern)
        let autoEnable = unlockStore.authdbKnown && !unlockStore.authdbEnabled
        let done: (Bool, String) -> Void = { ok, msg in
            if ok { editor = .none }
            else { localErr = true; localMsg = msg }
        }
        switch editor {
        case .pin:
            guard (4...8).contains(pin.count), pin.allSatisfy({ ("0"..."9").contains($0) }) else {
                localErr = true; localMsg = "PIN 需为 4–8 位纯数字"; return
            }
            unlockStore.savePin(pin: pin, password: pw, autoEnable: autoEnable, completion: done)
        case .pattern:
            guard nodes.count >= 4 else {
                localErr = true; localMsg = "手势至少需连接 4 个节点"; return
            }
            unlockStore.savePattern(nodes: nodes, password: pw, autoEnable: autoEnable, completion: done)
        case .enableAuth:
            unlockStore.enableUnlock(password: pw, completion: done)
        case .resetCount:
            unlockStore.resetLockout(password: pw, completion: done)
        case .none:
            break
        }
        wipe()   // sent: right or wrong, it is typed anew the next time
    }

    @ViewBuilder
    private func modeChoiceChip(_ title: String, icon: String, active: Bool, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 13.5, weight: .semibold))
                Text(title).font(.system(size: 14.5, weight: .semibold))
            }
            .foregroundStyle(active ? kUnlockBlue : .white.opacity(enabled ? 0.90 : 0.40))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(active ? Color.white : Color.white.opacity(0.16), in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    @ViewBuilder
    private func handChoiceChip(_ title: String, icon: String, key: String) -> some View {
        let on = (unlockStore.handedness == key)
        Button {
            unlockStore.updatePrefs(handedness: key)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 12.5, weight: .semibold))
                Text(title).font(.system(size: 14, weight: .semibold))
            }
            .foregroundStyle(on ? kUnlockBlue : .white.opacity(0.88))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(on ? Color.white : Color.white.opacity(0.16), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func actionPill(icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 14, weight: .semibold))
                Text(label).font(.system(size: 14.5, weight: .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 11)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(Color.white.opacity(0.16), in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Window contents

@available(macOS 26.0, *)
struct OPDUnlockSettingsPane: View {
    let store: OPDUnlockSettingsStore
    @State private var expanded = true

    var body: some View {
        ScrollView {
            OPDUnlockControlCard(unlockStore: store, expanded: $expanded, onDismissPanel: {})
                .background(Color.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .environment(\.colorScheme, .dark)
                .padding(14)
        }
    }
}
