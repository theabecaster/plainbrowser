#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit

/// The window's side of the private lock (`PrivateLock`, docs/state-rules.md, "Private lock").
final class PrivateLockUIState {
    /// On top of the window while it covers or locks private tabs.
    var shield: PrivateShield?
    /// The scene resigned active (the app switcher, Control Center, a call, the unlock sheet):
    /// private tabs are covered until it is active again.
    var isInactive = false
    var observer: (any NSObjectProtocol)?
}

extension BrowserViewController {
    var privateLock: PrivateLock { session.stores.privateLock }

    /// The window shows private tabs: the switcher's private list while the switcher is up, else
    /// the mode on screen (a private tab, or a split of them).
    var showsPrivateContent: Bool {
        if isShowingGallery, let tabs = tabsUI.galleryTabs { return tabs.isShowingPrivateTabs }
        return showsPrivateMode
    }

    /// The window's private tabs are behind the locked screen: nothing may open the field or the
    /// keyboard over it.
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

    /// The scene is gone: this window shows nothing private any more.
    public func privateSceneDidDisconnect() {
        privateLock.windowClosed(self)
    }

    /// Puts up, changes or takes down the shield for what the window shows now. Called whenever
    /// the mode on screen or the switcher's list changes, and as the scene comes and goes.
    func updatePrivateShield(animated: Bool) {
        let shows = showsPrivateContent
        // Only an active window says what it shows: a window going to the background still
        // shows its private tabs; leaving the app locks them on its own.
        if !privateLockUI.isInactive { privateLock.window(self, showsPrivate: shows) }
        let look: PrivateShield.Look? = if shows, privateLock.isLocked {
            .locked
        } else if shows, privateLockUI.isInactive, FixedChoices.privateCoverInSwitcher {
            .cover
        } else {
            nil
        }
        guard let look else { return removePrivateShield(animated: animated) }
        let shield = privateLockUI.shield ?? makePrivateShield()
        guard let window = view.window else { return }
        if shield.superview !== window || window.subviews.last !== shield {
            shield.frame = window.bounds
            window.addSubview(shield)
        }
        shield.alpha = 1
        let wasLocked = shield.look == .locked
        shield.set(look, biometry: privateLock.biometry)
        shield.setUnlocking(privateLock.isUnlocking)
        if look == .locked {
            // The field and its keyboard never stay up over the locked screen.
            if isEditingAddress { endAddressEditing() }
            view.window?.endEditing(true)
            if !wasLocked { UIAccessibility.post(notification: .screenChanged, argument: shield) }
        }
    }

    private func makePrivateShield() -> PrivateShield {
        let shield = PrivateShield()
        shield.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        shield.onUnlock = { [weak self] in self?.unlockPrivateTabs() }
        shield.onLeave = { [weak self] in self?.leavePrivateFromLock() }
        privateLockUI.shield = shield
        return shield
    }

    private func removePrivateShield(animated: Bool) {
        guard let shield = privateLockUI.shield else { return }
        privateLockUI.shield = nil
        guard animated, shield.window != nil else {
            shield.removeFromSuperview()
            return
        }
        // The private tabs come back where they were: the shield fades, nothing moves.
        shield.isUserInteractionEnabled = false
        Motion.animate(Motion.privateUncover, changes: { shield.alpha = 0 }) {
            shield.removeFromSuperview()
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

    /// The locked screen's Leave Private: the regular tabs, with no unlock. In the switcher its
    /// list turns to the regular tabs; else Leave Private as on any private tab.
    private func leavePrivateFromLock() {
        Signposts.signposter.emitEvent(Signposts.privateLock, "leave")
        if isShowingGallery, let tabs = tabsUI.galleryTabs, tabs.isShowingPrivateTabs, !showsPrivateMode {
            tabs.setShowingPrivateTabs(false)
            tabsUI.gallery?.showList(tick: true)
        } else {
            leavePrivate()
        }
        updatePrivateShield(animated: true)
    }
}
#endif
