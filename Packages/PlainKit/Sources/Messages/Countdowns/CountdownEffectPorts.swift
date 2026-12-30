import Foundation
import MessagesCore
import PlainShared

// Ports for the countdown effects runner, with no UIKit, ActivityKit or UserNotifications type in
// any signature, so they build on macOS too.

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

public protocol NotificationCenterLike: Sendable {
    func settings() async -> CountdownNotificationSettings
    func pendingRequests() async -> [CountdownRequestSnapshot]
    func deliveredNotifications() async -> [CountdownDeliveredRowSnapshot]
    func add(_ payload: CountdownReminderPayload) async throws
    /// Never blocks: `UNUserNotificationCenter` removes on a secondary thread.
    func removePending(identifiers: [String])
    /// Never blocks, as `removePending`.
    func removeDelivered(identifiers: [String])
    /// Removes only countdown rows of `accountTag`. Runs off the main thread.
    func removeDeliveredCountdownNotifications(forAccountTag accountTag: String) async
    /// Queued notification calls not yet applied: empty on the real center, filled by test fakes
    /// that defer calls.
    func inFlightNotifications() async -> [String: CountdownInFlightNotifications]
}

public extension NotificationCenterLike {
    func inFlightNotifications() async -> [String: CountdownInFlightNotifications] { [:] }
    func removeDeliveredCountdownNotifications(forAccountTag accountTag: String) async {}
}

public enum CountdownActivityEvent: Hashable, Sendable {
    case started(CountdownCardSnapshot)
    case stateChanged(cardID: String, key: String, dismissedOrEnded: Bool)
    case contentUpdated(CountdownCardSnapshot)
    case enablementChanged(Bool)
}

public struct CountdownActivityStartRequest: Hashable, Sendable {
    public var accountTag: String
    public var key: String
    public var endServerMs: UInt64
    public var staleWallMs: UInt64
    /// `verificationStamp - 1`.
    public var initialStamp: Int64
    /// Recorded in `CountdownLocalState.startIntentCardID` before the request, and carried in
    /// `attributes.o` as `"l.<id>"`.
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

/// Maps between ActivityKit's `CountdownActivityAttributes` / `ContentState` and Messages' types,
/// so every card maps the same before and after a relaunch.
public enum CountdownActivityMapping {
    /// Clamped, never negative.
    public static func milliseconds(fromUnixSeconds seconds: Double) -> UInt64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let scaled = (seconds * 1_000.0).rounded()
        guard scaled < Double(UInt64.max) else { return UInt64.max }
        return UInt64(scaled)
    }

    public static func unixSeconds(fromMilliseconds ms: UInt64) -> Double {
        Double(ms) / 1_000.0
    }

    /// `nil` or `"p"`: the server started the card.
    public static func isPushed(origin: String?) -> Bool {
        origin == nil || origin == CountdownActivityAttributes.originPushed
    }

    /// Every persistent field comes solely from the card itself; `drawn`, `drawnWallMs` and
    /// `isStaleAtDraw` are runtime-only.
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

    /// `e` is server time in seconds, `z` always `0` or `1`, `w` the stamp, and `k` set when the
    /// card shows a replacing countdown.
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

    public static func staleDate(forWallMs staleWallMs: UInt64?) -> Date? {
        staleWallMs.map { Date(timeIntervalSince1970: unixSeconds(fromMilliseconds: $0)) }
    }
}

/// Port over ActivityKit (`Plain/SystemActivityKit.swift` on iOS, a fake in tests).
public protocol ActivityKitLike: Sendable {
    func areActivitiesEnabled() async -> Bool
    func liveActivities() async -> [CountdownCardSnapshot]
    func start(_ request: CountdownActivityStartRequest) async throws -> CountdownCardSnapshot
    /// Updates at an explicit ActivityKit timestamp and returns the read-back snapshot, or `nil` if
    /// the card is gone.
    func update(
        cardID: String,
        content: CountdownCardContent,
        staleWallMs: UInt64?,
        timestampSeconds: Int64
    ) async throws -> CountdownCardSnapshot?
    /// `timestampSeconds`: `CountdownEffects.endStampSeconds`.
    func end(cardID: String, timestampSeconds: Int64) async throws
    func events() -> AsyncStream<CountdownActivityEvent>
}

/// Port over the App Group records that Live Activity views read.
public protocol CountdownRecordStoreLike: Sendable {
    func readAll() async -> (revCounter: Int, records: [String: CountdownRecordContent])
    func write(revCounter: Int, records: [String: CountdownRecordContent]) async throws
    /// Atomic read-modify-write. Writes only when `revCounter` or `records` changed, and throws
    /// when that fails.
    @discardableResult
    func update<T: Sendable>(
        _ transform: @Sendable (_ revCounter: inout Int, _ records: inout [String: CountdownRecordContent]) -> T
    ) async throws -> T
    /// Removes every record matching `signOutTag` (wildcard `*`: every record not
    /// `keepingAccountTag`'s; a specific tag: that tag's and untagged ones) and verifies on disk.
    /// Throws on any failure, so sign-out stays open and retries.
    func removeRecordsForSignOut(signOutTag: String, keepingAccountTag: String?) async throws
    /// Whether the App Group container is readable (first unlock).
    func isUnlocked() async -> Bool
    /// Declared here so a call through `any CountdownRecordStoreLike` reaches the store's own,
    /// locked version.
    func updateChecked<T: Sendable>(
        precheck: @escaping @Sendable () -> Bool,
        _ transform: @Sendable (_ revCounter: inout Int, _ records: inout [String: CountdownRecordContent]) -> T
    ) async throws -> T?
    /// Photos a write could not remove are tried again (declared for the same reason).
    func repairOwedPhotos() async
    /// `updateChecked` in one synchronous hold, bounded by `wait` and by `gate`, for the
    /// notification extension.
    func updateCheckedNow<T>(
        wait: Duration,
        gate: CountdownWriteGate,
        precheck: () -> Bool,
        _ transform: (_ revCounter: inout Int, _ records: inout [String: CountdownRecordContent]) -> T
    ) -> T?
    /// The records read without the lock, to decide whether a hold is needed; nil when unknown, so
    /// the caller takes the hold.
    func peekRecords() -> [String: CountdownRecordContent]?
}

/// The notification extension closes it before handing its notification back. The check and the
/// write run inside it, and `close()` waits for one already inside to finish (milliseconds: no
/// await, network or decoding in there); after it returns that writer writes nothing and holds no
/// lock.
public final class CountdownWriteGate: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false
    public init() {}

    public var isClosed: Bool { lock.withLock { closed } }

    /// Nil when the gate is closed.
    public func run<T>(_ body: () -> T) -> T? {
        lock.lock()
        defer { lock.unlock() }
        return closed ? nil : body()
    }

    public func close() { lock.withLock { closed = true } }
}

public extension CountdownRecordStoreLike {
    func isUnlocked() async -> Bool { true }

    /// Runs `precheck` with the record lock held (a fake store: just before): a write decided on a
    /// setting read before the lock is checked again right before it lands. Nil when refused.
    func updateChecked<T: Sendable>(
        precheck: @escaping @Sendable () -> Bool,
        _ transform: @Sendable (_ revCounter: inout Int, _ records: inout [String: CountdownRecordContent]) -> T
    ) async throws -> T? {
        guard precheck() else { return nil }
        return try await update(transform)
    }

    func repairOwedPhotos() async {}

    /// A store with no synchronous lock writes nothing on this path.
    func updateCheckedNow<T>(
        wait: Duration,
        gate: CountdownWriteGate,
        precheck: () -> Bool,
        _ transform: (_ revCounter: inout Int, _ records: inout [String: CountdownRecordContent]) -> T
    ) -> T? { nil }

    func peekRecords() -> [String: CountdownRecordContent]? { nil }

    /// Removes `accountTag`'s records and untagged ones, and advances `revCounter`, so a concurrent
    /// write that read earlier state fails its revision check and cannot bring them back.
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

public protocol CountdownClockLike: Sendable {
    var bootSession: Int64 { get }
    func wallNowMs() -> UInt64
    /// Monotonic; `nil` until the first server sample in `bootSession`.
    func sampledServerNowMs() -> UInt64?
    /// `nil` until sampled.
    func serverMinusWallMs() -> Int64?
}

/// The extension's verification records and removal marks. All I/O is synchronous: call it off the
/// main thread.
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
