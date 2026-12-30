#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import Messages
import Observation
import PerfSignposts
import UIKit

/// Notices in the shell: at most one quiet toast per open, for the gravest change the person has not seen, when nothing else is up. Never
/// for a hold or a report's outcome, never twice: it shows only once the server, told it is about to show, agrees.
extension BrowserViewController {
    /// The shell's single writer for `SceneCover`: another window of Plain's own (the private lock shield, the update intro) covers the browser.
    public static func setSceneCover(_ cover: SceneCover.Cover, in scene: ObjectIdentifier, covered: Bool) {
        SceneCover.shared.set(cover, in: scene, covered: covered)
    }

    public static func setSceneCover(_ cover: SceneCover.Cover, in scene: UIWindowScene, covered: Bool) {
        setSceneCover(cover, in: ObjectIdentifier(scene), covered: covered)
    }

    /// So the page-free funnels can retry a blocked toast offer in any window.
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

    /// With anything over the page or Plain not in front, nothing is acknowledged and the toast waits for the next free moment.
    public func offerNoticeToast(_ center: NoticesCenter, requireFresh: Bool = false) async {
        attachNotices(center)
        // Looked at before each claim round: the candidate may take pages to find, and a blocked offer marks `retryOwed`.
        guard let toast = await center.claimToast(
            eligible: { [weak self] in self?.isFreeForNoticeToast ?? false },
            requireFresh: requireFresh
        ) else { return }
        // Something may have come up while the server answered: the toast waits for the next free moment rather than being lost.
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
            // Signed out while it showed.
            guard let self, center.isThisSessions(toast) else { return }
            PassportHost.shared.present(route: .notices, from: self.navigationController ?? self)
        })
        Signposts.signposter.emitEvent(Signposts.noticesToast)
        // Notices or the ban notice drew its entry while it shows.
        center.onTold = { [weak self] ids in
            if ids.contains(where: { $0.id == toast.id }) { self?.tabsUI.toast.remove("notice") }
        }
        center.onReset = { [weak self] in self?.tabsUI.toast.remove("notice") }
    }

    /// O(1), for window dismissal funnels.
    var isNoticeRetryOwed: Bool { tabsUI.noticesCenter?.retryOwed == true }

    /// The browser's one page-free trigger: runs the shared offer path once a blocked offer's page is free again. A no-op unless a retry is owed.
    func noticePageMayBeFree() {
        guard let center = tabsUI.noticesCenter, center.retryOwed, isFreeForNoticeToast else { return }
        tabsUI.onNoticePageFree?()
    }

    /// Only while a retry is owed: observes what `isFreeForNoticeToast` reads.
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

    /// In the scene in front.
    var isFreeForNoticeToast: Bool {
        // The window's root too: a sheet the navigation controller presents is not this controller's own.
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
