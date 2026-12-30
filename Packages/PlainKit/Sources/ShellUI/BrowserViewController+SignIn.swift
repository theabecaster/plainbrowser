#if canImport(UIKit)
import BrowserCore
import DesignSystem
import Foundation
import PerfSignposts
import UIKit
import WebEngine

/// iOS AutoFill offers passwords in the keyboard's suggestion bar. Passkeys need the web-browser entitlement
/// (`WebBrowserEntitlement`); in a build without it a site that asks for one gets one toast.
extension BrowserViewController {
    /// Only a page on screen says it. The engine asks again on the site's next request until this returns true.
    public func tab(_ tab: Tab, couldNotUsePasskeysOn site: String) -> Bool {
        // Not under a sheet or an alert: the toast would be hidden behind it.
        let root = navigationController ?? self
        guard !isShowingGallery, root.presentedViewController == nil,
              tab === currentTab || isShownInOtherPane(tab.id) else { return false }
        tabsUI.toast.show(Self.passkeysUnavailableMessage, haptic: .nothingThere, duration: FixedChoices.toastInstructionDuration)
        return true
    }

    /// Only in a build without the entitlement: with it, WebKit handles passkeys.
    static let passkeysUnavailableMessage = String(localized: "Passkeys aren't available in Plain yet. Use your password.")
}
#endif
