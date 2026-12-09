#if canImport(UIKit)
import FeatureUI
import Messages
import UIKit

/// Notices in the shell (docs/research/mod-notices-design.md §4, "The toast"): at most one
/// quiet toast per open, for the gravest change the person has not seen (a closed account, a
/// removed comment, an answer), when nothing else is up. Never for a hold or a report's outcome,
/// never twice: the server is told the toast is about to show, and it shows only once the server
/// agrees. Show opens Notices on the Passport.
extension BrowserViewController {
    public func offerNoticeToast(_ center: NoticesCenter) {
        // A sheet, the gallery or the Passport up: the toast waits for it to close (as a
        // download's does); acknowledging waits too, so an entry seen meanwhile says nothing.
        showToastWhenFree { [weak self] in
            Task { @MainActor [weak self] in
                guard let toast = await center.claimToast() else { return }
                self?.showToastWhenFree { [weak self] in
                    // Waited under a sheet: still this account's, and still listed.
                    guard center.stillCurrent(toast) else { return }
                    self?.tabsUI.toast.show(toast.message, button: NoticesCenter.Toast.button) {
                        PassportHost.shared.present(route: .notices)
                    }
                }
            }
        }
    }
}
#endif
