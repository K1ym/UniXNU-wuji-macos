// SPDX-License-Identifier: BSD-2-Clause-Patent
// The submenu 移动网络. What it says and what a choice does is in WujiCellMenu.h.

import AppKit

@MainActor
final class WujiCellMenu: NSObject {
    /// The choice that was not kept. Said in the menu: an alert would take the touches from this app's keyboard until it is answered.
    private var refused: Int32?

    /// Looks once, now that the menu opens. Nothing is added on a kernel without the mobile network.
    func add(to menu: NSMenu) {
        var seen = WujiCellSeen()
        guard WujiCellLook(&seen) else { return }
        let choices = NSMenu()
        choices.autoenablesItems = false
        for choice in Int32(0)..<4 {
            let item = choices.addItem(withTitle: String(cString: WujiCellLabel(choice)), action: #selector(choose), keyEquivalent: "")
            item.target = self
            item.tag = Int(choice)
            item.state = seen.chosen == choice ? .on : .off
            item.isEnabled = WujiCellMay(&seen, choice)
        }
        if let refused {
            choices.addItem(.separator())
            choices.addItem(withTitle: "刚才没能改成“\(String(cString: WujiCellLabel(refused)))”，请再选一次", action: nil, keyEquivalent: "").isEnabled = false
        }
        if WujiCellPending(&seen) {
            choices.addItem(.separator())
            choices.addItem(withTitle: "重启后生效", action: nil, keyEquivalent: "").isEnabled = false
        }
        let title = "移动网络：" + String(cString: WujiCellText(&seen))
        menu.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = choices
        menu.addItem(.separator())
    }

    @objc private func choose(_ sender: NSMenuItem) {
        let error = WujiCellChoose(Int32(sender.tag))
        refused = error == 0 ? nil : Int32(sender.tag)
        if error != 0 { NSLog("wuji-touch: mobile network, choice %ld not kept: %d", sender.tag, error) }
    }
}
