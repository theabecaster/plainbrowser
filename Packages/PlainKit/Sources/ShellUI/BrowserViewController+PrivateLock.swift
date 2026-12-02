#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit

/// The window's side of the private lock (`PrivateLock`, docs/state-rules.md, "Private lock").
final class PrivateLockUIState {
    /// The shield's own window, above the browser's and any alert or sheet it presents later,
    /// while it covers or locks private tabs. Key while it shows, so keyboard shortcuts never
    /// reach the browser under it.
    var window: UIWindow?
    var shield: PrivateShield?
    /// The scene resigned active (the app switcher, Control Center, a call, the unlock sheet):
    /// private tabs are covered until it is active again.
    var isInactive = false
    var observer: (any NSObjectProtocol)?
}

/// Holds the shield; the status bar reads light on its Night.
private final class PrivateShieldController: UIViewController {
    let shield: PrivateShield
    init(shield: PrivateShield) {
        self.shield = shield
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() { view = shield }
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
}

extension BrowserViewController {
    var privateLock: PrivateLock { session.stores.privateLock }

    /// The window shows private tabs: the mode on screen (a private tab, or a split of them), or
    /// the switcher's private list over a regular screen. A private screen under the switcher's
    /// regular list counts: it shows again the moment the switcher leaves.
    var showsPrivateContent: Bool {
        if showsPrivateMode { return true }
        guard isShowingGallery, let tabs = tabsUI.galleryTabs else { return false }
        return tabs.isShowingPrivateTabs
    }

    /// The window's private tabs are behind the locked screen: nothing may open the field or the
    /// keyboard under it.
    var isPrivateLocked: Bool { privateLockUI.shield?.look == .locked }

    /// Hears the lock open and close in any window.
    func startPrivateLock() {
        privateLockUI.observer = NotificationCenter.default.addObserver(
            forName: PrivateLock.didChange, object: privateLock, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updatePrivateShield(animated: true) }
        }
    }

    /// The scene stops being active: the private tabs are covered now, before the system takes
    /// the app switcher's snapshot.
    public func privateSceneWillResignActive() {
        privateLockUI.isInactive = true
        updatePrivateShield(animated: false)
    }

    /// Back in the foreground: the locked screen replaces the cover if the lock closed meanwhile.
    public func privateSceneWillEnterForeground() {
        updatePrivateShield(animated: false)
    }

    /// Active again: the cover fades out unless the private tabs are locked.
    public func privateSceneDidBecomeActive() {
        privateLockUI.isInactive = false
        updatePrivateShield(animated: true)
    }

    /// The scene went to the background (another window may stay in front) or away for good: it
    /// shows nothing private now; the last window to stop showing private locks it.
    public func privateSceneDidLeave() {
        privateLock.window(self, showsPrivate: false)
    }

    /// Puts up, changes or takes down the shield for what the window shows now. Called whenever
    /// the mode on screen or the switcher's list changes, and as the scene comes and goes.
    func updatePrivateShield(animated: Bool) {
        let shows = showsPrivateContent
        // Only an active window says what it shows: one going to the background says so in
        // `privateSceneDidLeave`; the unlock sheet's own inactivity changes nothing.
        if !privateLockUI.isInactive { privateLock.window(self, showsPrivate: shows) }
        // Locked wins over the cover: an inactive locked window's snapshot is the locked screen.
        let look: PrivateShield.Look? = if shows, privateLock.isLocked {
            .locked
        } else if shows, privateLockUI.isInactive, FixedChoices.privateCoverInSwitcher {
            .cover
        } else {
            nil
        }
        guard let look else { return removePrivateShield(animated: animated) }
        guard let scene = view.window?.windowScene else { return }
        let shield = privateLockUI.shield ?? makePrivateShield(in: scene)
        shield.alpha = 1
        shield.isUserInteractionEnabled = true
        let wasLocked = shield.look == .locked
        shield.set(look, biometry: privateLock.biometry)
        shield.setUnlocking(privateLock.isUnlocking)
        if look == .locked {
            // The field and its keyboard never stay up over the locked screen.
            if isEditingAddress { endAddressEditing() }
            view.window?.endEditing(true)
            if privateLockUI.window?.isKeyWindow == false { privateLockUI.window?.makeKey() }
            if !wasLocked { UIAccessibility.post(notification: .screenChanged, argument: shield) }
        }
    }

    private func makePrivateShield(in scene: UIWindowScene) -> PrivateShield {
        let shield = PrivateShield()
        shield.onUnlock = { [weak self] in self?.unlockPrivateTabs() }
        shield.onLeave = { [weak self] in self?.leavePrivateFromLock() }
        let window = UIWindow(windowScene: scene)
        // Above the browser's alerts and sheets, which live in its own window.
        window.windowLevel = .alert + 1
        window.rootViewController = PrivateShieldController(shield: shield)
        window.isHidden = false
        privateLockUI.window = window
        privateLockUI.shield = shield
        return shield
    }

    private func removePrivateShield(animated: Bool) {
        guard let shield = privateLockUI.shield, let window = privateLockUI.window else { return }
        privateLockUI.shield = nil
        privateLockUI.window = nil
        if window.isKeyWindow { view.window?.makeKey() }
        guard animated else {
            window.isHidden = true
            return
        }
        // The private tabs come back where they were: the shield fades, nothing moves.
        shield.isUserInteractionEnabled = false
        Motion.animate(Motion.privateUncover, changes: { shield.alpha = 0 }) {
            window.isHidden = true
        }
    }

    /// The locked screen's Unlock: Face ID, Touch ID or Optic ID, else the passcode.
    func unlockPrivateTabs() {
        privateLockUI.shield?.setUnlocking(true)
        Task { [weak self] in
            guard let self else { return }
            let outcome = await privateLock.unlock()
            privateLockUI.shield?.setUnlocking(false)
            // A cancel was the user's own choice; a failure says so, softly.
            if outcome == .failed { Haptic.failed.play(in: view) }
        }
    }

    /// The locked screen's Leave Private: the regular tabs, with no unlock. The switcher's
    /// private list over a regular screen turns to the regular list; else Leave Private as on
    /// any private tab (the switcher, if up, gives way to it).
    private func leavePrivateFromLock() {
        Signposts.signposter.emitEvent(Signposts.privateLock, "leave")
        if !showsPrivateMode, isShowingGallery, let tabs = tabsUI.galleryTabs, tabs.isShowingPrivateTabs {
            tabs.setShowingPrivateTabs(false)
            tabsUI.gallery?.showList(tick: true)
        } else {
            // A private page's sheet (Share, the page sheet) goes first: nothing of it shows as
            // the shield leaves. The switcher's list turns regular too, so the new tab's field
            // can open while the switcher fades.
            let root = navigationController ?? self
            if root.presentedViewController != nil { root.dismiss(animated: false) }
            tabsUI.galleryTabs?.setShowingPrivateTabs(false)
            leavePrivate()
        }
        updatePrivateShield(animated: true)
    }
}
#endif
