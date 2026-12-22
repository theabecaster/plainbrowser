#if canImport(UIKit)
import BrowserCore
import DesignSystem
import Foundation
import PerfSignposts
import UIKit
import WebEngine

/// Sign-in (docs/research/sign-in.md). Passwords need nothing from the shell: iOS AutoFill offers
/// them in the keyboard's suggestion bar, on web fields only with the web-browser entitlement
/// (the TestFlight app; Apple granted it 2026-12-02). Passkeys need it too; in a build without it
/// (Plain Dev) a site that asks for one gets one toast that says why.
extension BrowserViewController {
    /// Only a page on screen says it: a background tab's request is not something the user just
    /// tried. The engine asks again on the site's next request until this returns true.
    public func tab(_ tab: Tab, couldNotUsePasskeysOn site: String) -> Bool {
        // Not under a sheet or an alert either: the toast would be hidden behind it.
        let root = navigationController ?? self
        guard !isShowingGallery, root.presentedViewController == nil,
              tab === currentTab || isShownInOtherPane(tab.id) else { return false }
        // The soft refusal bump, with the toast: the sign-in the user just tried did not happen.
        tabsUI.toast.show(Self.passkeysUnavailableMessage, haptic: .nothingThere, duration: FixedChoices.toastInstructionDuration)
        return true
    }

    /// Only in a build without the entitlement (Plain Dev, `WebBrowserEntitlement`): with it,
    /// WebKit handles passkeys for every site and this toast never shows.
    static let passkeysUnavailableMessage = String(localized: "Passkeys aren't available in Plain yet. Use your password.")
}
#endif
