#if canImport(ActivityKit) && os(iOS)
import ActivityKit
import Foundation
import Messages
import PlainShared

/// Thin iOS `ActivityKitLike` wrapper over `CountdownActivityKitCore` (plan §3.2; §5.3, §13.4).
/// Delegates handle tracking, lagging-list unioning, lagging read-back handling, and record render
/// metadata to `CountdownActivityKitCore` in `Messages`, while keeping ActivityKit's `events()`
/// streams and watchers here in the app target.
actor SystemActivityKit: ActivityKitLike {
    private let core: CountdownActivityKitCore

    init(clock: (any CountdownClockLike)? = nil, recordStore: (any CountdownRecordStoreLike)? = nil) {
        self.core = CountdownActivityKitCore(
            system: ActivityKitSystem(),
            clock: clock,
            recordStore: recordStore
        )
    }

    func areActivitiesEnabled() async -> Bool {
        await core.areActivitiesEnabled()
    }

    func liveActivities() async -> [CountdownCardSnapshot] {
        await core.liveActivities()
    }

    func start(_ request: CountdownActivityStartRequest) async throws -> CountdownCardSnapshot {
        try await core.start(request)
    }

    func update(
        cardID: String,
        content: CountdownCardContent,
        staleWallMs: UInt64?,
        timestampSeconds: Int64
    ) async throws -> CountdownCardSnapshot? {
        try await core.update(
            cardID: cardID,
            content: content,
            staleWallMs: staleWallMs,
            timestampSeconds: timestampSeconds
        )
    }

    func end(cardID: String, timestampSeconds: Int64) async throws {
        try await core.end(cardID: cardID, timestampSeconds: timestampSeconds)
    }

    /// Plain's own mark on a card (countdown-answer-pending), ordered with every other update.
    @discardableResult
    func mark(
        key: String, accountTag: String?,
        _ change: @Sendable (CountdownActivityAttributes.ContentState) -> CountdownActivityAttributes.ContentState?
    ) async -> CountdownActivityAttributes.ContentState? {
        await core.mark(key: key, accountTag: accountTag, change)
    }

    nonisolated func events() -> AsyncStream<CountdownActivityEvent> {
        AsyncStream { continuation in
            let registry = WatcherRegistry()
            let rootTask = Task.detached(priority: .utility) { [weak self] in
                for activity in Activity<CountdownActivityAttributes>.activities where Self.isLive(activity) {
                    let handle = ActivityKitHandle(activity)
                    if let owner = self {
                        await owner.adopt(handle)
                    }
                    Self.attachWatchers(to: handle, owner: self, registry: registry, continuation: continuation)
                }
                registry.storeRoot(Task.detached(priority: .utility) {
                    for await enabled in ActivityAuthorizationInfo().activityEnablementUpdates {
                        continuation.yield(.enablementChanged(enabled))
                    }
                })
                for await activity in Activity<CountdownActivityAttributes>.activityUpdates {
                    let handle = ActivityKitHandle(activity)
                    let cardID = handle.id, attributes = handle.attributes
                    let state = handle.state, staleDate = handle.staleDate
                    if let owner = self {
                        await owner.adopt(handle)
                    }
                    Self.attachWatchers(to: handle, owner: self, registry: registry, continuation: continuation)
                    let snap = await Self.resolveSnapshot(owner: self, cardID: cardID, attributes: attributes, state: state, staleDate: staleDate)
                    continuation.yield(.started(snap))
                }
            }
            registry.storeRoot(rootTask)
            continuation.onTermination = { _ in registry.cancelAll() }
        }
    }

    // MARK: Private Helpers

    private func adopt(_ handle: any CountdownActivityHandleLike) async {
        await core.adopt(handle)
    }

    private func snapshot(
        forID cardID: String,
        attributes: CountdownActivityAttributes,
        state: CountdownActivityAttributes.ContentState,
        staleDate: Date?
    ) async -> CountdownCardSnapshot {
        await core.snapshot(forID: cardID, attributes: attributes, state: state, staleDate: staleDate)
    }

    nonisolated private static func attachWatchers(
        to handle: ActivityKitHandle,
        owner: SystemActivityKit?,
        registry: WatcherRegistry,
        continuation: AsyncStream<CountdownActivityEvent>.Continuation
    ) {
        let cardID = handle.id, attributes = handle.attributes
        let key = attributes.c
        guard registry.claim(cardID) else { return }

        nonisolated(unsafe) let stateTarget = handle.activity
        let stateTask = Task.detached(priority: .utility) {
            for await state in stateTarget.activityStateUpdates {
                let done = state == .dismissed || state == .ended
                continuation.yield(.stateChanged(cardID: cardID, key: key, dismissedOrEnded: done))
                if done { break }
            }
            registry.release(cardID)
        }

        nonisolated(unsafe) let contentTarget = handle.activity
        let contentTask = Task.detached(priority: .utility) { [weak owner] in
            for await content in contentTarget.contentUpdates {
                let state = content.state, staleDate = content.staleDate
                let snap = await Self.resolveSnapshot(owner: owner, cardID: cardID, attributes: attributes, state: state, staleDate: staleDate)
                continuation.yield(.contentUpdated(snap))
            }
        }
        registry.store([stateTask, contentTask], for: cardID)
    }

    nonisolated private static func resolveSnapshot(
        owner: SystemActivityKit?,
        cardID: String,
        attributes: CountdownActivityAttributes,
        state: CountdownActivityAttributes.ContentState,
        staleDate: Date?
    ) async -> CountdownCardSnapshot {
        if let owner {
            return await owner.snapshot(forID: cardID, attributes: attributes, state: state, staleDate: staleDate)
        }
        return CountdownActivityKitCore.snapshotWithoutMeta(
            cardID: cardID,
            attributes: attributes,
            state: state,
            staleDate: staleDate
        )
    }

    nonisolated private static func isLive(_ activity: Activity<CountdownActivityAttributes>) -> Bool {
        activity.activityState == .active || activity.activityState == .stale
    }
}

nonisolated private final class ActivityKitHandle: CountdownActivityHandleLike, @unchecked Sendable {
    nonisolated(unsafe) let activity: Activity<CountdownActivityAttributes>

    init(_ activity: Activity<CountdownActivityAttributes>) {
        self.activity = activity
    }

    var id: String { activity.id }
    var attributes: CountdownActivityAttributes { activity.attributes }
    var isLive: Bool { activity.activityState == .active || activity.activityState == .stale }
    var state: CountdownActivityAttributes.ContentState { activity.content.state }
    var staleDate: Date? { activity.content.staleDate }

    func update(
        state: CountdownActivityAttributes.ContentState,
        staleDate: Date?,
        timestamp: Date
    ) async {
        nonisolated(unsafe) let target = activity
        await target.update(
            ActivityContent(state: state, staleDate: staleDate),
            alertConfiguration: nil,
            timestamp: timestamp
        )
    }

    func end(timestamp: Date) async {
        nonisolated(unsafe) let target = activity
        await target.end(nil, dismissalPolicy: .immediate, timestamp: timestamp)
    }
}

nonisolated private struct ActivityKitSystem: CountdownActivitySystemLike {
    func areActivitiesEnabled() async -> Bool {
        ActivityAuthorizationInfo().areActivitiesEnabled
    }

    func listed() -> [any CountdownActivityHandleLike] {
        Activity<CountdownActivityAttributes>.activities.map(ActivityKitHandle.init)
    }

    func request(
        attributes: CountdownActivityAttributes,
        state: CountdownActivityAttributes.ContentState,
        staleDate: Date?
    ) throws -> any CountdownActivityHandleLike {
        let content = ActivityContent(state: state, staleDate: staleDate)
        let activity = try Activity.request(attributes: attributes, content: content, pushType: nil)
        return ActivityKitHandle(activity)
    }
}

nonisolated private final class WatcherRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var tasksByKey: [String: [Task<Void, Never>]] = ["": []]

    func claim(_ cardID: String) -> Bool {
        lock.withLock {
            guard !cancelled, tasksByKey[cardID] == nil else { return false }
            tasksByKey[cardID] = []
            return true
        }
    }

    func storeRoot(_ task: Task<Void, Never>) { store([task], for: "") }

    func store(_ tasks: [Task<Void, Never>], for key: String) {
        let cancelNow = lock.withLock { () -> Bool in
            guard !cancelled, tasksByKey[key] != nil else { return true }
            tasksByKey[key]?.append(contentsOf: tasks)
            return false
        }
        if cancelNow { tasks.forEach { $0.cancel() } }
    }

    func release(_ cardID: String) {
        lock.withLock { tasksByKey.removeValue(forKey: cardID) ?? [] }.forEach { $0.cancel() }
    }

    func cancelAll() {
        let all = lock.withLock { () -> [Task<Void, Never>] in
            cancelled = true
            let tasks = tasksByKey.values.flatMap { $0 }
            tasksByKey.removeAll()
            return tasks
        }
        all.forEach { $0.cancel() }
    }
}
#endif
