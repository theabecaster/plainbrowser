#if os(iOS)
import os
import PerfSignposts
import UIKit

/// The empty start screen's default-browser offer (the empty-tab card): one sentence and one
/// button in place of the start screen's own, beside Plain's mark, with a close button. The shell
/// hosts it on a regular start screen (`EmptyTabView.Offer`) when `showsEmptyTabCard()` says so;
/// closing it is remembered.
extension DefaultBrowserPrompts {
    public static let cardMessage = String(localized: "Open links from every app in Plain, with blocking on.")
    public static let cardButtonTitle = String(localized: "Set as Default Browser")
    public static let cardButtonID = "defaultBrowserCardButton"
    public static let cardCloseID = "defaultBrowserCardClose"

    /// Opens the system's Default Apps settings, where Plain would be picked as the browser.
    @MainActor
    public static func openSettings() {
        Signposts.signposter.emitEvent(Signposts.defaultBrowserPrompt)
        guard let url = URL(string: UIApplication.openDefaultApplicationsSettingsURLString)
            ?? URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}
#endif
