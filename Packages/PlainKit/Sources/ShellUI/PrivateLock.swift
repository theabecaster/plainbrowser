#if canImport(UIKit)
import BrowserCore
import FeatureUI
import Foundation
import PerfSignposts
import UIKit

/// The private tabs' lock, one for the app, as the private tabs are the app's
/// (docs/decisions.md, "Private tabs lock when you leave"). It locks when the app goes to the
/// background and when no window shows private any more (Safari: "when Safari isn't running in
/// the foreground, when you switch away from Private Browsing, and when the device locks"), and
/// only while a private tab has a page and the device has a passcode. Each window draws its own
/// locked screen (`PrivateShield`) from `isLocked` and hears `didChange`.
@MainActor
public final class PrivateLock {
    /// Posted (object: the lock) when `isLocked` changes, and when an ask ends with the lock still closed.
    public static let didChange = Notification.Name("plain.privateLock.didChange")

    public enum Outcome: Sendable { case unlocked, cancelled, failed }

    /// Whether any private tab of the app has a page. Set by `AppStores`.
    var hasPrivatePages: () -> Bool = { false }
    /// Whether a private tab plays audio or video (picture in picture and AirPlay included):
    /// Safari's private windows don't lock then. Set by `AppStores`.
    var privateMediaPlays: () -> Bool = { false }
    /// Asks WebKit what plays now in every private tab (the flags follow page events, which can
    /// lag a pause). Set by `AppStores`.
    var refreshPrivateMedia: () async -> Void = {}
    /// A lock that private media held off: tried again as the app comes back.
    private var heldByMedia = false
    private var locked = false
    /// What the locked screen's button names, read when the lock closes.
    public private(set) var biometry: PrivateLockBiometry = .none
    /// An unlock is asking: a second tap waits for it.
    public private(set) var isUnlocking = false
    /// The windows whose screen shows private tabs while they are active.
    private var showing = Set<ObjectIdentifier>()
    private var observer: (any NSObjectProtocol)?
    private var returnObserver: (any NSObjectProtocol)?

    /// The ask, shared with hidden messages (`DeviceOwner`; its Debug flags are the private
    /// lock's `-PlainPrivateLock` and `-PlainPrivateLockAnswer`).
    var owner: DeviceOwner

    init(owner: DeviceOwner = .shared) {
        self.owner = owner
        observer = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.lock(reason: "left app") }
        }
        // Playback that held the lock has stopped by now: it closes before the first frame back.
        returnObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.retryHeldLock() }
        }
    }

    /// Locked, and still something to hide: the last private page closing ends the lock with it.
    public var isLocked: Bool {
        if locked, !hasPrivatePages() { setLocked(false) }
        return locked
    }

    /// A window's screen shows private tabs, or stopped showing them. The last window to stop
    /// locks them (switching away from private, as Safari), once the change has settled: a step
    /// on the way that only passes through no private screen (closing a private tab clears the
    /// page before the next private tab shows, in the same turn) is not leaving private.
    func window(_ window: AnyObject, showsPrivate: Bool) {
        let id = ObjectIdentifier(window)
        if showsPrivate {
            // Private coming back on screen: a lock media held closes now if nothing plays. Not
            // when it only passed through no private screen in this turn (a private tab closing):
            // the user never left.
            if showing.insert(id).inserted, !leaveCheckScheduled { retryHeldLock() }
        } else if showing.remove(id) != nil, showing.isEmpty, !leaveCheckScheduled {
            leaveCheckScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                leaveCheckScheduled = false
                if showing.isEmpty { lock(reason: "left private") }
            }
        }
    }

    /// A window is about to show private: whether it is locked. A lock media held closes now if nothing
    /// plays any more, before anything private shows.
    func isLockedOnEntering() -> Bool {
        if showing.isEmpty { retryHeldLock() }
        return isLocked
    }

    /// Whether the lock is on for this person, as the last window has just left private: the device
    /// can ask, and nothing private plays. True too when no private page is left to lock.
    var closesOnLeaving: Bool { closes(leaving: nil) }

    /// The same, asked while `window` still shows private and is about to leave it.
    func closes(leaving window: AnyObject?) -> Bool {
        guard showing.subtracting(window.map { [ObjectIdentifier($0)] } ?? []).isEmpty else { return false }
        if FixedChoices.privateLockWaitsForMedia, privateMediaPlays() { return false }
        // One question to the system, at the tap; which biometry there is does not matter here.
        return !owner.lacksPasscode()
    }

    /// A check that the window really left private waits for the end of this turn.
    private var leaveCheckScheduled = false

    /// Private tabs from the last launch are back (`PrivateTabsKeeper`): they come back locked
    /// when the device can lock them (a passcode is set), else open, as Safari's do.
    func lockRestoredTabs() {
        lock(reason: "relaunch")
    }

    /// Bumped by every event that locks: an unlock that was asking before it is stale.
    private var generation = 0

    /// A lock private media held off: tried again now (the app returning, private shown again).
    /// If the flags still say something plays, WebKit is asked, then it is tried once more.
    private func retryHeldLock() {
        guard heldByMedia else { return }
        heldByMedia = false
        lock(reason: "after media")
        guard heldByMedia else { return }
        Task { [weak self] in
            guard let self else { return }
            await refreshPrivateMedia()
            guard heldByMedia else { return }
            heldByMedia = false
            lock(reason: "after media")
        }
    }

    private func lock(reason: StaticString) {
        generation += 1
        guard !locked else { return }
        // Safari: private windows don't lock while they play audio or video. The next return
        // (or leaving again) locks once nothing plays.
        if FixedChoices.privateLockWaitsForMedia, privateMediaPlays(), hasPrivatePages() {
            heldByMedia = true
            Signposts.signposter.emitEvent(Signposts.privateLock, "held by media")
            return
        }
        let (canAuthenticate, biometry) = owner.availability()
        guard PrivateLockRules.locks(hasPrivatePages: hasPrivatePages(), canAuthenticate: canAuthenticate) else { return }
        self.biometry = biometry
        Signposts.signposter.emitEvent(Signposts.privateLock, "\(reason)")
        setLocked(true)
    }

    /// Asks Face ID, Touch ID or Optic ID, falling back to the passcode
    /// (`.deviceOwnerAuthentication`). Unlocks every window. `isWanted`: asked once the answer is yes, and
    /// may wait; private stays locked until it says so, and on a no.
    public func unlock(ifStill isWanted: () async -> Bool = { true }) async -> Outcome {
        guard locked, !isUnlocking else { return locked ? .cancelled : .unlocked }
        isUnlocking = true
        defer {
            isUnlocking = false
            // Another window's locked screen may have turned its button off for this ask.
            if locked { NotificationCenter.default.post(name: Self.didChange, object: self) }
        }
        let asked = generation
        let outcome: Outcome = switch await owner.ask(reason: PrivateLockRules.unlockReason) {
        case .confirmed: .unlocked
        case .cancelled: .cancelled
        case .failed: .failed
        }
        switch outcome {
        case .unlocked: Signposts.signposter.emitEvent(Signposts.privateLock, "unlocked")
        case .cancelled: Signposts.signposter.emitEvent(Signposts.privateLock, "cancelled")
        case .failed: Signposts.signposter.emitEvent(Signposts.privateLock, "failed")
        }
        // The app left, or the last window left private, while the sheet was up: that lock stands.
        guard asked == generation else { return .cancelled }
        guard outcome == .unlocked else { return outcome }
        guard await isWanted(), asked == generation, isLocked else { return .cancelled }
        setLocked(false)
        return .unlocked
    }

    private func setLocked(_ value: Bool) {
        guard locked != value else { return }
        locked = value
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }
}
#endif
