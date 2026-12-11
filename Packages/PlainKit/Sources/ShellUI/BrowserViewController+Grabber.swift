#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// The phone bar's tabs slot: the grabber inside the pill instead of a Tabs button (owner,
/// 2026-12-11; lead, variant B; docs/decisions.md, "The phone bar's grabber"; docs/state-rules.md
/// §3). It only draws: the bar's swipe up opens the switcher, More's hold the tabs menu, and the
/// page sheet's All Tabs is the tap.
extension BrowserViewController {
    func installGrabber() {
        switcherHint.browser = self
    }

    /// Shows the grabber where the rules draw the tabs slot as one, on a page or Start with the
    /// switcher to go to, and gives More the tabs menu there. The address carries the tab count
    /// for VoiceOver, as the Tabs button's value did.
    func applyGrabber(onPage: Bool) {
        let shows = usesSingleRow && onPage && rules.tabsSlotIsGrabber && rules.tabsSlot == .tabs
        pill.grabber.setWanted(shows && rules.barGrabber == .shown)
        pill.grabber.setPrivate(showsPrivateMode)
        // More's hold: the tabs menu wherever the grabber stands for Tabs (the Tabs button's hold).
        let more = buttonBar.button(.more)
        let wantsMenu = rules.tabsSlotIsGrabber && rules.tabsSlot == .tabs
        if wantsMenu != (more.menu != nil) {
            more.menu = wantsMenu ? tabsMenu() : nil
            more.showsMenuAsPrimaryAction = false
            more.preferredMenuElementOrder = .fixed
        }
    }

    /// The grabber through the bar's collapse (`applyCollapse`): it fades with the capsules over
    /// the collapse's first third (alpha only; the pill's own transform carries it), gone before
    /// the pill is small.
    func applyGrabberCollapse(capsulesAlpha: CGFloat) {
        guard !isEditingAddress else { return }
        pill.grabber.setFade(capsulesAlpha)
    }
}
#endif
