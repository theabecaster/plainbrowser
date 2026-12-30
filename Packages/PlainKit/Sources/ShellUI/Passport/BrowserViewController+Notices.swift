#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import Messages
import Observation
import PerfSignposts
import UIKit

/// Notices in the shell: at most one quiet toast per open, for the gravest change the person has not seen (a
/// closed account, a removed comment, an answer), when nothing else is up. Never for a hold or a report's
/// outcome, never twice: it shows only once the server, told it is about to show, agrees.
extension BrowserViewController {
    /// The shell's single writer for `SceneCover`: records when another window of Plain's own
    /// (the private lock shield or the update intro) covers or uncovers the browser in `scene`.
    public static func setSceneCover(_ cover: SceneCover.Cover, in scene: ObjectIdentifier, covered: Bool) {
        SceneCover.shared.set(cover, in: scene, covered: covered)
    }

    public static func setSceneCover(_ cover: SceneCover.Cover, in scene: UIWindowScene, covered: Bool) {
        setSceneCover(cover, in: ObjectIdentifier(scene), covered: covered)
    }

    /// Connects this window to the shared Notices center so the page-free funnels can retry a blocked toast
    /// offer in any window.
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

    /// Offers the open's toast. With anything over the page (`isFreeForNoticeToast`) or Plain not in front,
    /// nothing is acknowledged and it waits for the next free moment in this open (or a later one).
    public func offerNoticeToast(_ center: NoticesCenter, requireFresh: Bool = false) async {
        attachNotices(center)
        // Looked at before the server is told and before each claim round: the candidate may take
        // pages to find, and a blocked offer marks `retryOwed` on the center.
        guard let toast = await center.claimToast(
            eligible: { [weak self] in self?.isFreeForNoticeToast ?? false },
            requireFresh: requireFresh
        ) else { return }
        // Something may have come up while the server answered. It already counts the toast as shown, so
        // the toast waits for the next free moment rather than being lost.
        guard isFreeForNoticeToast, center.stillCurrent(toast) else {
            center.hold(toast)
            return
        }
        center.didShow(toast)
        // A closed account stays until it is touched.
        tabsUI.toast.show(Toast(
            toast.message, button: Toast.Button(NoticesCenter.Toast.button),
            stay: toast.kind == .closed ? .untilTouched : .timed(FixedChoices.toastDuration), id: "notice"
        ) { [weak self] in
            // Signed out while it showed: nothing of that account to open.
            guard let self, center.isThisSessions(toast) else { return }
            PassportHost.shared.present(route: .notices, from: self.navigationController ?? self)
        })
        Signposts.signposter.emitEvent(Signposts.noticesToast)
        // Notices or the ban notice drew its entry while it shows (an iPad's sheet leaves the page in view).
        center.onTold = { [weak self] ids in
            if ids.contains(where: { $0.id == toast.id }) { self?.tabsUI.toast.remove("notice") }
        }
        center.onReset = { [weak self] in self?.tabsUI.toast.remove("notice") }
    }

    /// Whether the attached center owes a retry once the page is free (O(1) check for window
    /// dismissal funnels).
    var isNoticeRetryOwed: Bool { tabsUI.noticesCenter?.retryOwed == true }

    /// The browser's one page-free trigger: runs the app's shared offer path once a blocked offer's page is
    /// free again. O(1) and a no-op whenever no retry is owed.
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
            // The AutoFill bar holds the toast's place over the keyboard.
            && autoFillUI.shown == nil
    }
}
#endif
