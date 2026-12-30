#if canImport(UIKit)
import DesignSystem
import UIKit

/// Reports its menu's opening and end to `MenuPresence`, so what pops up on its own waits instead of showing behind the menu.
class MenuReportingButton: UIButton {
    /// Until the menu's dismissal has finished.
    private(set) var showsMenu = false

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
        showsMenu = true
        MenuPresence.opened(configuration)
    }

    /// The end counts once the dismissal has finished: until then the menu still holds the keys.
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
