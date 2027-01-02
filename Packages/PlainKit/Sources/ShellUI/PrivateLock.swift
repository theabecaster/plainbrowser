#if canImport(UIKit)
import BrowserCore
import FeatureUI
import Foundation
import PerfSignposts
import UIKit

/// The private tabs' lock, one for the app (docs/decisions.md, "Private tabs lock when you leave"). It locks when the app goes to the
/// background and when no window shows private any more, and only while a private tab has a page and the device has a passcode. Each window
/// draws its own locked screen (`PrivateShield`).
@MainActor
public final class PrivateLock {
    /// When `isLocked` changes, and when an ask ends with the lock still closed.
    public static let didChange = Notification.Name("plain.privateLock.didChange")

    public enum Outcome: Sendable { case unlocked, cancelled, failed }

    /// Set by `AppStores`.
    var hasPrivatePages: () -> Bool = { false }
    /// Picture in picture and AirPlay included: it doesn't lock then. Set by `AppStores`.
    var privateMediaPlays: () -> Bool = { false }
    /// Asks WebKit what plays now: the flags follow page events, which can lag a pause. Set by `AppStores`.
    var refreshPrivateMedia: () async -> Void = {}
    /// Runs before `didChange`, so every window finds what follows the lock in its new state. Set by `AppStores`.
    var lockChanged: (Bool) -> Void = { _ in }
    /// Tried again as the app comes back.
    private var heldByMedia = false
    private var locked = false
    /// Read when the lock closes.
    public private(set) var biometry: PrivateLockBiometry = .none
    /// An unlock is asking: a second tap waits for it.
    public private(set) var isUnlocking = false
    private var showing = Set<ObjectIdentifier>()
    private var observer: (any NSObjectProtocol)?
    private var returnObserver: (any NSObjectProtocol)?

    /// Shared with hidden messages; its Debug flags are `-PlainPrivateLock` and `-PlainPrivateLockAnswer`.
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

    /// The last window to stop showing private locks, once the change has settled: closing a private tab clears the page before the next private tab
    /// shows, in the same turn.
    func window(_ window: AnyObject, showsPrivate: Bool) {
        let id = ObjectIdentifier(window)
        if showsPrivate {
            // A lock media held closes now if nothing plays. Not when private only passed through no private screen in this turn: the user
            // never left.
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

    /// A lock media held closes now, before anything private shows, if nothing plays any more.
    func isLockedOnEntering() -> Bool {
        if showing.isEmpty { retryHeldLock() }
        return isLocked
    }

    /// Asked as the last window has just left private. True too when no private page is left to lock.
    var closesOnLeaving: Bool { closes(leaving: nil) }

    /// Asked while `window` still shows private and is about to leave it.
    func closes(leaving window: AnyObject?) -> Bool {
        guard showing.subtracting(window.map { [ObjectIdentifier($0)] } ?? []).isEmpty else { return false }
        if FixedChoices.privateLockWaitsForMedia, privateMediaPlays() { return false }
        // One question to the system, at the tap.
        return !owner.lacksPasscode()
    }

    /// The check waits for the end of this turn.
    private var leaveCheckScheduled = false

    /// Locked when a passcode is set, else open.
    func lockRestoredTabs() {
        lock(reason: "relaunch")
    }

    private var generation = 0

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
        // The next return (or leaving again) locks once nothing plays.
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

    /// Unlocks every window. `isWanted`: asked once the answer is yes, and may wait; private stays locked until it says so, and on a no.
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
        // Private was left again while the sheet was up: that lock stands.
        guard asked == generation else { return .cancelled }
        guard outcome == .unlocked else { return outcome }
        guard await isWanted(), asked == generation, isLocked else { return .cancelled }
        setLocked(false)
        return .unlocked
    }

    private func setLocked(_ value: Bool) {
        guard locked != value else { return }
        locked = value
        lockChanged(value)
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }
}
#endif
