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

    /// Opens the system's Default Apps settings, where Plain would be picked as the browser, and
    /// asks the system again when Plain comes back (`DefaultBrowserStatus`), so the card goes on
    /// its own once Plain is the default.
    @MainActor
    public static func openSettings() {
        Signposts.signposter.emitEvent(Signposts.defaultBrowserPrompt)
        DefaultBrowserStatus.markAskOnReturn()
        guard let url = URL(string: UIApplication.openDefaultApplicationsSettingsURLString)
            ?? URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    /// Asks the system whether Plain is the default when an answer is due and an offer can still
    /// show. Called after the launch and on every return to the foreground; cheap when nothing is
    /// due (a few defaults reads).
    @MainActor
    public static func refreshStatusIfDue() async {
        // `shared` is main-actor; `isDefault(_:)` is nonisolated, so the call itself runs off it.
        let app = UIApplication.shared
        await DefaultBrowserStatus.refreshIfDue(asking: asksSystem()) { DefaultBrowserStatus.systemReading(app) }
    }
}

extension DefaultBrowserStatus {
    /// `UIApplication.isDefault(.webBrowser)`, as a `Reading`. Nonisolated in the SDK: called off
    /// the main thread. It needs the web-browser entitlement, which `asksSystem()` checks first.
    nonisolated static func systemReading(_ app: UIApplication) -> Reading {
        let interval = Signposts.signposter.beginInterval(Signposts.defaultBrowserCheck)
        let reading: Reading
        do {
            reading = try app.isDefault(.webBrowser) ? .isDefault : .notDefault
        } catch let error as UIApplication.CategoryDefaultError where error.code == .rateLimited {
            reading = .rateLimited(retry: error.userInfo[UIApplication.CategoryDefaultError.retryAvailableDateErrorKey] as? Date)
        } catch {
            reading = .unavailable
        }
        Signposts.signposter.endInterval(Signposts.defaultBrowserCheck, interval, "\(String(describing: reading), privacy: .public)")
        return reading
    }
}
#endif
