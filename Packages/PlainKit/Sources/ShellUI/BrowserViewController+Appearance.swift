#if canImport(UIKit)
import BrowserCore
import PerfSignposts
import UIKit
import WebEngine

extension BrowserViewController {
    func applyAppearance() {
        guard let appearance = data.appearance else { return }
        AppAppearance.apply(appearance)
    }

    /// Keeps the pool's web views on this window's colors, so pages off screen are already right when they show.
    func observeAppearance() {
        session.pool.interfaceStyle = traitCollection.userInterfaceStyle
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (controller: BrowserViewController, _) in
            controller.session.pool.interfaceStyle = controller.traitCollection.userInterfaceStyle
        }
    }

    func darkPagesMenuItems(for tab: Tab, shown: Bool) -> [UIMenuElement] {
        guard shown, let menu = pageAppearanceMenu(for: tab, source: "menu") else { return [] }
        menu.accessibilityIdentifier = "menu.pageAppearance"
        return [menu]
    }
}
#endif
