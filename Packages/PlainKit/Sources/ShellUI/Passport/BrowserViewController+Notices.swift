#if canImport(UIKit)
import FeatureUI
import Messages
import PerfSignposts
import UIKit

/// Notices in the shell (docs/research/mod-notices-design.md §4, "The toast"): at most one
/// quiet toast per open, for the gravest change the person has not seen (a closed account, a
/// removed comment, an answer), when nothing else is up. Never for a hold or a report's outcome,
/// never twice: the server is told the toast is about to show, and it shows only once the server
/// agrees. Show opens Notices on the Passport.
extension BrowserViewController {
    /// Offers the open's toast. Nothing is acknowledged unless the toast can show now, in front:
    /// with anything over the page (a sheet, the gallery, Messages, a post, the private lock, the
    /// AutoFill bar) or Plain not in front, nothing is spent and it waits for the next free moment
    /// in this open (or a later one).
    public func offerNoticeToast(_ center: NoticesCenter) {
        tabsUI.noticesCenter = center
        guard isFreeForNoticeToast else { center.offerWasBlocked(); return }
        Task { @MainActor [weak self] in
            // Looked at again just before the server is told: the candidate may take pages to find.
            guard let toast = await center.claimToast(eligible: { [weak self] in self?.isFreeForNoticeToast ?? false }) else { return }
            // The server's answer took a moment: still in front, still this account's decision.
            // Something came up meanwhile (a sheet, Plain left the front): the server already
            // counts it as shown, so it waits for the next free moment in this open (or a later
            // one) rather than being lost.
            guard let self, self.isFreeForNoticeToast, center.stillCurrent(toast) else {
                center.hold(toast)
                return
            }
            self.tabsUI.toast.show(toast.message, button: NoticesCenter.Toast.button) {
                // Signed out while it showed: nothing of that account to open.
                guard center.isThisSessions(toast) else { return }
                PassportHost.shared.present(route: .notices)
            }
            Signposts.signposter.emitEvent(Signposts.noticesToast)
            // Notices or the ban notice drew its entry while it shows (an iPad's sheet leaves the
            // page in view): the entry is on screen there, so the toast goes.
            center.onTold = { [weak self] ids in
                guard let self, ids.contains(where: { $0.id == toast.id }),
                      self.tabsUI.toast.message == toast.message else { return }
                self.tabsUI.toast.hide(animated: true)
            }
            // The account's session ended while it shows: its toast goes with it.
            center.onReset = { [weak self] in
                guard let self, self.tabsUI.toast.message == toast.message else { return }
                self.tabsUI.toast.hide(animated: true)
            }
        }
    }

    /// The page or start screen may be free now (a sheet, the gallery, Messages, a post, the
    /// private lock or the AutoFill bar closed, or the scene became active): offer this open's
    /// toast again if one may still show.
    public func noticeToastPageMayBeFree() {
        guard isFreeForNoticeToast, let center = tabsUI.noticesCenter, center.wantsToastOffer else { return }
        offerNoticeToast(center)
    }

    /// The page or the start screen is what the person sees, in the scene in front.
    var isFreeForNoticeToast: Bool {
        // The window's root too: a sheet presented by the navigation controller (the Passport on
        // an iPad) is not this controller's own.
        view.window?.windowScene?.activationState == .foregroundActive && presentedViewController == nil
            && view.window?.rootViewController?.presentedViewController == nil && !isShowingGallery
            && !messagesUI.isSurfaceShown && !isShowingPostViewer && !isPrivateLocked
            // The AutoFill bar holds the toast's place over the keyboard: the notice waits.
            && autoFillUI.shown == nil
    }
}
#endif
