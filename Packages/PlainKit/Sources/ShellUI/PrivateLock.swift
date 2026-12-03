#if canImport(UIKit)
import BrowserCore
import Foundation
import LocalAuthentication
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
    /// Posted (object: the lock) when `isLocked` changes.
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
    #if DEBUG
    /// `-PlainPrivateLock faceID|touchID|opticID|none` (test runs): the lock behaves as on a
    /// device with that enrolled and a passcode, and `-PlainPrivateLockAnswer fail|cancel|unlock`
    /// is what the unlocks get, in turn, the last one for every later unlock (`cancel,unlock`: the
    /// first ask is cancelled, the next one unlocks; none given: every unlock unlocks). The
    /// simulator has no passcode.
    private let debugBiometry: PrivateLockBiometry?
    private var debugAnswers: [Outcome]
    #endif
    private var observer: (any NSObjectProtocol)?
    private var returnObserver: (any NSObjectProtocol)?

    init(arguments: [String] = ProcessInfo.processInfo.arguments) {
        #if DEBUG
        func value(after flag: String) -> String? {
            arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        }
        debugBiometry = value(after: "-PlainPrivateLock").flatMap(PrivateLockBiometry.init(rawValue:))
        debugAnswers = (value(after: "-PlainPrivateLockAnswer") ?? "").split(separator: ",").map { answer in
            switch answer {
            case "fail": .failed
            case "cancel": .cancelled
            default: .unlocked
            }
        }
        #endif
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
        let (canAuthenticate, biometry) = Self.authentication(debug: debugBiometryValue)
        guard PrivateLockRules.locks(hasPrivatePages: hasPrivatePages(), canAuthenticate: canAuthenticate) else { return }
        self.biometry = biometry
        Signposts.signposter.emitEvent(Signposts.privateLock, "\(reason)")
        setLocked(true)
    }

    /// Asks Face ID, Touch ID or Optic ID, falling back to the passcode
    /// (`.deviceOwnerAuthentication`). Unlocks every window.
    public func unlock() async -> Outcome {
        guard locked, !isUnlocking else { return locked ? .cancelled : .unlocked }
        isUnlocking = true
        defer { isUnlocking = false }
        let asked = generation
        let outcome: Outcome
        #if DEBUG
        if debugBiometry != nil {
            try? await Task.sleep(for: .milliseconds(150))
            outcome = debugAnswers.first ?? .unlocked
            if debugAnswers.count > 1 { debugAnswers.removeFirst() }
        } else {
            outcome = await Self.evaluate()
        }
        #else
        outcome = await Self.evaluate()
        #endif
        switch outcome {
        case .unlocked: Signposts.signposter.emitEvent(Signposts.privateLock, "unlocked")
        case .cancelled: Signposts.signposter.emitEvent(Signposts.privateLock, "cancelled")
        case .failed: Signposts.signposter.emitEvent(Signposts.privateLock, "failed")
        }
        // The app left, or the last window left private, while the sheet was up: that lock stands.
        guard asked == generation else { return .cancelled }
        if outcome == .unlocked { setLocked(false) }
        return outcome
    }

    private func setLocked(_ value: Bool) {
        guard locked != value else { return }
        locked = value
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    private var debugBiometryValue: PrivateLockBiometry? {
        #if DEBUG
        debugBiometry
        #else
        nil
        #endif
    }

    /// Whether the device can ask at all (a passcode is set), and what it asks with.
    private static func authentication(debug: PrivateLockBiometry?) -> (Bool, PrivateLockBiometry) {
        if let debug { return (true, debug) }
        // A test run never asks for the owner's face or passcode: only `-PlainPrivateLock` locks.
        if TestIsolation.isActive { return (false, .none) }
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return (false, .none) }
        // Enrolled and usable now; else the passcode asks and the button says "Unlock".
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else { return (true, .none) }
        return switch context.biometryType {
        case .faceID: (true, .faceID)
        case .touchID: (true, .touchID)
        case .opticID: (true, .opticID)
        default: (true, .none)
        }
    }

    private static func evaluate() async -> Outcome {
        await withCheckedContinuation { continuation in
            let context = LAContext()
            context.localizedFallbackTitle = nil
            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: PrivateLockRules.unlockReason) { success, error in
                if success {
                    continuation.resume(returning: .unlocked)
                    return
                }
                switch (error as? LAError)?.code {
                case .userCancel, .appCancel, .systemCancel, .userFallback: continuation.resume(returning: .cancelled)
                default: continuation.resume(returning: .failed)
                }
            }
        }
    }
}
#endif
