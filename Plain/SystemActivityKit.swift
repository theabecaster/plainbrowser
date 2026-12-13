import ActivityKit
import Foundation
import Messages
import PlainShared

/// `ActivityKitLike` adapter over `Activity<CountdownActivityAttributes>` in the app target
/// (build/l2-design-plan.md §3.2; docs/research/chat-timer-plan.md §13.4).
///
/// Binding lead ruling #5 (2026-12-13): `CountdownActivityAttributes` (`{"c"}`), `ContentState`
/// (`e` in WALL Unix seconds, `z`), and the widget remain unchanged. A card's account tag is read
/// from attribute `"a"` if present, else `nil` for pushed cards (which the core handles by row 8a)
/// and tracked in local metadata for cards started locally by this process.
actor SystemActivityKit: ActivityKitLike {
    private let clock: (any CountdownClockLike)?
    private let recordStore: (any CountdownRecordStoreLike)?
    private var metaByID: [String: CardMeta] = [:]

    init(
        clock: (any CountdownClockLike)? = nil,
        recordStore: (any CountdownRecordStoreLike)? = nil
    ) {
        self.clock = clock
        self.recordStore = recordStore
    }

    func areActivitiesEnabled() async -> Bool {
        ActivityAuthorizationInfo().areActivitiesEnabled
    }

    func liveActivities() async -> [CountdownCardSnapshot] {
        let activities = Activity<CountdownActivityAttributes>.activities
        var snapshots: [CountdownCardSnapshot] = []
        var liveIDs = Set<String>()
        for activity in activities {
            guard activity.activityState == .active || activity.activityState == .stale else { continue }
            liveIDs.insert(activity.id)
            snapshots.append(makeSnapshot(for: activity))
        }
        metaByID = metaByID.filter { liveIDs.contains($0.key) }
        return snapshots
    }

    func start(_ request: CountdownActivityStartRequest) async throws -> CountdownCardSnapshot {
        // Ruling 5: ContentState.e stays WALL time (Unix seconds) matching the widget.
        let endWallSeconds = Double(request.staleWallMs) / 1_000.0
        let state = CountdownActivityAttributes.ContentState(e: endWallSeconds, z: nil)
        let staleDate = Date(timeIntervalSince1970: endWallSeconds)
        let content = ActivityContent(state: state, staleDate: staleDate)
        let activity = try Activity.request(
            attributes: CountdownActivityAttributes(c: request.key),
            content: content,
            pushType: nil
        )
        let wallNow = currentWallMs()
        let wallSec = Int64(clamping: wallNow / 1_000)
        let drawn = await renderCurrentRecord(for: request.key, wallNowMs: wallNow, staleWallMs: request.staleWallMs)
        let meta = CardMeta(
            accountTag: request.accountTag,
            isPushed: false,
            endServerMs: request.endServerMs,
            contentStamp: request.initialStamp,
            appliedStamp: max(wallSec, request.initialStamp),
            drawn: drawn,
            drawnWallMs: wallNow,
            isStaleAtDraw: wallNow >= request.staleWallMs
        )
        metaByID[activity.id] = meta
        return Self.buildSnapshot(for: activity, meta: meta)
    }

    func update(
        cardID: String,
        content: CountdownCardContent,
        staleWallMs: UInt64?,
        timestampSeconds: Int64
    ) async throws -> CountdownCardSnapshot? {
        guard let activity = Activity<CountdownActivityAttributes>.activities.first(where: { $0.id == cardID }),
              activity.activityState == .active || activity.activityState == .stale
        else {
            metaByID.removeValue(forKey: cardID)
            return nil
        }

        let existingMeta = metaByID[cardID]
        let isPushed = existingMeta?.isPushed ?? true
        let state: CountdownActivityAttributes.ContentState
        if isPushed {
            // Model L8: never rewrite a pushed card's `e` or `z`.
            state = activity.content.state
        } else {
            // Ruling 5: keep local ContentState.e in WALL Unix seconds.
            let wallEndMs = staleWallMs ?? wallMs(ofServerMs: content.endServerMs)
            state = CountdownActivityAttributes.ContentState(
                e: Double(wallEndMs) / 1_000.0,
                z: content.zero ? 1 : nil
            )
        }
        let staleDate = staleWallMs.map { Date(timeIntervalSince1970: Double($0) / 1_000.0) } ?? activity.content.staleDate
        let activityContent = ActivityContent(state: state, staleDate: staleDate)
        let timestamp = Date(timeIntervalSince1970: Double(timestampSeconds))

        nonisolated(unsafe) let target = activity
        await target.update(activityContent, alertConfiguration: nil, timestamp: timestamp)

        guard target.activityState == .active || target.activityState == .stale else {
            metaByID.removeValue(forKey: cardID)
            return nil
        }

        let wallNow = currentWallMs()
        let effectiveStaleMs = target.content.staleDate.map { UInt64(max(0, ($0.timeIntervalSince1970 * 1_000.0).rounded())) } ?? staleWallMs
        let drawn = await renderCurrentRecord(for: target.attributes.c, wallNowMs: wallNow, staleWallMs: effectiveStaleMs)
        let previousApplied = existingMeta?.appliedStamp ?? 0
        var updatedMeta = existingMeta ?? CardMeta(
            accountTag: Self.attributeAccountTag(target.attributes),
            isPushed: true,
            endServerMs: Self.endMs(from: target.content.state),
            contentStamp: previousApplied,
            appliedStamp: previousApplied,
            drawn: nil,
            drawnWallMs: nil,
            isStaleAtDraw: false
        )
        if timestampSeconds >= previousApplied {
            updatedMeta.contentStamp = content.stamp
            updatedMeta.appliedStamp = timestampSeconds
            if !isPushed {
                updatedMeta.endServerMs = content.endServerMs
            }
            updatedMeta.drawn = drawn
            updatedMeta.drawnWallMs = wallNow
            updatedMeta.isStaleAtDraw = effectiveStaleMs.map { wallNow >= $0 } ?? false
        }
        metaByID[cardID] = updatedMeta
        return Self.buildSnapshot(for: target, meta: updatedMeta)
    }

    func end(cardID: String, timestampSeconds: Int64) async throws {
        metaByID.removeValue(forKey: cardID)
        guard let activity = Activity<CountdownActivityAttributes>.activities.first(where: { $0.id == cardID }) else {
            return
        }
        let timestamp = Date(timeIntervalSince1970: Double(timestampSeconds))
        nonisolated(unsafe) let target = activity
        await target.end(nil, dismissalPolicy: .immediate, timestamp: timestamp)
    }

    nonisolated func events() -> AsyncStream<CountdownActivityEvent> {
        AsyncStream { continuation in
            let registry = WatcherRegistry()

            @Sendable func attachWatchers(to activity: Activity<CountdownActivityAttributes>) {
                let cardID = activity.id
                let key = activity.attributes.c
                let fallbackAccountTag = Self.attributeAccountTag(activity.attributes)
                guard registry.claim(cardID) else { return }

                nonisolated(unsafe) let stateTarget = activity
                let stateTask = Task.detached(priority: .utility) {
                    for await state in stateTarget.activityStateUpdates {
                        let done = state == .dismissed || state == .ended
                        continuation.yield(.stateChanged(cardID: cardID, key: key, dismissedOrEnded: done))
                        if done {
                            registry.release(cardID)
                            return
                        }
                    }
                    registry.release(cardID)
                }

                nonisolated(unsafe) let contentTarget = activity
                let contentTask = Task.detached(priority: .utility) { [weak self] in
                    for await content in contentTarget.contentUpdates {
                        let snapshot: CountdownCardSnapshot
                        if let self {
                            snapshot = await self.snapshot(
                                forID: cardID,
                                fallbackKey: key,
                                fallbackAccountTag: fallbackAccountTag,
                                fallbackState: content.state,
                                fallbackStaleDate: content.staleDate
                            )
                        } else {
                            snapshot = Self.buildFallbackSnapshot(
                                cardID: cardID,
                                key: key,
                                accountTag: fallbackAccountTag,
                                state: content.state,
                                staleDate: content.staleDate,
                                meta: nil
                            )
                        }
                        continuation.yield(.contentUpdated(snapshot))
                    }
                }
                registry.store(tasks: [stateTask, contentTask], for: cardID)
            }

            let rootTask = Task.detached(priority: .utility) { [weak self] in
                for activity in Activity<CountdownActivityAttributes>.activities
                where activity.activityState == .active || activity.activityState == .stale {
                    attachWatchers(to: activity)
                }

                let enablementTask = Task.detached(priority: .utility) {
                    for await enabled in ActivityAuthorizationInfo().activityEnablementUpdates {
                        continuation.yield(.enablementChanged(enabled))
                    }
                }
                registry.storeRoot(enablementTask)

                for await activity in Activity<CountdownActivityAttributes>.activityUpdates {
                    attachWatchers(to: activity)
                    let cardID = activity.id
                    let key = activity.attributes.c
                    let fallbackAccountTag = Self.attributeAccountTag(activity.attributes)
                    let state = activity.content.state
                    let staleDate = activity.content.staleDate
                    let snapshot: CountdownCardSnapshot
                    if let self {
                        snapshot = await self.snapshot(
                            forID: cardID,
                            fallbackKey: key,
                            fallbackAccountTag: fallbackAccountTag,
                            fallbackState: state,
                            fallbackStaleDate: staleDate
                        )
                    } else {
                        snapshot = Self.buildFallbackSnapshot(
                            cardID: cardID,
                            key: key,
                            accountTag: fallbackAccountTag,
                            state: state,
                            staleDate: staleDate,
                            meta: nil
                        )
                    }
                    continuation.yield(.started(snapshot))
                }
            }
            registry.storeRoot(rootTask)

            continuation.onTermination = { _ in
                registry.cancelAll()
            }
        }
    }

    // MARK: Private Helpers

    private func snapshot(
        forID cardID: String,
        fallbackKey: String,
        fallbackAccountTag: String?,
        fallbackState: CountdownActivityAttributes.ContentState,
        fallbackStaleDate: Date?
    ) -> CountdownCardSnapshot {
        if let live = Activity<CountdownActivityAttributes>.activities.first(where: { $0.id == cardID }) {
            return makeSnapshot(for: live)
        }
        return Self.buildFallbackSnapshot(
            cardID: cardID,
            key: fallbackKey,
            accountTag: fallbackAccountTag,
            state: fallbackState,
            staleDate: fallbackStaleDate,
            meta: metaByID[cardID]
        )
    }

    private func makeSnapshot(for activity: Activity<CountdownActivityAttributes>) -> CountdownCardSnapshot {
        Self.buildSnapshot(for: activity, meta: metaByID[activity.id])
    }

    private func currentWallMs() -> UInt64 {
        if let clock { return clock.wallNowMs() }
        return UInt64(max(0, (Date().timeIntervalSince1970 * 1_000.0).rounded()))
    }

    private func wallMs(ofServerMs serverMs: UInt64) -> UInt64 {
        guard let offset = clock?.serverMinusWallMs() else { return serverMs }
        let (wall, overflow) = Int64(clamping: serverMs).subtractingReportingOverflow(offset)
        if overflow { return offset < 0 ? UInt64.max : 0 }
        return wall > 0 ? UInt64(wall) : 0
    }

    private func renderCurrentRecord(
        for key: String,
        wallNowMs: UInt64,
        staleWallMs: UInt64?
    ) async -> CountdownRecordContent? {
        guard let recordStore else { return nil }
        let unlocked = await recordStore.isUnlocked()
        let (_, records) = await recordStore.readAll()
        return CountdownEffects.renderCard(
            record: records[key],
            unlocked: unlocked,
            wallNowMs: wallNowMs,
            staleWallMs: staleWallMs
        )
    }

    nonisolated private static func buildSnapshot(
        for activity: Activity<CountdownActivityAttributes>,
        meta: CardMeta?
    ) -> CountdownCardSnapshot {
        buildFallbackSnapshot(
            cardID: activity.id,
            key: activity.attributes.c,
            accountTag: attributeAccountTag(activity.attributes),
            state: activity.content.state,
            staleDate: activity.content.staleDate,
            meta: meta
        )
    }

    nonisolated private static func buildFallbackSnapshot(
        cardID: String,
        key: String,
        accountTag: String?,
        state: CountdownActivityAttributes.ContentState,
        staleDate: Date?,
        meta: CardMeta?
    ) -> CountdownCardSnapshot {
        let isPushed = meta?.isPushed ?? true
        let resolvedAccountTag = meta?.accountTag ?? accountTag
        let endMs = meta?.endServerMs ?? endMs(from: state)
        let staleMs = staleDate.map { UInt64(max(0, ($0.timeIntervalSince1970 * 1_000.0).rounded())) }
        let stamp = meta?.contentStamp ?? 0
        return CountdownCardSnapshot(
            id: cardID,
            key: key,
            accountTag: resolvedAccountTag,
            isPushed: isPushed,
            content: CountdownCardContent(endServerMs: endMs, zero: state.z == 1, stamp: stamp),
            appliedStamp: meta?.appliedStamp ?? stamp,
            staleWallMs: staleMs,
            drawn: meta?.drawn,
            drawnWallMs: meta?.drawnWallMs,
            isStaleAtDraw: meta?.isStaleAtDraw ?? false
        )
    }

    nonisolated private static func endMs(from state: CountdownActivityAttributes.ContentState) -> UInt64 {
        UInt64(max(0, (state.e * 1_000.0).rounded()))
    }

    /// Reads attribute `"a"` if present on `CountdownActivityAttributes`, else `nil` (ruling 5:
    /// today's attributes carry `{"c"}` only, so pushed cards read `nil` and go through row 8a).
    nonisolated private static func attributeAccountTag(_ attributes: CountdownActivityAttributes) -> String? {
        for child in Mirror(reflecting: attributes).children where child.label == "a" {
            if let value = child.value as? String, !value.isEmpty {
                return value
            }
        }
        return nil
    }
}

private nonisolated struct CardMeta: Sendable {
    var accountTag: String?
    var isPushed: Bool
    var endServerMs: UInt64
    var contentStamp: Int64
    var appliedStamp: Int64
    var drawn: CountdownRecordContent?
    var drawnWallMs: UInt64?
    var isStaleAtDraw: Bool
}

private nonisolated final class WatcherRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var watchedIDs = Set<String>()
    private var tasksByCard: [String: [Task<Void, Never>]] = [:]
    private var rootTasks: [Task<Void, Never>] = []

    func claim(_ cardID: String) -> Bool {
        lock.withLock {
            guard !cancelled else { return false }
            return watchedIDs.insert(cardID).inserted
        }
    }

    func store(tasks: [Task<Void, Never>], for cardID: String) {
        let shouldCancel = lock.withLock { () -> Bool in
            if cancelled { return true }
            tasksByCard[cardID, default: []].append(contentsOf: tasks)
            return false
        }
        if shouldCancel {
            for t in tasks { t.cancel() }
        }
    }

    func release(_ cardID: String) {
        let toCancel = lock.withLock { () -> [Task<Void, Never>] in
            watchedIDs.remove(cardID)
            return tasksByCard.removeValue(forKey: cardID) ?? []
        }
        for t in toCancel { t.cancel() }
    }

    func storeRoot(_ task: Task<Void, Never>) {
        let shouldCancel = lock.withLock { () -> Bool in
            if cancelled { return true }
            rootTasks.append(task)
            return false
        }
        if shouldCancel { task.cancel() }
    }

    func cancelAll() {
        let allTasks = lock.withLock { () -> [Task<Void, Never>] in
            cancelled = true
            let all = rootTasks + tasksByCard.values.flatMap { $0 }
            rootTasks.removeAll()
            tasksByCard.removeAll()
            watchedIDs.removeAll()
            return all
        }
        for t in allTasks { t.cancel() }
    }
}
