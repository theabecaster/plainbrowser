import BrowserCore
import Foundation
import Messages
import Network
import os

// The Messages update intro's own rules. What the Messages engine knows reaches them through
// `MessagesUpdateEligibility.probe`: the live Keychain reads by default, and the app adds its
// `MessagesService` once it makes one.

/// One Keychain read: there, not there, or unreadable now (locked, an error).
public nonisolated enum MessagesPresence: Sendable, Equatable {
    case present, absent, unavailable

    /// Nil: it could not read.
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
    /// A session token, unbound or bound, or an enrolled device record in the Keychain. Off the main
    /// thread.
    public var session: @Sendable () -> MessagesPresence
    /// The account key, a synchronizable Keychain item: it can arrive late from another device. Off
    /// the main thread.
    public var accountKey: @Sendable () -> MessagesPresence
    /// True the moment any sign-in in this process got a token.
    public var hasSession: @MainActor @Sendable () -> Bool
    /// False when offline, or cellular data is off for Plain without Wi-Fi.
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
        // `-PlainUpdateIntroSignedIn` (Debug, isolated runs only): the session reads as present.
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

/// Not for someone signed in here or with an account on another device; not now when offline or
/// the Keychain can't be read.
public nonisolated struct MessagesUpdateEligibility: UpdateIntroEligibility {
    /// The app replaces it with `.live(service:)` once it has its `MessagesService`, so a sign-in in
    /// this process counts at once.
    public static var probe: MessagesUpdateProbe {
        get { current.withLock { $0 } }
        set { current.withLock { $0 = newValue } }
    }
    private static let current = OSAllocatedUnfairLock(initialState: MessagesUpdateProbe.live())

    private let override: MessagesUpdateProbe?

    public init(probe: MessagesUpdateProbe? = nil) {
        override = probe
    }

    private var reads: MessagesUpdateProbe { override ?? Self.probe }

    /// Nothing to add: each sign-in marks the intro seen, which keeps signed-in people out of it.
    public func mightShow() -> Bool { true }

    public nonisolated func check() async -> UpdateIntroCheck {
        let reads = reads
        let session = reads.session()
        if session == .present { return .notNeeded("session") }
        let key = reads.accountKey()
        if key == .present { return .notNeeded("accountKey") }
        if session == .unavailable || key == .unavailable { return .notNow("keychain") }
        // No request to Plain's server.
        guard await reads.networkSatisfied() else { return .notNow("offline") }
        return .show
    }

    public func stillDue() -> Bool { !reads.hasSession() }
}
