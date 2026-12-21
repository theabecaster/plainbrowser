import BrowserCore
import Foundation
import Messages
import Network
import os

// The Messages update intro's own rules (docs/research/messages-update-intro.md §1.2). What the
// Messages engine knows (a session, the account key, a sign-in in this process) reaches them
// through `MessagesUpdateEligibility.probe`: the live Keychain reads by default, and the app adds
// its `MessagesService` once it makes one (`MessagesUpdateProbe.live(service:)`).

/// One Keychain read: there, not there, or unreadable now (locked, an error).
public nonisolated enum MessagesPresence: Sendable, Equatable {
    case present, absent, unavailable

    /// From a read that answers true, false, or nil when it could not read.
    init(_ read: Bool?) {
        switch read {
        case .some(true): self = .present
        case .some(false): self = .absent
        case .none: self = .unavailable
        }
    }
}

/// What the eligibility reads, from the Messages engine. The defaults read nothing (no engine
/// yet: absent) and ask the system for the network path.
public nonisolated struct MessagesUpdateProbe: Sendable {
    /// Session evidence in the Messages `Session` Keychain file: a session token, unbound or
    /// bound, or an enrolled device record. Off the main thread.
    public var session: @Sendable () -> MessagesPresence
    /// The account key, a synchronizable Keychain item (it arrives from another device by iCloud
    /// Keychain, which can lag). Off the main thread.
    public var accountKey: @Sendable () -> MessagesPresence
    /// The engine's main-actor mirror: true the moment any sign-in in this process got a token.
    public var hasSession: @MainActor @Sendable () -> Bool
    /// One answer from the network path: false when offline, or cellular data is off for Plain
    /// without Wi-Fi.
    public var networkSatisfied: @Sendable () async -> Bool

    public init(
        session: @escaping @Sendable () -> MessagesPresence = { .absent },
        accountKey: @escaping @Sendable () -> MessagesPresence = { .absent },
        hasSession: @escaping @MainActor @Sendable () -> Bool = { false },
        networkSatisfied: @escaping @Sendable () async -> Bool = MessagesUpdateProbe.pathSatisfied
    ) {
        self.session = session
        self.accountKey = accountKey
        self.hasSession = hasSession
        self.networkSatisfied = networkSatisfied
    }

    /// The real reads: the Keychain store `MessagesService.live` uses, with no engine (nothing
    /// opened, sent or written), and the app's service for a sign-in in this process.
    public static func live(
        bundle: Bundle = .main, service: @escaping @MainActor @Sendable () -> MessagesService? = { nil }
    ) -> MessagesUpdateProbe {
        let reads = MessagesService.updateIntroReads(bundle: bundle)
        #if DEBUG
        // `-PlainUpdateIntroSignedIn` (Debug, isolated runs only): the session reads as present,
        // as for someone signed in before the update (update-intro.md §2.5), so a UI test reaches
        // Messages' "not needed" and the fall-through to the next intro.
        let arguments = ProcessInfo.processInfo.arguments
        if TestIsolation.mode(for: arguments) != .off, arguments.contains(signedInArgument) {
            return MessagesUpdateProbe(session: { .present }, accountKey: { .present }, hasSession: { true })
        }
        #endif
        return MessagesUpdateProbe(
            session: { MessagesPresence(reads.session()) },
            accountKey: { MessagesPresence(reads.accountKey()) },
            hasSession: { service()?.hasSession ?? false }
        )
    }

    /// Debug, isolated runs only: Messages' check finds a session (`live`).
    public static let signedInArgument = "-PlainUpdateIntroSignedIn"

    /// One `NWPathMonitor`, cancelled after its first answer.
    public static func pathSatisfied() async -> Bool {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            let answered = OSAllocatedUnfairLock(initialState: false)
            monitor.pathUpdateHandler = { path in
                let first = answered.withLock { done in
                    defer { done = true }
                    return !done
                }
                guard first else { return }
                monitor.cancel()
                continuation.resume(returning: path.status == .satisfied)
            }
            monitor.start(queue: DispatchQueue.global(qos: .utility))
        }
    }
}

/// Messages' eligibility (messages-update-intro.md §1.2). Not for someone signed in here or with
/// an account on another device; not now when offline or the Keychain can't be read.
public nonisolated struct MessagesUpdateEligibility: UpdateIntroEligibility {
    /// The live Keychain reads; the app replaces it with `.live(service:)` once it has its
    /// `MessagesService`, so a sign-in in this process counts at once.
    public static var probe: MessagesUpdateProbe {
        get { current.withLock { $0 } }
        set { current.withLock { $0 = newValue } }
    }
    private static let current = OSAllocatedUnfairLock(initialState: MessagesUpdateProbe.live())

    private let override: MessagesUpdateProbe?

    /// - Parameter probe: tests' doubles; nil reads `MessagesUpdateEligibility.probe`.
    public init(probe: MessagesUpdateProbe? = nil) {
        override = probe
    }

    private var reads: MessagesUpdateProbe { override ?? Self.probe }

    /// Everything known before the first frame is already in the mechanism's rule; each sign-in
    /// marks the intro seen, which keeps signed-in people out of it.
    public func mightShow() -> Bool { true }

    public nonisolated func check() async -> UpdateIntroCheck {
        let reads = reads
        let session = reads.session()
        if session == .present { return .notNeeded("session") }
        let key = reads.accountKey()
        if key == .present { return .notNeeded("accountKey") }
        if session == .unavailable || key == .unavailable { return .notNow("keychain") }
        // No request to Plain's server: whether it is up is learned only on a tap.
        guard await reads.networkSatisfied() else { return .notNow("offline") }
        return .show
    }

    /// A sign-in in another window during the splash.
    public func stillDue() -> Bool { !reads.hasSession() }
}
