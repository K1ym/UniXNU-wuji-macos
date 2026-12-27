// SPDX-License-Identifier: BSD-2-Clause-Patent
// Entry point and menu bar: one icon opens and closes the keyboard, the other holds the menu.

import AppKit
import SwiftUI

/// What OPDRotationWindowAdapter reports: which program, which angle, where its window was and went. Upstream's goes to stdout, which nobody keeps here.
func opdKbdPerfLog(_ msg: String) { NSLog("wuji-touch: %@", msg) }

@MainActor
final class WujiTouchDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private let bridge = OPDTouchBridge(open: WujiHidDevice.open)
    private lazy var keyboard = OPDKeyboardController(bridge: bridge, makeEngine: WujiEngine.live, crashGuard: WujiEngine.defaultCrashGuard)
    private var toggleItem: NSStatusItem?
    private var menuItem: NSStatusItem?
    private var isLocked = false
    /// At the login window there is no session: no menu bar, nobody whose settings to keep, and this runs as root. Only the lock screen's keyboard, always there.
    private let atLoginWindow = CommandLine.arguments.contains("--login-window")
    /// A second keyboard for the lock screen, made at the first lock. The everyday one never leaves the desktop, so unlocking restores nothing but the input source.
    private lazy var lockKeyboard: OPDKeyboardController? = makeLockKeyboard()
    private var handover = OPDLockScreen.Handover()
    private var presenceToken: Int32 = -1
    private lazy var unlockStore = OPDUnlockSettingsStore()
    private var unlockWindow: NSWindow?
    private let cellMenu = WujiCellMenu()
    private var autoKeyboard: WujiAutoKeyboard?   // none at the login window
    private let windowAdapter = OPDRotationWindowAdapter()   // not started at the login window

    func applicationDidFinishLaunching(_ notification: Notification) {
        bridge.releaseKeysOnExitSignals()
        bridge.connect()
        if atLoginWindow {
            followUnlockScreen()
            return
        }

        // The item made first sits rightmost.
        let more = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        more.button?.image = NSImage(systemSymbolName: "rectangle.portrait.rotate", accessibilityDescription: "屏幕与键盘选项")
        let menu = NSMenu()
        menu.delegate = self
        more.menu = menu
        menuItem = more

        let toggle = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        toggle.button?.target = self
        toggle.button?.action = #selector(toggleKeyboard)
        toggleItem = toggle

        windowAdapter.start()
        var turning: Int32 = -1
        notify_register_dispatch("org.unixnu.wuji-touch.turning", &turning, .main) { [weak self] _ in   // wuji-curtain, over 0.1 s before the display turns
            MainActor.assumeIsolated { self?.windowAdapter.capturePreRotationSnapshot() }
        }
        keyboard.onVisibilityChanged = { [weak self] _ in self?.updateToggleIcon() }
        keyboard.start()
        updateToggleIcon()
        autoKeyboard = WujiAutoKeyboard(keyboard: keyboard)
        watchLock()
        takeStock()   // also starts autoKeyboard, once this session is certainly unlocked
        #if ENGINE_CHECK
        WujiEngineCheck.listen()
        #endif
    }

    /// The PIN screen has keys of its own. While it is up this keyboard stays away; when it goes, hangs or never comes, the keyboard is back within 3 seconds.
    private func followUnlockScreen() {
        if notify_register_dispatch(OPD_PRESENCE_NAME, &presenceToken, .main, { [weak self] _ in
            MainActor.assumeIsolated { self?.checkUnlockScreen() }
        }) != 0 { presenceToken = -1 }
        // The first look after 2 seconds: the PIN screen starts at the same moment, and the keyboard would flash up over it.
        let timer = Timer(fire: Date(timeIntervalSinceNow: 2), interval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkUnlockScreen(mayShow: true) }
        }
        RunLoop.main.add(timer, forMode: .common)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(loginScreenWoke), name: NSWorkspace.screensDidWakeNotification, object: nil)
    }

    private func checkUnlockScreen(mayShow: Bool = false) {
        guard let lockKeyboard else { return }
        var state: UInt64 = 0
        let up = presenceToken != -1 && notify_get_state(presenceToken, &state) == 0 && OPDPresenceIsFresh(state, UInt64(time(nil)))
        if up {
            guard lockKeyboard.isVisible || lockKeyboard.waitsForScreen else { return }
            lockKeyboard.hide(animated: false)
            NSLog("wuji-touch: PIN screen is up, keyboard put away")
        } else if mayShow && !lockKeyboard.isVisible && !lockKeyboard.waitsForScreen {
            showAtLoginWindow()
        }
    }

    private func showAtLoginWindow() {
        guard let lockKeyboard else { return }
        lockKeyboard.inputSources.useEnglishWhileLocked()
        lockKeyboard.show(animated: false)
        NSLog("wuji-touch: login window, keyboard shown: %d", lockKeyboard.isVisible ? 1 : 0)
    }

    /// With the display asleep there may have been no screen to lay the keyboard out on.
    @objc private func loginScreenWoke() {
        if let lockKeyboard, lockKeyboard.isVisible || lockKeyboard.waitsForScreen { showAtLoginWindow() }
    }

    private func watchLock() {
        let center = DistributedNotificationCenter.default()
        for (name, action) in [("com.apple.screenIsLocked", #selector(screenLocked)), ("com.apple.screenIsUnlocked", #selector(unlockReported))] {
            center.addObserver(self, selector: action, name: Notification.Name(name), object: nil, suspensionBehavior: .deliverImmediately)
        }
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(takeStock), name: NSWorkspace.screensDidWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(sessionLeft), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        workspace.addObserver(self, selector: #selector(takeStock), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        if OPDLockScreen.isLocked() { screenLocked() }
    }

    private func makeLockKeyboard() -> OPDKeyboardController? {
        // The login window lets ordinary windows of this level through; only the lock screen needs a space of its own.
        let place: (@MainActor (NSWindow) -> Void)? = atLoginWindow ? { _ in } : OPDLockScreen.makeWindowPlacer()
        guard let place else { return nil }
        let made = OPDKeyboardController(bridge: bridge, placeOnLockScreen: place)
        made.onLockScreenDismiss = { [weak self] in
            if OPDLockScreen.sight() == .unlocked { self?.screenUnlocked() }   // the unlock notification got lost
        }
        made.start()
        return made
    }

    /// Safe to repeat while locked. In the background the lock is only noted: a keyboard shown there would come up over the login window.
    @objc private func screenLocked() {
        isLocked = true
        autoKeyboard?.isUnlocked = false
        keyboard.releaseKeys()
        keyboard.dismissPopover()
        keyboard.nine.locked()
        clearUnlockWindow()
        switch OPDLockScreen.sight() {
        case .away: return
        case .unknown: return takeStock()   // the keyboard comes once it is certain that this session has the display
        case .locked, .unlocked: break
        }
        if !keyboard.nine.wantsNine { keyboard.inputSources.useEnglishWhileLocked() }
        lockKeyboard?.themeMode = keyboard.themeMode
        lockKeyboard?.show(animated: false)
        NSLog("wuji-touch: locked, keyboard shown: %d", lockKeyboard?.isVisible == true ? 1 : 0)
        goToUnlockScreen()
    }

    /// The PIN screen belongs to the login window, not to the lock screen. If anything here fails we stay where we are, on the lock screen with the keyboard.
    private func goToUnlockScreen() {
        guard !handover.done else { return }
        Task.detached(priority: .userInitiated) {
            let status = OPDUnlockDaemonClient.send(["cmd": "status"])
            let on = status?["authdbEnabled"] as? Bool ?? false
            await MainActor.run {
                guard self.handover.begin(pinScreenOn: on, locked: self.isLocked && OPDLockScreen.isLocked(), onConsole: OPDLockScreen.isOnConsole()) else { return }
                NSLog("wuji-touch: over to the PIN screen: %d", OPDUnlockDaemonClient.switchToLoginWindow() ? 1 : 0)
            }
        }
    }

    /// Only now is the lock screen certainly out of sight.
    @objc private func sessionLeft() {
        autoKeyboard?.isUnlocked = false
        keyboard.releaseKeys()
        lockKeyboard?.hide(animated: false)
        NSLog("wuji-touch: session in the background")
    }

    @objc private func unlockReported() { settle(tries: 25, unlocking: true) }

    private func screenUnlocked() {
        autoKeyboard?.isUnlocked = true
        guard isLocked else { return }
        isLocked = false
        handover.unlocked()
        lockKeyboard?.hide(animated: false)
        keyboard.nine.unlocked()
        keyboard.inputSources.restoreAfterLock()
        NSLog("wuji-touch: unlocked")
    }

    /// With the display asleep there may have been no screen to lay the keyboard out on; and a notification may have been lost.
    /// Also when the session comes back: usually unlocked, and if not, the lock screen needs its keyboard and must not be left a second time.
    @objc private func takeStock() { settle(tries: 25) }

    /// Away or unknown changes nothing: the keyboard stays hidden, the lock counts on. The session may take a moment to know that
    /// it is coming back, or, when `unlocking`, that it is no longer locked.
    private func settle(tries: Int, unlocking: Bool = false) {
        let sight = OPDLockScreen.sight()
        if sight == .unlocked { return screenUnlocked() }
        autoKeyboard?.isUnlocked = false   // until it is certain again
        if sight == .locked && !(unlocking && tries > 1) { return screenLocked() }
        guard tries > 1 else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            self?.settle(tries: tries - 1, unlocking: unlocking)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        windowAdapter.stop()
        if atLoginWindow { bridge.releaseBeforeExit() }
        else { keyboard.nine.shutdown { keyboard.releaseKeys(); bridge.releaseBeforeExit() } }
    }

    private func updateToggleIcon() {
        let visible = keyboard.isVisible
        toggleItem?.button?.image = NSImage(
            systemSymbolName: visible ? "keyboard.chevron.compact.down" : "keyboard",
            accessibilityDescription: visible ? "收起键盘" : "显示键盘"
        )
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if !bridge.connect() {
            menu.addItem(withTitle: "虚拟键盘创建失败，按键不会生效", action: nil, keyEquivalent: "")
            menu.addItem(.separator())
        }
        cellMenu.add(to: menu)
        add("旋转屏幕", #selector(rotate), to: menu)
        add("锁屏解锁…", #selector(openUnlockSettings), to: menu)
        menu.addItem(.separator())
        autoKeyboard?.add(to: menu)
        if let reason = keyboard.nine.menuStatus { menu.addItem(withTitle: "九宫格：\(reason)", action: nil, keyEquivalent: "") }
        if keyboard.inputSources.lacksKey { add("地球键换中文可能不生效：请在“键盘快捷键 → 输入法”里打开“下一个输入法”…", #selector(openShortcutSettings), to: menu) }
        add("快捷键面板…", #selector(openDeck), to: menu)
        add("显示悬浮键盘按钮", #selector(toggleCapsule), to: menu).state = keyboard.showEdgeCapsule ? .on : .off
        if WujiKeyTap.tap != nil { add("按键震动", #selector(toggleKeyTap), to: menu).state = WujiKeyTap.isOn ? .on : .off }
        for theme in OPDKeyboardThemeMode.allCases {
            let item = add("键盘外观：\(theme.label)", #selector(chooseTheme), to: menu)
            item.tag = theme.rawValue
            item.state = keyboard.themeMode == theme ? .on : .off
        }
    }

    @discardableResult
    private func add(_ title: String, _ action: Selector, to menu: NSMenu) -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    /// At the top of the screen, down to the keyboard, which it opens: there are passwords to type.
    @objc private func openUnlockSettings() {
        if unlockWindow == nil { unlockWindow = makeUnlockWindow() }
        guard let window = unlockWindow else { return }
        keyboard.show()
        if let screen = NSScreen.main {
            let area = screen.visibleFrame
            let keys = OPDKeyboardController.panelFrame(mode: .docked, screen: screen.frame, visible: area)
            let size = NSSize(width: min(520, area.width - 24), height: min(620, area.maxY - keys.maxY - 16))
            window.setFrame(NSRect(x: area.midX - size.width / 2, y: area.maxY - size.height - 4, width: size.width, height: size.height), display: true)
        }
        unlockStore.refresh()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func makeUnlockWindow() -> NSWindow {
        let made = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        made.title = "锁屏解锁"
        made.isReleasedWhenClosed = false
        made.delegate = self
        made.contentView = NSHostingView(rootView: OPDUnlockSettingsPane(store: unlockStore))
        return made
    }

    /// A new view in the place of the old one: with that goes what was typed or drawn in it.
    private func clearUnlockWindow() {
        unlockWindow?.contentView = NSHostingView(rootView: OPDUnlockSettingsPane(store: unlockStore))
    }

    func windowWillClose(_ notification: Notification) { clearUnlockWindow() }

    /// Keyboard, Keyboard Shortcuts, Input Sources.
    @objc private func openShortcutSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") { NSWorkspace.shared.open(url) }
    }

    @objc private func toggleKeyboard() { keyboard.toggle() }

    /// 「…」 of the 26 keys, which the nine keys have no room for. What it sends goes out through the keyboard.
    @objc private func openDeck() {
        if !keyboard.isVisible { keyboard.show() }
        guard let button = menuItem?.button, let window = button.window else { return }
        keyboard.keyboardViewDidRequestComboDeck(anchorRectInScreen: window.convertToScreen(button.convert(button.bounds, to: nil)))
    }
    @objc private func toggleCapsule() { keyboard.showEdgeCapsule.toggle() }
    @objc private func toggleKeyTap() { WujiKeyTap.isOn.toggle() }

    @objc private func chooseTheme(_ sender: NSMenuItem) {
        keyboard.themeMode = OPDKeyboardThemeMode(rawValue: sender.tag) ?? .system
    }

    @objc private func rotate() {
        keyboard.releaseKeys()   // before the turn; the screen change notification then lays the keys out again
        windowAdapter.capturePreRotationSnapshot()   // right before the turn, as upstream does
        if !WujiRotation.turnInnerDisplay() { NSLog("wuji-touch: this display cannot be turned") }
    }
}

@main
struct WujiTouchMain {
    @MainActor
    static func main() {
        WujiGraphics.startOverIfNone()
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = WujiTouchDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
