#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// The phone bar's tabs slot: the grabber inside the pill instead of a Tabs button (docs/decisions.md, "The
/// phone bar's grabber"). It only draws: the bar's swipe up opens the switcher.
extension BrowserViewController {
    func installGrabber() {
        switcherHint.browser = self
    }

    /// The address carries the tab count for VoiceOver.
    func applyGrabber(onPage: Bool) {
        let shows = usesSingleRow && onPage && rules.tabsSlotIsGrabber && rules.tabsSlot == .tabs
        pill.grabber.setWanted(shows && rules.barGrabber == .shown)
        pill.grabber.setPrivate(showsPrivateMode)
        applyMoreMenu(refresh: false)
    }

    /// Worked out from the rules when it is applied, so a held refresh never brings back a menu the bar has since
    /// taken away.
    func applyMoreMenu(refresh: Bool) {
        let more = buttonBar.button(.more)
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

    /// Fades over the first third, gone before the pill is small.
    func applyGrabberCollapse(capsulesAlpha: CGFloat) {
        guard !isEditingAddress else { return }
        pill.grabber.setFade(capsulesAlpha)
    }
}
#endif
