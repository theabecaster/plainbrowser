import Foundation
import MessagesCore
import PlainShared

// Effect port protocols for the countdown effects runner (build/l2-design-plan.md §3.1;
// docs/research/chat-timer-plan.md §13.3, §13.4, §13.6). Pure Swift in `Messages` (compiles on
// both macOS and iOS) with no UIKit, ActivityKit, or UserNotifications types in any signature.

/// Notification authorization and Lock Screen preview settings read from the system center.
public struct CountdownNotificationSettings: Hashable, Sendable {
    public var authorizationAllowed: Bool
    public var showPreviewsAlways: Bool
    /// Show Previews is When Unlocked.
    public var showPreviewsWhenUnlocked: Bool

    public init(authorizationAllowed: Bool, showPreviewsAlways: Bool, showPreviewsWhenUnlocked: Bool = false) {
        self.authorizationAllowed = authorizationAllowed
        self.showPreviewsAlways = showPreviewsAlways
        self.showPreviewsWhenUnlocked = showPreviewsWhenUnlocked
    }
}

/// Port over the system notification center (`UNUserNotificationCenter` on iOS, fake in tests).
public protocol NotificationCenterLike: Sendable {
    func settings() async -> CountdownNotificationSettings
    func pendingRequests() async -> [CountdownRequestSnapshot]
    func deliveredNotifications() async -> [CountdownDeliveredRowSnapshot]
    func add(_ payload: CountdownReminderPayload) async throws
    /// Non-blocking removal matching `UNUserNotificationCenter`'s secondary-thread contract.
    func removePending(identifiers: [String])
    /// Non-blocking removal matching `UNUserNotificationCenter`'s secondary-thread contract.
    func removeDelivered(identifiers: [String])
    /// Removes delivered notifications whose `userInfo[CountdownNotifications.accountTagKey]`
    /// equals `accountTag`, leaving non-countdown rows and other accounts' rows untouched.
    /// Runs off the main thread.
    func removeDeliveredCountdownNotifications(forAccountTag accountTag: String) async
    /// Optional view of queued notification calls not yet applied (empty on the real center;
    /// populated by test fakes when calls are deferred so the core sees exact queue state).
    func inFlightNotifications() async -> [String: CountdownInFlightNotifications]
}

public extension NotificationCenterLike {
    func inFlightNotifications() async -> [String: CountdownInFlightNotifications] { [:] }
    func removeDeliveredCountdownNotifications(forAccountTag accountTag: String) async {}
}

/// Lifecycle and enablement events emitted by ActivityKit (push-to-start arrivals, state changes,
/// content updates, and authorization changes).
public enum CountdownActivityEvent: Hashable, Sendable {
    case started(CountdownCardSnapshot)
    case stateChanged(cardID: String, key: String, dismissedOrEnded: Bool)
    case contentUpdated(CountdownCardSnapshot)
    case enablementChanged(Bool)
}

/// Parameters to request a local Live Activity (§13.4 Stamps).
public struct CountdownActivityStartRequest: Hashable, Sendable {
    public var accountTag: String
    public var key: String
    public var endServerMs: UInt64
    public var staleWallMs: UInt64
    /// Initial content stamp (`verificationStamp - 1` per §13.4 Stamps).
    public var initialStamp: Int64
    /// Start intent identifier recorded in `CountdownLocalState.startIntentCardID` before the
    /// request, carried in `attributes.o` as `"l.<id>"` (§13.4, G13).
    public var startIntentID: String

    public init(
        accountTag: String,
        key: String,
        endServerMs: UInt64,
        staleWallMs: UInt64,
        initialStamp: Int64,
        startIntentID: String = ""
    ) {
        self.accountTag = accountTag
        self.key = key
        self.endServerMs = endServerMs
        self.staleWallMs = staleWallMs
        self.initialStamp = initialStamp
        self.startIntentID = startIntentID
    }
}

/// Pure bidirectional mapping between `PlainShared.CountdownActivityAttributes` / `ContentState`
/// and `Messages` snapshot/request types (§5.3, §13.4). Shared by `SystemActivityKit` on iOS and
/// unit-tested directly on macOS so every card maps identically before and after a relaunch.
public enum CountdownActivityMapping {
    /// Converts Unix seconds (`Double`) to non-negative milliseconds, clamped safely.
    public static func milliseconds(fromUnixSeconds seconds: Double) -> UInt64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let scaled = (seconds * 1_000.0).rounded()
        guard scaled < Double(UInt64.max) else { return UInt64.max }
        return UInt64(scaled)
    }

    /// Converts Unix milliseconds to Unix seconds (`Double`).
    public static func unixSeconds(fromMilliseconds ms: UInt64) -> Double {
        Double(ms) / 1_000.0
    }

    /// True when `attributes.o` denotes a server-pushed card (`nil` or `"p"`; §13.4).
    public static func isPushed(origin: String?) -> Bool {
        origin == nil || origin == CountdownActivityAttributes.originPushed
    }

    /// Maps an ActivityKit card's persistent attributes, content state, and `staleDate` into a
    /// `CountdownCardSnapshot` (§13.4). All persistent fields (`accountTag`, `isPushed`,
    /// `localStartIntentID`, `content`, `appliedStamp`, `staleWallMs`) come solely from the card
    /// itself; `drawn`/`drawnWallMs`/`isStaleAtDraw` are optional runtime-only draw metadata.
    public static func snapshot(
        cardID: String,
        attributes: CountdownActivityAttributes,
        state: CountdownActivityAttributes.ContentState,
        staleDate: Date?,
        drawn: CountdownRecordContent? = nil,
        drawnWallMs: UInt64? = nil,
        isStaleAtDraw: Bool = false
    ) -> CountdownCardSnapshot {
        let pushed = isPushed(origin: attributes.o)
        let intentID = CountdownActivityAttributes.parseLocalStartIntentID(from: attributes.o)
        let stamp = state.w ?? 0
        let shown = state.key(for: attributes)
        let content = CountdownCardContent(
            endServerMs: milliseconds(fromUnixSeconds: state.e),
            zero: state.z == 1,
            stamp: stamp,
            shownKey: shown == attributes.c ? nil : shown
        )
        return CountdownCardSnapshot(
            id: cardID,
            key: shown,
            accountTag: attributes.a,
            isPushed: pushed,
            content: content,
            appliedStamp: stamp,
            staleWallMs: staleDate.map { milliseconds(fromUnixSeconds: $0.timeIntervalSince1970) },
            drawn: drawn,
            drawnWallMs: drawnWallMs,
            isStaleAtDraw: isStaleAtDraw,
            localStartIntentID: intentID,
            startKey: attributes.c
        )
    }

    /// Maps a local start request into ActivityKit attributes (`{c, a, o: "l.<id>"}`), initial
    /// content state (`{e: endServerMs/1000, z: 0, w: initialStamp}`), and wall-clock `staleDate`
    /// (§13.4).
    public static func startPayload(
        for request: CountdownActivityStartRequest
    ) -> (attributes: CountdownActivityAttributes, state: CountdownActivityAttributes.ContentState, staleDate: Date) {
        let attributes = CountdownActivityAttributes(
            c: request.key,
            a: request.accountTag,
            o: CountdownActivityAttributes.localOrigin(startIntentID: request.startIntentID)
        )
        let state = CountdownActivityAttributes.ContentState(
            e: unixSeconds(fromMilliseconds: request.endServerMs),
            z: 0,
            w: request.initialStamp
        )
        let staleDate = Date(timeIntervalSince1970: unixSeconds(fromMilliseconds: request.staleWallMs))
        return (attributes, state, staleDate)
    }

    /// Maps `CountdownCardContent` into ActivityKit `ContentState` (server-time `e`, `z` always
    /// `0` or `1`, `w = content.stamp`, and `k` when the card shows a replacing countdown; §13.4).
    public static func contentState(
        for content: CountdownCardContent
    ) -> CountdownActivityAttributes.ContentState {
        CountdownActivityAttributes.ContentState(
            e: unixSeconds(fromMilliseconds: content.endServerMs),
            z: content.zero ? 1 : 0,
            w: content.stamp,
            k: content.shownKey
        )
    }

    /// Maps wall-clock `staleWallMs` to a `Date` for `ActivityContent.staleDate`.
    public static func staleDate(forWallMs staleWallMs: UInt64?) -> Date? {
        staleWallMs.map { Date(timeIntervalSince1970: unixSeconds(fromMilliseconds: $0)) }
    }
}

/// Port over ActivityKit (`Plain/SystemActivityKit.swift` on iOS, fake in tests).
public protocol ActivityKitLike: Sendable {
    func areActivitiesEnabled() async -> Bool
    func liveActivities() async -> [CountdownCardSnapshot]
    /// Requests a local card with `request.initialStamp`, returning the created card snapshot.
    func start(_ request: CountdownActivityStartRequest) async throws -> CountdownCardSnapshot
    /// Updates content and `staleDate` at explicit ActivityKit `timestampSeconds`; returns the
    /// read-back snapshot (used for §13.4 Stamps verification and redraw/retime), or `nil` if gone.
    func update(
        cardID: String,
        content: CountdownCardContent,
        staleWallMs: UInt64?,
        timestampSeconds: Int64
    ) async throws -> CountdownCardSnapshot?
    /// Ends the card immediately at `timestampSeconds` (`w + 10 years` per §13.4 Writers).
    func end(cardID: String, timestampSeconds: Int64) async throws
    /// Stream merging `activityUpdates`, per-activity state/content updates, and enablement updates.
    func events() -> AsyncStream<CountdownActivityEvent>
}

/// Port over the App Group countdown record store read by Live Activity views (§13.4, G9).
public protocol CountdownRecordStoreLike: Sendable {
    func readAll() async -> (revCounter: Int, records: [String: CountdownRecordContent])
    func write(revCounter: Int, records: [String: CountdownRecordContent]) async throws
    /// Atomic read-modify-write serialized on the record store. Reads the current `(revCounter,
    /// records)`, invokes `transform`, and writes atomically when `revCounter` or `records` changed,
    /// throwing if persisting or deleting the backing file fails (L2 r2 G4).
    @discardableResult
    func update<T: Sendable>(
        _ transform: @Sendable (_ revCounter: inout Int, _ records: inout [String: CountdownRecordContent]) -> T
    ) async throws -> T
    /// Atomically removes every App Group record matching `signOutTag` (for wildcard `*`, every
    /// record not belonging to `keepingAccountTag`; for a specific tag, that tag and legacy
    /// untagged records), persists or deletes the file, and verifies on disk — throwing on any
    /// failure so sign-out stays open and retries (L2 r2 F4a, F4b).
    func removeRecordsForSignOut(signOutTag: String, keepingAccountTag: String?) async throws
    /// Whether the App Group container is readable (first-unlock status; `true` in L2).
    func isUnlocked() async -> Bool
    /// `update` with `precheck` run while the record lock is held (declared here so a call
    /// through `any CountdownRecordStoreLike` reaches the store's own, locked version).
    func updateChecked<T: Sendable>(
        precheck: @escaping @Sendable () -> Bool,
        _ transform: @Sendable (_ revCounter: inout Int, _ records: inout [String: CountdownRecordContent]) -> T
    ) async throws -> T?
    /// Photos a write could not remove are tried again (declared for the same reason).
    func repairOwedPhotos() async
    /// `updateChecked` in one synchronous hold, bounded by `wait` and by `gate` (the
    /// notification extension's path; see `SystemCountdownRecordStore.updateCheckedNow`).
    func updateCheckedNow<T>(
        wait: Duration,
        gate: CountdownWriteGate,
        precheck: () -> Bool,
        _ transform: (_ revCounter: inout Int, _ records: inout [String: CountdownRecordContent]) -> T
    ) -> T?
    /// The records as they are now, read without the lock (a look before deciding whether a hold
    /// is needed at all); nil when unknown, so the caller takes the hold.
    func peekRecords() -> [String: CountdownRecordContent]?
}

/// The door a deadline closes on a record write (the notification extension's hand-back): the
/// check and the write run inside it, and `close()` waits for one already inside to finish
/// (milliseconds of file work: no await, network or decoding in there), so after it returns
/// nothing writes and nothing holds the record lock for that writer.
public final class CountdownWriteGate: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false
    /// Every gate not closed yet in this process, so the extension's expiry
    /// (`serviceExtensionTimeWillExpire`) closes them before it hands its notification back.
    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var open: [ObjectIdentifier: CountdownWriteGate] = [:]

    public init() {
        Self.registryLock.withLock { Self.open[ObjectIdentifier(self)] = self }
    }

    /// Closes every open gate (each waits for a write already inside it).
    public static func closeAll() {
        for gate in registryLock.withLock({ Array(open.values) }) { gate.close() }
    }

    public var isClosed: Bool { lock.withLock { closed } }

    /// Runs `body` unless the gate is closed (then nil).
    public func run<T>(_ body: () -> T) -> T? {
        lock.lock()
        defer { lock.unlock() }
        return closed ? nil : body()
    }

    public func close() {
        lock.withLock { closed = true }
        Self.registryLock.withLock { Self.open[ObjectIdentifier(self)] = nil }
    }
}

public extension CountdownRecordStoreLike {
    func isUnlocked() async -> Bool { true }

    /// `update` that first runs `precheck` with the record lock held (a fake store: just before),
    /// and changes nothing when it says no: a write decided on a setting read before the lock
    /// is checked again right before it lands (owner's rule, 2026-12-15). Nil when refused.
    func updateChecked<T: Sendable>(
        precheck: @escaping @Sendable () -> Bool,
        _ transform: @Sendable (_ revCounter: inout Int, _ records: inout [String: CountdownRecordContent]) -> T
    ) async throws -> T? {
        guard precheck() else { return nil }
        return try await update(transform)
    }

    /// Photos a redaction could not remove are tried again (System store); nothing elsewhere.
    func repairOwedPhotos() async {}

    /// A store with no synchronous lock writes nothing on this path.
    func updateCheckedNow<T>(
        wait: Duration,
        gate: CountdownWriteGate,
        precheck: () -> Bool,
        _ transform: (_ revCounter: inout Int, _ records: inout [String: CountdownRecordContent]) -> T
    ) -> T? { nil }

    func peekRecords() -> [String: CountdownRecordContent]? { nil }

    /// Atomically removes every record belonging to `accountTag` (and legacy untagged records)
    /// and advances `revCounter` so any concurrent write that read prior state fails its revision
    /// check and cannot resurrect deleted records.
    @discardableResult
    func removeRecords(forAccountTag accountTag: String) async throws -> Bool {
        try await update { revCounter, records in
            let beforeCount = records.count
            records = records.filter { _, rec in
                !CountdownEffects.matchesSignOutTarget(
                    artifactAccountTag: rec.accountTag,
                    signOutTag: accountTag,
                    signedInAccountTag: nil
                )
            }
            revCounter += 1
            return records.count != beforeCount
        }
    }
}

/// Port over the phone's wall clock and monotonic per-boot sampled server clock (§14 G2).
public protocol CountdownClockLike: Sendable {
    var bootSession: Int64 { get }
    func wallNowMs() -> UInt64
    /// Monotonic server now in ms, or `nil` until the first server sample in `bootSession` (G2).
    func sampledServerNowMs() -> UInt64?
    /// `sampledServerNowMs - wallNowMs` in ms, or `nil` until sampled.
    func serverMinusWallMs() -> Int64?
}

/// Port over the App Group NSE verification records (`nse/verify/`) and removal marks (`nse/marks/`).
/// All I/O is synchronous inside the conforming type; callers must invoke it off the main thread.
public protocol CountdownNSEFilesLike: Sendable {
    func writeVerification(_ record: CountdownVerificationRecord) throws
    func readVerifications(accountTag: String) -> [CountdownVerificationRecord]
    func verification(accountTag: String, key: String) -> CountdownVerificationRecord?
    func writeMark(accountTag: String, key: String) throws
    func hasMark(accountTag: String, key: String) -> Bool
    func markedKeys(accountTag: String) -> Set<String>
    func delete(accountTag: String, key: String)
    func deleteAll(accountTag: String)
    func deleteAll(exceptAccountTag: String?)
    func deleteAll(exceptAccountTag: String?, olderThanMs: UInt64?)
    func sweep(accountTag: String, keeping: Set<String>)
}

public extension CountdownNSEFilesLike {
    func deleteAll(exceptAccountTag: String?) {}
    func deleteAll(exceptAccountTag: String?, olderThanMs: UInt64?) {}
}
