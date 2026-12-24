#if canImport(UIKit)
import UIKit

/// The browser whose window hosts a presenter: a Passport link needs the ticket of the window that
/// presented the Passport, not whichever window is in front (`AppMessages`). Generic over the
/// browser type so the order of the checks is tested on plain view controllers.
public enum PresenterBrowserLookup {
    /// In order: a browser in `presenter`'s window; one in its window's scene; the scene's own
    /// browser (`sceneBrowser`, its scene delegate's); else the first browser up `presenter`'s
    /// parents and presenters, or the first browser a navigation controller there holds.
    @MainActor
    public static func browser<Browser: UIViewController>(
        for presenter: UIViewController?,
        among browsers: [Browser],
        sceneBrowser: (UIWindowScene) -> Browser? = { _ in nil }
    ) -> Browser? {
        guard let presenter else { return nil }
        if let window = presenter.viewIfLoaded?.window {
            if let match = browsers.first(where: { $0.viewIfLoaded?.window === window }) { return match }
            if let scene = window.windowScene {
                if let match = browsers.first(where: { $0.viewIfLoaded?.window?.windowScene === scene }) { return match }
                if let browser = sceneBrowser(scene) { return browser }
            }
        }
        var current: UIViewController? = presenter
        while let controller = current {
            if let browser = controller as? Browser { return browser }
            if let nav = controller as? UINavigationController,
               let browser = nav.viewControllers.lazy.compactMap({ $0 as? Browser }).first {
                return browser
            }
            current = controller.parent ?? controller.presentingViewController
        }
        return nil
    }
}
#endif
