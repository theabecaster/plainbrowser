#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import Messages
import Observation
import PerfSignposts
import UIKit

/// Notices in the shell (docs/research/mod-notices-design.md §4, "The toast"): at most one
/// quiet toast per open, for the gravest change the person has not seen (a closed account, a
/// removed comment, an answer), when nothing else is up. Never for a hold or a report's outcome,
/// never twice: the server is told the toast is about to show, and it shows only once the server
/// agrees. Show opens Notices on the Passport.
extension BrowserViewController {
    /// The shell's single writer for `SceneCover`: records when another window of Plain's own
    /// (the private lock shield or the update intro) covers or uncovers the browser in `scene`.
    public static func setSceneCover(_ cover: SceneCover.Cover, in scene: ObjectIdentifier, covered: Bool) {
        SceneCover.shared.set(cover, in: scene, covered: covered)
    }

    /// Convenience overload for a `UIWindowScene`.
    public static func setSceneCover(_ cover: SceneCover.Cover, in scene: UIWindowScene, covered: Bool) {
        setSceneCover(cover, in: ObjectIdentifier(scene), covered: covered)
    }

    /// Connects this window to the shared Notices center so the page-free funnels can retry a
    /// blocked toast offer in any window (review 132-3).
    public func attachNotices(_ center: NoticesCenter, onPageFree: (() -> Void)? = nil) {
        if let onPageFree { tabsUI.onNoticePageFree = onPageFree }
        if tabsUI.noticeSceneObserver == nil {
            tabsUI.noticeSceneObserver = NotificationCenter.default.addObserver(
                forName: UIScene.didActivateNotification, object: nil, queue: .main
            ) { [weak self] note in
                let sceneID = (note.object as AnyObject?).map(ObjectIdentifier.init)
                MainActor.assumeIsolated {
                    guard let self, let scene = self.viewIfLoaded?.window?.windowScene,
                          sceneID == ObjectIdentifier(scene) else { return }
                    self.noticePageMayBeFree()
                }
            }
        }
        guard tabsUI.noticesCenter !== center else { return }
        tabsUI.noticesCenter = center
        tabsUI.noticeWatch &+= 1
        watchNoticePageFree(tabsUI.noticeWatch)
    }

    /// Offers the open's toast. Nothing is acknowledged unless the toast can show now, in front:
    /// with anything over the page (a sheet, the gallery, Messages, a post, the private lock, the
    /// update intro, the AutoFill bar, the Hide Items bar) or Plain not in front, nothing is spent
    /// and it waits for the next free moment in this open (or a later one).
    public func offerNoticeToast(_ center: NoticesCenter, requireFresh: Bool = false) async {
        attachNotices(center)
        // Looked at before the server is told and before each claim round: the candidate may take
        // pages to find, and a blocked offer marks `retryOwed` on the center.
        guard let toast = await center.claimToast(
            eligible: { [weak self] in self?.isFreeForNoticeToast ?? false },
            requireFresh: requireFresh
        ) else { return }
        // The server's answer took a moment: still in front, still this account's decision.
        // Something came up meanwhile (a sheet, Plain left the front): the server already
        // counts it as shown, so it waits for the next free moment in this open (or a later
        // one) rather than being lost.
        guard isFreeForNoticeToast, center.stillCurrent(toast) else {
            center.hold(toast)
            return
        }
        center.didShow(toast)
        // A closed account stays until it is touched: it is never missed for looking away.
        tabsUI.toast.show(Toast(
            toast.message, button: Toast.Button(NoticesCenter.Toast.button),
            stay: toast.kind == .closed ? .untilTouched : .timed(FixedChoices.toastDuration), id: "notice"
        ) { [weak self] in
            // Signed out while it showed: nothing of that account to open.
            guard let self, center.isThisSessions(toast) else { return }
            PassportHost.shared.present(route: .notices, from: self.navigationController ?? self)
        })
        Signposts.signposter.emitEvent(Signposts.noticesToast)
        // Notices or the ban notice drew its entry while it shows (an iPad's sheet leaves the
        // page in view): the entry is on screen there, so the toast goes.
        center.onTold = { [weak self] ids in
            if ids.contains(where: { $0.id == toast.id }) { self?.tabsUI.toast.remove("notice") }
        }
        // The account's session ended while it shows: its toast goes with it.
        center.onReset = { [weak self] in self?.tabsUI.toast.remove("notice") }
    }

    /// Whether the attached center owes a retry once the page is free (O(1) check for window
    /// dismissal funnels).
    var isNoticeRetryOwed: Bool { tabsUI.noticesCenter?.retryOwed == true }

    /// The one page-free trigger owned by the browser: runs the app's shared offer path once a
    /// blocked offer's page is free again. O(1) and a no-op whenever no retry is owed.
    func noticePageMayBeFree() {
        guard let center = tabsUI.noticesCenter, center.retryOwed, isFreeForNoticeToast else { return }
        tabsUI.onNoticePageFree?()
    }

    /// Watches `center.retryOwed` and, only while a retry is owed, the in-view surfaces and
    /// same-scene cover windows that `isFreeForNoticeToast` reads, re-running
    /// `noticePageMayBeFree()` when any changes.
    private func watchNoticePageFree(_ watch: Int) {
        guard tabsUI.noticeWatch == watch, let center = tabsUI.noticesCenter else { return }
        withObservationTracking {
            guard center.retryOwed else { return }
            _ = isShowingGallery
            _ = messagesUI.surfaceTarget
            _ = isShowingPostViewer
            _ = isPrivateLocked
            _ = autoFillUI.shown
            _ = isShowingHideItemsBar
            _ = SceneCover.shared.isCovered(viewIfLoaded?.window?.windowScene)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.tabsUI.noticeWatch == watch else { return }
                self.noticePageMayBeFree()
                self.watchNoticePageFree(watch)
            }
        }
    }

    /// The page or the start screen is what the person sees, in the scene in front.
    var isFreeForNoticeToast: Bool {
        // The window's root too: a sheet presented by the navigation controller (the Passport on
        // an iPad) is not this controller's own.
        guard let scene = viewIfLoaded?.window?.windowScene, scene.activationState == .foregroundActive,
              !SceneCover.shared.isCovered(scene) else { return false }
        return presentedViewController == nil
            && viewIfLoaded?.window?.rootViewController?.presentedViewController == nil && !isShowingGallery
            && !isMessagesSurfaceOpen && !messagesUI.surfaceTarget && !isShowingPostViewer && !isPrivateLocked && !isShowingHideItemsBar
            // The AutoFill bar holds the toast's place over the keyboard: the notice waits.
            && autoFillUI.shown == nil
    }
}
#endif
