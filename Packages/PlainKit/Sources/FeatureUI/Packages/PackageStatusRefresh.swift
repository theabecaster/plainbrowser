import BrowserCore
import Foundation
import PerfSignposts
import Storage

// A saved package's live status (docs/messages-api.md §16b): who asks the server, and the pass
// that asks it. The pass is plain async work on a store and a source, run off the main thread by
// `PackagesModel` and by the app's background refresh alike.

/// Why a status ask failed as a whole.
public nonisolated enum PackageStatusSourceError: Error, Hashable, Sendable {
    /// No Messages session on this device: the list offers a quiet sign-in.
    case signedOut
    /// Over the account's limit (429): nothing is asked before `retryAfter`.
    case rateLimited(retryAfter: TimeInterval)
    /// No answer (offline, no Messages yet): the next open tries again.
    case unavailable
}

/// Where statuses come from: Plain's server through Messages' session (set by the shell), or the
/// design fixtures' made-up answers.
public nonisolated protocol PackageStatusSource: Sendable {
    /// One request of at most `FixedChoices.packageStatusBatch` codes. Throws
    /// `PackageStatusSourceError`.
    func status(_ requests: [PackageStatusRequest]) async throws -> [PackageStatusAnswer]
    /// The server stops tracking `keys`; true once it took them.
    func forget(_ keys: [String]) async -> Bool
}

/// One pass: ask about every due package, keep the answers, mark delivered ones received, and
/// send the forgets owed.
public nonisolated enum PackageStatusRefresh {
    public nonisolated struct Outcome: Hashable, Sendable {
        /// The source said there is no session.
        public var signedOut = false
        /// A request was answered (so there is a session).
        public var answered = false
        /// Something was written: the list should be read again.
        public var changed = false
        /// Keys whose answer said delivered and which were marked received now.
        public var delivered: [String] = []

        public init() {}
    }

    public static func run(store: any PackagesStoring, source: any PackageStatusSource, now: Date = Date()) async -> Outcome {
        var outcome = Outcome()
        guard let packages = try? await store.packages(limit: FixedChoices.packagesLimit),
              let records = try? await store.packageStatuses()
        else { return outcome }
        let due = PackageStatusPolicy.due(
            packages.map { .init(key: $0.key, carrier: $0.carrier.rawValue, isReceived: $0.isReceived) }, records: records, now: now
        )
        var statuses: [PackageStatus] = []
        var failures: [PackageStatusFailure] = []
        let batches = PackageStatusPolicy.batches(due)
        asking: for (index, batch) in batches.enumerated() {
            do {
                let interval = Signposts.signposter.beginInterval(Signposts.packageStatus)
                defer { Signposts.signposter.endInterval(Signposts.packageStatus, interval) }
                let answers = try await source.status(batch.map { PackageStatusRequest(code: $0.key, carrier: $0.carrier) })
                outcome.answered = true
                for answer in answers {
                    switch answer {
                    case .status(let status):
                        statuses.append(status)
                    case .failure(let key, let reason, let retryAfter):
                        let count = (records[key]?.failures ?? 0) + 1
                        let wait = PackageStatusPolicy.backoff(failures: count, retryAfter: retryAfter, doubling: reason == .unavailable)
                        failures.append(PackageStatusFailure(key: key, failures: count, retryAfter: now.addingTimeInterval(wait)))
                    }
                }
            } catch PackageStatusSourceError.signedOut {
                outcome.signedOut = true
                break asking
            } catch PackageStatusSourceError.rateLimited(let retryAfter) {
                // The whole account waits: every key not asked yet waits with it.
                for package in batches[index...].joined() {
                    let count = (records[package.key]?.failures ?? 0) + 1
                    let wait = PackageStatusPolicy.backoff(failures: count, retryAfter: retryAfter, doubling: false)
                    failures.append(PackageStatusFailure(key: package.key, failures: count, retryAfter: now.addingTimeInterval(wait)))
                }
                break asking
            } catch {
                // No answer: nothing is known, nothing is kept; the next open asks again.
                break asking
            }
        }
        if !statuses.isEmpty, (try? await store.savePackageStatuses(statuses)) != nil { outcome.changed = true }
        if !failures.isEmpty, (try? await store.recordPackageStatusFailures(failures)) != nil { outcome.changed = true }
        // Delivered: the package is received (which owes the server its forget).
        let open = Dictionary(packages.filter { !$0.isReceived }.map { ($0.key, $0.id) }, uniquingKeysWith: { first, _ in first })
        for status in statuses where status.state == .delivered {
            guard let id = open[status.key], (try? await store.setPackageReceived(id: id, at: now)) != nil else { continue }
            outcome.delivered.append(status.key)
            outcome.changed = true
        }
        if await flushForgets(store: store, source: source) { outcome.changed = true }
        return outcome
    }

    /// Sends the forgets owed, a batch at a time; one that fails stays owed for the next pass.
    /// True when any was sent.
    /// The owed forgets live in the database, so they survive a relaunch; a failed send (no
    /// answer, or the server's 503 when a stop isn't confirmed) waits, doubling from
    /// `packageStatusFirstBackoff` to `packageStatusMaxBackoff`, before the same codes go again.
    @discardableResult
    public static func flushForgets(store: any PackagesStoring, source: any PackageStatusSource, now: Date = Date()) async -> Bool {
        guard await ForgetBackoff.shared.mayTry(at: now) else { return false }
        guard let owed = try? await store.packageForgetsOwed(), !owed.isEmpty else { return false }
        var sent = false
        for batch in PackageStatusPolicy.batches(owed, size: FixedChoices.packageStatusForgetBatch) {
            guard await source.forget(batch) else {
                await ForgetBackoff.shared.failed(at: now)
                return sent
            }
            try? await store.packageForgetsSent(batch)
            sent = true
        }
        await ForgetBackoff.shared.succeeded()
        return sent
    }
}

/// When the next forget may go after a failed one (memory only: a relaunch tries at once).
actor ForgetBackoff {
    static let shared = ForgetBackoff()
    private var wait: TimeInterval = 0
    private var notBefore = Date.distantPast

    func mayTry(at now: Date) -> Bool { now >= notBefore }

    func failed(at now: Date) {
        wait = wait == 0 ? FixedChoices.packageStatusFirstBackoff : min(wait * 2, FixedChoices.packageStatusMaxBackoff)
        notBefore = now.addingTimeInterval(wait)
    }

    func succeeded() {
        wait = 0
        notBefore = .distantPast
    }
}

#if DEBUG
/// The design fixtures' statuses (`-PlainMessagesDesign`, captures and UI tests): the dev server's
/// last-character rule, computed here, with the `packages` scenario's codes placed so the list
/// shows every state.
public nonisolated struct PackageStatusFakeSource: PackageStatusSource {
    /// The `packages` scenario's codes (`MessagesFixtureModel.buildPackages`), each in its own state.
    public static let scenarioStates: [String: PackageStatus.State] = [
        "1Z999AA10123456784": .outForDelivery,
        "RB123456785US": .inTransit,
        "TBA123456789012": .exception,
        "PQ4F6P0703673180128001A": .pending,
    ]

    public let signedOut: Bool

    public init(signedOut: Bool = false) {
        self.signedOut = signedOut
    }

    public func status(_ requests: [PackageStatusRequest]) async throws -> [PackageStatusAnswer] {
        if signedOut { throw PackageStatusSourceError.signedOut }
        let now = Date()
        return requests.map { request in
            let name = request.carrier.map { PackageCarrier(rawValue: $0).name }
            return .status(PackageStatusFake.status(for: request.code, carrierName: name, state: Self.scenarioStates[request.code], now: now))
        }
    }

    public func forget(_ keys: [String]) async -> Bool { !signedOut }
}
#endif
