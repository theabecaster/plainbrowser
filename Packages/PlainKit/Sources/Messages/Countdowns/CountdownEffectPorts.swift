import Foundation
import MessagesCore

// Effect port protocols for the countdown effects runner (build/l2-design-plan.md §3.1;
// docs/research/chat-timer-plan.md §13.3, §13.4, §13.6). Pure Swift in `Messages` (compiles on
// both macOS and iOS) with no UIKit, ActivityKit, or UserNotifications types in any signature.

/// Notification authorization and Lock Screen preview settings read from the system center.
public struct CountdownNotificationSettings: Hashable, Sendable {
    public var authorizationAllowed: Bool
    public var showPreviewsAlways: Bool

    public init(authorizationAllowed: Bool, showPreviewsAlways: Bool) {
        self.authorizationAllowed = authorizationAllowed
        self.showPreviewsAlways = showPreviewsAlways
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
    /// Optional view of queued notification calls not yet applied (empty on the real center;
    /// populated by test fakes when calls are deferred so the core sees exact queue state).
    func inFlightNotifications() async -> [String: CountdownInFlightNotifications]
}

public extension NotificationCenterLike {
    func inFlightNotifications() async -> [String: CountdownInFlightNotifications] { [:] }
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

    public init(
        accountTag: String,
        key: String,
        endServerMs: UInt64,
        staleWallMs: UInt64,
        initialStamp: Int64
    ) {
        self.accountTag = accountTag
        self.key = key
        self.endServerMs = endServerMs
        self.staleWallMs = staleWallMs
        self.initialStamp = initialStamp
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
    func write(revCounter: Int, records: [String: CountdownRecordContent]) async
    /// Whether the App Group container is readable (first-unlock status; `true` in L2).
    func isUnlocked() async -> Bool
}

public extension CountdownRecordStoreLike {
    func isUnlocked() async -> Bool { true }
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
