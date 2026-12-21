#if canImport(UIKit)
import DesignSystem
import UIKit

/// A bar button whose menu reports its opening and its end to `MenuPresence`, so what pops up on
/// its own (the Page Appearance offer) waits while the menu is open instead of showing behind it.
/// The bar's buttons with a menu (Tabs, New Tab, Back, Forward, More; the pill's Reload and Page
/// Appearance) are these, on top as below.
class MenuReportingButton: UIButton {
    /// This button's menu shows or is still shrinking away (until its dismissal has finished).
    private(set) var showsMenu = false

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
        showsMenu = true
        MenuPresence.opened(configuration)
    }

    /// The end counts once the dismissal has finished: until then the menu still holds the keys,
    /// and what waits for it would find it still there.
    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
        guard let animator else {
            showsMenu = false
            return MenuPresence.ended(configuration)
        }
        animator.addCompletion {
            MainActor.assumeIsolated {
                self.showsMenu = false
                MenuPresence.ended(configuration)
            }
        }
    }
}
#endif
