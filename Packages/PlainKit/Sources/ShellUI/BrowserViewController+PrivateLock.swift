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
            showOrHideBrowserWindow()
        }
    }
    /// The browser's own window. While the shield is up it draws nothing and VoiceOver finds nothing
    /// in it, its sheets included. Only `shield` decides, here and nowhere else.
    weak var browserWindow: UIWindow? {
        willSet { if newValue !== browserWindow { Self.setHidden(false, browserWindow) } }
        didSet { showOrHideBrowserWindow() }
    }

    private func showOrHideBrowserWindow() { Self.setHidden(_shield != nil, browserWindow) }

    /// At once, also inside an animation.
    private static func setHidden(_ isHidden: Bool, _ window: UIWindow?) {
        guard let window, (window.alpha == 0) != isHidden else { return }
        window.accessibilityElementsHidden = isHidden
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        UIView.performWithoutAnimation { window.alpha = isHidden ? 0 : 1 }
        CATransaction.commit()
    }
    /// The scene resigned active (the app switcher, Control Center, a call, the unlock sheet):
    /// private tabs are covered until it is active again.
    var isInactive = false
    /// The locked screen asked Face ID by itself in this appearance (`askToUnlockOnce`): it
    /// never asks again until the screen goes and comes back (the app leaves and returns, or the
    /// window leaves private and comes back). The unlock sheet's own inactivity is not leaving.
    var askedThisAppearance = false
    /// How often the window went to the background or away: what was asked for before is dropped.
    fileprivate var departures = 0
    /// Something waits for the window to be active again, or to leave (`unlocksFirst`).
    fileprivate(set) var returning: CheckedContinuation<Void, Never>?
    /// The scene currently marked covered by this window's private shield, cleared when the shield
    /// window hides (or if the state deallocates).
    var coveredScene: ObjectIdentifier?
    /// Bumped whenever a shield window is created so an earlier fade-out completion never clears a
    /// newer shield's cover.
    var shieldGeneration = 0
    /// On while the last shield counts as leaving (`removePrivateShield`).
    let leaving = MomentHold()
    var observer: (any NSObjectProtocol)?

    isolated deinit {
        Self.setHidden(false, browserWindow)
        if let scene = coveredScene {
            BrowserViewController.setSceneCover(.privateShield, in: scene, covered: false)
        }
    }
}

/// Holds the shield; the status bar reads light on its Coal.
final class PrivateShieldController: UIViewController {
    let shield: PrivateShield
    /// What the shield leaves for, from the start of its fade: the clock is that screen's from then
    /// on. The system picks a clock's color from what is under it, but not again when a window with
    /// a color of its own goes: the clock stayed white on a light page.
    weak var leavesFor: UIViewController? {
        didSet { setNeedsStatusBarAppearanceUpdate() }
    }
    init(shield: PrivateShield) {
        self.shield = shield
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() { view = shield }
    override var preferredStatusBarStyle: UIStatusBarStyle { leavesFor?.preferredStatusBarStyle ?? .lightContent }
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

    /// The private shield is up, or still fading. The rule: under the shield, lists change at once,
    /// whichever way private is left (its button, New Tab from outside, the last page closing).
    var isUnderPrivateShield: Bool { privateLockUI.shield != nil || privateLockUI.leaving.isOn }

    /// Hears the lock open and close in any window.
    func startPrivateLock() {
        privateLockUI.observer = NotificationCenter.default.addObserver(
            forName: PrivateLock.didChange, object: privateLock, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // The lock closed during a change of mode: the change ends now, and the lists' own.
                if self.privateLock.isLocked {
                    if self.modeFillUI.picturesPrivate { self.dropModeCrossfades() }
                    self.endTabListCrossfades()
                }
                self.updatePrivateShield(animated: true)
            }
        }
    }

    /// The tab row and the sidebar change to the new mode's tabs at once.
    func endTabListCrossfades() {
        for list in [duo.strip?.view, duo.sidebar?.view] { list?.layer.endTransitions() }
    }

    /// The scene stops being active: the private tabs are covered now, before the system takes
    /// the app switcher's snapshot.
    public func privateSceneWillResignActive() {
        // Nothing is drawn for a screen that is going, and no one's words are in its snapshot.
        dropInAppNotices()
        tabsUI.gallery?.dropCardsTurn()
        // A mode crossfade's picture may still show a private page just left: gone before the
        // system's snapshot.
        dropModeCrossfades()
        // A leaving page's close cover may show a private page: gone before the system's snapshot.
        // A closing pane's picture too.
        tabsUI.closeCovers.removeAll()
        dropPanePictures()
        // A tab row's or sidebar's too, and a crossfade of any list.
        removeLeavingTabLists()
        view.layer.endTransitions()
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
        endWaitForReturn()
    }

    private func endWaitForReturn() {
        privateLockUI.returning?.resume()
        privateLockUI.returning = nil
    }

    /// The scene went to the background (another window may stay in front) or away for good: it
    /// shows nothing private now; the last window to stop showing private locks it.
    public func privateSceneDidLeave() {
        dropInAppNotices()
        privateLockUI.departures += 1
        endWaitForReturn()
        privateLock.window(self, showsPrivate: false)
        // The return is a new appearance of the locked screen: it may ask once more.
        privateLockUI.askedThisAppearance = false
    }

    /// Private is left under the shield, or its last page closed there: before the shield goes, the
    /// window is what it will show, with nothing on its way. An unlock changes nothing.
    private func settleUnderShield() {
        guard let shield = privateLockUI.shield else { return }
        let isLocked = shield.look == .locked
        guard !showsPrivateContent || (isLocked && !privateLock.hasPrivatePages()) else { return }
        Motion.holdCrossfades(for: Motion.privateShieldLeaving)
        // A sheet over the private page or list (Share, the page sheet, Search Tabs) goes with it.
        if isLocked { closeSheetAtOnce() }
        dropModeCrossfades()
        tabsUI.closeCovers.removeAll()
        dropPanePictures()
        removeLeavingTabLists()
        // At once even if it was on its way out.
        tabsUI.toast.hide(animated: false)
        tabsUI.toast.isHidden = true
        reloadTabLists()
        tabsUI.gallery?.reloadTabs(animated: false)
        view.layer.endTransitions()
    }

    /// Puts up, changes or takes down the shield for what the window shows now. Called whenever
    /// the mode on screen or the switcher's list changes, and as the scene comes and goes.
    func updatePrivateShield(animated: Bool) {
        defer { endHidingItemsIfLeft() }
        inAppNoticeScreenChanged()
        // A full screen over the page takes the browser's view out of its window for a while.
        if let window = viewIfLoaded?.window { privateLockUI.browserWindow = window }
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
            settleUnderShield()
            return removePrivateShield(animated: animated)
        }
        // The last private page closed while the window is inactive: the lock turns into the cover,
        // which later leaves with nothing to settle.
        if look != .locked { settleUnderShield() }
        // No picture of a page moves under it, and the bars take the mode with nothing fading.
        if privateLockUI.shield == nil {
            UIView.performWithoutAnimation {
                dropModeCrossfades()
                finishFramelessMotion()
            }
        }
        guard let scene = privateLockUI.browserWindow?.windowScene else { return }
        let isNew = privateLockUI.shield == nil
        let shield = privateLockUI.shield ?? makePrivateShield(in: scene)
        shield.isUserInteractionEnabled = true
        let wasLocked = shield.look == .locked
        let tabCount = session.tabs.entries(private: true).count
        let change = { shield.set(look, biometry: self.privateLock.biometry, tabCount: tabCount) }
        if isNew, animated, look == .locked {
            // Moving to private while locked: the Coal is there at once (nothing private may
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
            privateLockUI.browserWindow?.endEditing(true)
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
              privateLockUI.browserWindow?.windowScene?.activationState == .foregroundActive else { return }
        // Another window's ask counts for this appearance too: its cancel is this one's.
        privateLockUI.askedThisAppearance = true
        guard !privateLock.isUnlocking else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard isPrivateLocked, !privateLockUI.isInactive,
                  privateLockUI.browserWindow?.windowScene?.activationState == .foregroundActive else {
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

    /// Closes what is presented over the window, off the screen in this turn. A dismissal with no
    /// animation may still take a while, so what holds each sheet is hidden first; UIKit drops it
    /// with the sheet.
    /// `quickTries`: how often it is asked again 0.1 s apart (10 s: longer than any sheet takes to
    /// open, and than the Share sheet's service to end), before every 0.5 s.
    func closeSheetAtOnce(quickTries: Int = 100) {
        let root = navigationController ?? self
        guard let sheet = root.presentedViewController else { return }
        // What is up now, and nothing that opens later.
        let closing = NSHashTable<UIViewController>.weakObjects()
        var next: UIViewController? = sheet
        while let shown = next {
            closing.add(shown)
            next = shown.presentedViewController
        }
        Self.hideSheets(closing)
        root.dismiss(animated: false)
        DispatchQueue.main.async { [weak self, weak sheet] in
            guard let self else { return }
            // Let go of as it closed: gone.
            guard let sheet else { return sheetIsGone() }
            finishClosing(sheet, closing: closing, quickTries: quickTries)
        }
    }

    /// UIKit does not close a sheet that is still opening. A sheet left up would keep the next one
    /// from opening, so it is asked again until it is gone, and stays hidden. A sheet that opened over it since is left alone.
    private func finishClosing(_ sheet: UIViewController, closing: NSHashTable<UIViewController>, quickTries: Int) {
        let root = navigationController ?? self
        guard root.presentedViewController === sheet else { return sheetIsGone() }
        Self.hideSheets(closing)
        var top = sheet
        while let over = top.presentedViewController { top = over }
        if closing.contains(top), !sheet.isBeingPresented, !sheet.isBeingDismissed { root.dismiss(animated: false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + (quickTries > 0 ? 0.1 : 0.5)) { [weak self, weak sheet] in
            guard let self else { return }
            // Let go of as it closed: gone.
            guard let sheet else { return sheetIsGone() }
            finishClosing(sheet, closing: closing, quickTries: max(0, quickTries - 1))
        }
    }

    private static func hideSheets(_ sheets: NSHashTable<UIViewController>) {
        for sheet in sheets.allObjects { sheet.presentationController?.containerView?.isHidden = true }
    }

    private func removePrivateShield(animated: Bool) {
        guard let shield = privateLockUI.shield, let window = privateLockUI.window else { return }
        let coveredScene = privateLockUI.coveredScene
        let generation = privateLockUI.shieldGeneration
        privateLockUI.shield = nil
        privateLockUI.window = nil
        if window.isKeyWindow { privateLockUI.browserWindow?.makeKey() }
        (window.rootViewController as? PrivateShieldController)?.leavesFor = self
        let clearCover = { [weak self] in
            guard let coveredScene else { return }
            if let self {
                // A newer shield created during the fade-out owns the scene's cover now.
                guard self.privateLockUI.shieldGeneration == generation else { return }
                self.privateLockUI.coveredScene = nil
            }
            Self.setSceneCover(.privateShield, in: coveredScene, covered: false)
            // The page is in front again: what frameless waited with may go on.
            self?.checkFrameless()
        }
        // Longer than the fade: the tabs-changed pass comes a turn later, also after a shield that
        // goes at once (not animated, Reduce Motion).
        privateLockUI.leaving.start(for: Motion.privateShieldLeaving)
        Motion.holdCrossfades(for: Motion.privateShieldLeaving)
        guard animated else {
            window.isHidden = true
            clearCover()
            return
        }
        shield.isUserInteractionEnabled = false
        let leave = {
            window.isHidden = true
            clearCover()
        }
        // Reduce Motion: the shield is gone at once, and its clear window stays as long as the fade
        // would take, out of touch. Without it the system had no time to see the page and kept the
        // wrong color for the clock.
        guard !Motion.prefersCrossfade else {
            UIView.performWithoutAnimation { shield.alpha = 0 }
            window.isUserInteractionEnabled = false
            DispatchQueue.main.asyncAfter(deadline: .now() + Motion.privateUncoverDuration) { leave() }
            return
        }
        // The private tabs come back where they were: the shield fades, nothing moves.
        Motion.animate(
            Motion.privateUncover, changes: { shield.alpha = 0 },
            completion: Motion.ensured(within: Motion.privateUncoverDuration) { leave() }
        )
    }

    /// The first line of every way from regular into private: true where private is locked. The system
    /// asks then, over the screen as it is, and `act` runs once, on a yes and with the window active again.
    /// On anything else nothing happens, and `act` is forgotten: a cancel, a failure, the window going to
    /// the background, another screen in the place of the one that asked, the lock closing again. One ask at
    /// a time: a second wish meanwhile is dropped.
    func unlocksFirst(then act: @escaping @MainActor () -> Void) -> Bool {
        guard !showsPrivateContent, privateLock.isLockedOnEntering() else { return false }
        guard !privateLock.isUnlocking else { return true }
        modeFillUI.haptics.prepare(in: view)
        let lock = privateLock
        let departures = privateLockUI.departures, tab = currentTab?.id, switcher = tabsUI.galleryGeneration
        // At once: a second wish in this turn finds the ask up.
        Task.immediate { [weak self] in
            let outcome = await lock.unlock(ifStill: {
                guard let self, await self.isBack(since: departures) else { return false }
                // A switcher on its way out or in since is another screen too.
                return self.currentTab?.id == tab && self.tabsUI.galleryGeneration == switcher
            })
            if outcome == .unlocked { act() }
        }
        return true
    }

    /// Waits until the system's prompt has left the window. False: the window left instead.
    private func isBack(since departures: Int) async -> Bool {
        while privateLockUI.isInactive, departures == privateLockUI.departures {
            await withCheckedContinuation { privateLockUI.returning = $0 }
        }
        return departures == privateLockUI.departures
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
            tabsUI.gallery?.showList(tick: true)
        } else {
            // A private page's sheet (Share, the page sheet) goes first: nothing of it shows as
            // the shield leaves. The switcher's list turns regular too, so the new tab's field
            // can open while the switcher fades.
            closeSheetAtOnce()
            tabsUI.galleryTabs?.setShowingPrivateTabs(false)
            // Under the shield, lists change at once: the switcher fades out on the regular list.
            tabsUI.gallery?.reloadTabs(animated: false)
            leavePrivate()
        }
        updatePrivateShield(animated: true)
    }
}

private extension CALayer {
    /// Ends every crossfade running in the layer and under it.
    func endTransitions() {
        for key in animationKeys() ?? [] where animation(forKey: key) is CATransition { removeAnimation(forKey: key) }
        for layer in sublayers ?? [] { layer.endTransitions() }
    }
}
#endif
