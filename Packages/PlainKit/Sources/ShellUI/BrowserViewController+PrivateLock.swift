#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import Observation
import PerfSignposts
import UIKit

/// The window's side of the private lock (`PrivateLock`, docs/state-rules.md, "Private lock").
final class PrivateLockUIState: Observable {
    private let observation = ObservationRegistrar()
    /// The shield's own window, above the browser's and any alert or sheet it presents later,
    /// while it covers or locks private tabs. Key while it shows, so keyboard shortcuts never
    /// reach the browser under it.
    var window: UIWindow?
    private var _shield: PrivateShield?
    var shield: PrivateShield? {
        get {
            observation.access(self, keyPath: \.shield)
            return _shield
        }
        set {
            observation.withMutation(of: self, keyPath: \.shield) { _shield = newValue }
        }
    }
    /// The scene resigned active (the app switcher, Control Center, a call, the unlock sheet):
    /// private tabs are covered until it is active again.
    var isInactive = false
    /// The locked screen asked Face ID by itself in this appearance (`askToUnlockOnce`): it
    /// never asks again until the screen goes and comes back (the app leaves and returns, or the
    /// window leaves private and comes back). The unlock sheet's own inactivity is not leaving.
    var askedThisAppearance = false
    /// The scene currently marked covered by this window's private shield, cleared when the shield
    /// window hides (or if the state deallocates).
    var coveredScene: ObjectIdentifier?
    /// Bumped whenever a shield window is created so an earlier fade-out completion never clears a
    /// newer shield's cover.
    var shieldGeneration = 0
    var observer: (any NSObjectProtocol)?

    isolated deinit {
        if let scene = coveredScene {
            BrowserViewController.setSceneCover(.privateShield, in: scene, covered: false)
        }
    }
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
        // Gone before the system's snapshot.
        dropPrivatePictures()
        privateLockUI.isInactive = true
        updatePrivateShield(animated: false)
    }

    /// Ends every picture that may still show private tabs: a page just left (mode crossfade), a
    /// closing page or pane, a tab row or sidebar on its way out. The rule: nothing private is
    /// pictured while the shield is up, so nothing private shows as it fades. What crossfades by
    /// itself (`Motion.crossfade`, `crossfadeMode`) changes without animation under the shield
    /// (`setPrivateChrome`, `leavePrivateFromLock`).
    private func dropPrivatePictures() {
        dropModeCrossfades()
        tabsUI.closeCovers.removeAll()
        dropPanePictures()
        removeLeavingTabLists()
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
        // The return is a new appearance of the locked screen: it may ask once more.
        privateLockUI.askedThisAppearance = false
    }

    /// Puts up, changes or takes down the shield for what the window shows now. Called whenever
    /// the mode on screen or the switcher's list changes, and as the scene comes and goes.
    func updatePrivateShield(animated: Bool) {
        defer { endHidingItemsIfLeft() }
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
        guard let look else {
            privateLockUI.askedThisAppearance = false
            // Private left the screen under the shield: the shield fades over the regular tabs only.
            if !shows, privateLockUI.shield != nil { dropPrivatePictures() }
            return removePrivateShield(animated: animated)
        }
        guard let scene = view.window?.windowScene else { return }
        let isNew = privateLockUI.shield == nil
        let shield = privateLockUI.shield ?? makePrivateShield(in: scene)
        shield.isUserInteractionEnabled = true
        let wasLocked = shield.look == .locked
        let tabCount = session.tabs.entries(private: true).count
        let change = { shield.set(look, biometry: self.privateLock.biometry, tabCount: tabCount) }
        if isNew, animated, look == .locked {
            // Moving to private while locked: the Night is there at once (nothing private may
            // show through), and the disc, the words and the buttons fade in on it. The cover is
            // never animated: it must be up before the snapshot.
            shield.alpha = 1
            change()
            shield.fadeContentsIn()
        } else if animated, !isNew, shield.look != look {
            // The cover turning into the locked screen: the words and buttons fade in around the
            // disc, which stays where it is.
            shield.alpha = 1
            Motion.animate(Motion.privateUncover, changes: change)
        } else {
            shield.alpha = 1
            change()
        }
        shield.setUnlocking(privateLock.isUnlocking)
        if look == .locked {
            // The field and its keyboard never stay up over the locked screen.
            if isEditingAddress { endAddressEditing() }
            view.window?.endEditing(true)
            if privateLockUI.window?.isKeyWindow == false { privateLockUI.window?.makeKey() }
            if !wasLocked { UIAccessibility.post(notification: .screenChanged, argument: shield) }
            askToUnlockOnce()
        }
    }

    /// The locked screen asks Face ID (Touch ID, Optic ID, the passcode) by itself, once per
    /// appearance (`FixedChoices.privateUnlockAsksByItself`): when it is up in this window, the
    /// window is active and in front, and no ask is already up (one window asks at a time). It
    /// waits for the end of this turn, so the screen is drawn and the scene settled before the
    /// system's sheet comes up. A cancel or a failure never asks again by itself: the button is
    /// the retry, and the next ask comes with the next appearance.
    private func askToUnlockOnce() {
        guard FixedChoices.privateUnlockAsksByItself, !privateLockUI.askedThisAppearance, !privateLockUI.isInactive,
              view.window?.windowScene?.activationState == .foregroundActive else { return }
        // Another window's ask counts for this appearance too: its cancel is this one's.
        privateLockUI.askedThisAppearance = true
        guard !privateLock.isUnlocking else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard isPrivateLocked, !privateLockUI.isInactive,
                  view.window?.windowScene?.activationState == .foregroundActive else {
                // Not asked after all: the next time the screen is up and active may ask.
                privateLockUI.askedThisAppearance = false
                return
            }
            guard !privateLock.isUnlocking else { return }
            Signposts.signposter.emitEvent(Signposts.privateLock, "auto ask")
            unlockPrivateTabs()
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
        privateLockUI.shieldGeneration &+= 1
        let sceneID = ObjectIdentifier(scene)
        if let previous = privateLockUI.coveredScene, previous != sceneID {
            Self.setSceneCover(.privateShield, in: previous, covered: false)
        }
        privateLockUI.coveredScene = sceneID
        Self.setSceneCover(.privateShield, in: sceneID, covered: true)
        return shield
    }

    private func removePrivateShield(animated: Bool) {
        guard let shield = privateLockUI.shield, let window = privateLockUI.window else { return }
        let coveredScene = privateLockUI.coveredScene
        let generation = privateLockUI.shieldGeneration
        privateLockUI.shield = nil
        privateLockUI.window = nil
        if window.isKeyWindow { view.window?.makeKey() }
        let clearCover = { [weak self] in
            guard let coveredScene else { return }
            if let self {
                // A newer shield created during the fade-out owns the scene's cover now.
                guard self.privateLockUI.shieldGeneration == generation else { return }
                self.privateLockUI.coveredScene = nil
            }
            Self.setSceneCover(.privateShield, in: coveredScene, covered: false)
        }
        guard animated else {
            window.isHidden = true
            clearCover()
            return
        }
        // The private tabs come back where they were: the shield fades, nothing moves.
        shield.isUserInteractionEnabled = false
        Motion.animate(Motion.privateUncover, changes: { shield.alpha = 0 }, completion: Motion.ensured(within: Motion.privateUncoverDuration) {
            window.isHidden = true
            clearCover()
        })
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
    func leavePrivateFromLock() {
        Signposts.signposter.emitEvent(Signposts.privateLock, "leave")
        if !showsPrivateMode, isShowingGallery, let tabs = tabsUI.galleryTabs, tabs.isShowingPrivateTabs {
            tabs.setShowingPrivateTabs(false)
            // No crossfade under the shield: its picture would show the private cards as the
            // shield fades (`dropPrivatePictures`).
            UIView.performWithoutAnimation { tabsUI.gallery?.showList(tick: true) }
        } else {
            // A private page's sheet (Share, the page sheet) goes first: nothing of it shows as
            // the shield leaves. The switcher's list turns regular too, so the new tab's field
            // can open while the switcher fades.
            let root = navigationController ?? self
            if root.presentedViewController != nil { root.dismiss(animated: false) }
            tabsUI.galleryTabs?.setShowingPrivateTabs(false)
            if isShowingGallery { UIView.performWithoutAnimation { tabsUI.gallery?.showList(tick: false) } }
            leavePrivate()
        }
        updatePrivateShield(animated: true)
    }
}
#endif
