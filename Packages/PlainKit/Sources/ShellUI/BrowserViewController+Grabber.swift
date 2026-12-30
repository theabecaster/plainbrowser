#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// The phone bar's tabs slot: the grabber inside the pill instead of a Tabs button
/// (docs/decisions.md, "The phone bar's grabber"). It only draws: the bar's swipe up opens the
/// switcher, More's hold is the tabs menu, and the page sheet's All Tabs is the tap.
extension BrowserViewController {
    func installGrabber() {
        switcherHint.browser = self
    }

    /// Shows the grabber where the rules draw the tabs slot as one, and gives More the tabs menu
    /// there. The address carries the tab count for VoiceOver.
    func applyGrabber(onPage: Bool) {
        let shows = usesSingleRow && onPage && rules.tabsSlotIsGrabber && rules.tabsSlot == .tabs
        pill.grabber.setWanted(shows && rules.barGrabber == .shown)
        pill.grabber.setPrivate(showsPrivateMode)
        applyMoreMenu(refresh: false)
    }

    /// More's hold is the tabs menu wherever the grabber stands for Tabs. One key for both its
    /// writers (the grabber and a tabs refresh), worked out from the rules when it is applied, so
    /// a held refresh never brings back a menu the bar has since taken away.
    func applyMoreMenu(refresh: Bool) {
        let more = buttonBar.button(.more)
        // With no tabs too: New Tab is the menu's first item.
        let wanted = rules.tabsSlotIsGrabber
        guard refresh || wanted != (more.menu != nil) || barGate.isHeld else { return }
        barGate.apply(.buttonMenu(.more)) { [weak self] in
            guard let self else { return }
            let wantsMenu = self.rules.tabsSlotIsGrabber
            guard refresh || wantsMenu != (more.menu != nil) else { return }
            more.menu = wantsMenu ? self.tabsMenu() : nil
            more.showsMenuAsPrimaryAction = false
            more.preferredMenuElementOrder = .fixed
        }
    }

    /// The grabber through the bar's collapse: it fades with the capsules over the first third,
    /// gone before the pill is small. Alpha only; the pill's own transform carries it.
    func applyGrabberCollapse(capsulesAlpha: CGFloat) {
        guard !isEditingAddress else { return }
        pill.grabber.setFade(capsulesAlpha)
    }
}
#endif
