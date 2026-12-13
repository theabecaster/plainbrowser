#if canImport(ActivityKit) && os(iOS)
import ActivityKit
import Foundation
import Messages
import PlainShared

/// `ActivityKitLike` adapter over `Activity<CountdownActivityAttributes>` in the app target
/// (plan §3.2; §13.4). Ruling #5 (2026-12-13): `CountdownActivityAttributes` (`{"c"}`),
/// `ContentState` (`e` in WALL Unix seconds, `z`), and the widget stay unchanged. Pushed cards
/// carry `accountTag == nil` (handled by row 8a); locally started cards track metadata in `metaByID`.
actor SystemActivityKit: ActivityKitLike {
    private let clock: (any CountdownClockLike)?
    private let recordStore: (any CountdownRecordStoreLike)?
    private var metaByID: [String: CardMeta] = [:]

    init(clock: (any CountdownClockLike)? = nil, recordStore: (any CountdownRecordStoreLike)? = nil) {
        self.clock = clock
        self.recordStore = recordStore
    }

    func areActivitiesEnabled() async -> Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    func liveActivities() async -> [CountdownCardSnapshot] {
        var snapshots: [CountdownCardSnapshot] = []
        var liveIDs = Set<String>()
        for activity in Activity<CountdownActivityAttributes>.activities where Self.isLive(activity) {
            liveIDs.insert(activity.id)
            snapshots.append(Self.buildSnapshot(for: activity, meta: metaByID[activity.id]))
        }
        metaByID = metaByID.filter { liveIDs.contains($0.key) }
        return snapshots
    }

    func start(_ request: CountdownActivityStartRequest) async throws -> CountdownCardSnapshot {
        let endWallSec = Double(request.staleWallMs) / 1_000.0
        let content = ActivityContent(
            state: CountdownActivityAttributes.ContentState(e: endWallSec, z: nil),
            staleDate: Date(timeIntervalSince1970: endWallSec)
        )
        let activity = try Activity.request(attributes: CountdownActivityAttributes(c: request.key), content: content, pushType: nil)
        let wallNow = currentWallMs()
        let drawn = await renderCurrentRecord(for: request.key, wallNowMs: wallNow, staleWallMs: request.staleWallMs)
        let meta = CardMeta(
            accountTag: request.accountTag, isPushed: false, endServerMs: request.endServerMs,
            contentStamp: request.initialStamp, appliedStamp: max(Int64(clamping: wallNow / 1_000), request.initialStamp),
            drawn: drawn, drawnWallMs: wallNow, isStaleAtDraw: wallNow >= request.staleWallMs
        )
        metaByID[activity.id] = meta
        return Self.buildSnapshot(for: activity, meta: meta)
    }

    func update(
        cardID: String, content: CountdownCardContent, staleWallMs: UInt64?, timestampSeconds: Int64
    ) async throws -> CountdownCardSnapshot? {
        guard let activity = Activity<CountdownActivityAttributes>.activities.first(where: { $0.id == cardID }),
              Self.isLive(activity)
        else {
            metaByID.removeValue(forKey: cardID)
            return nil
        }

        let existing = metaByID[cardID]
        let isPushed = existing?.isPushed ?? true
        // Model L8: never rewrite a pushed card's `e` or `z`; local cards stay in WALL Unix seconds.
        let state = isPushed
            ? activity.content.state
            : CountdownActivityAttributes.ContentState(
                e: Double(staleWallMs ?? wallMs(ofServerMs: content.endServerMs)) / 1_000.0,
                z: content.zero ? 1 : nil
            )
        let staleDate = staleWallMs.map { Date(timeIntervalSince1970: Double($0) / 1_000.0) } ?? activity.content.staleDate
        nonisolated(unsafe) let target = activity
        await target.update(
            ActivityContent(state: state, staleDate: staleDate),
            alertConfiguration: nil,
            timestamp: Date(timeIntervalSince1970: Double(timestampSeconds))
        )

        guard Self.isLive(target) else {
            metaByID.removeValue(forKey: cardID)
            return nil
        }

        let wallNow = currentWallMs()
        let effectiveStaleMs = target.content.staleDate.map { Self.ms(from: $0.timeIntervalSince1970) } ?? staleWallMs
        let drawn = await renderCurrentRecord(for: target.attributes.c, wallNowMs: wallNow, staleWallMs: effectiveStaleMs)
        let previousApplied = existing?.appliedStamp ?? 0
        var updated = existing ?? CardMeta(
            accountTag: nil, isPushed: true, endServerMs: Self.ms(from: target.content.state.e),
            contentStamp: previousApplied, appliedStamp: previousApplied, drawn: nil, drawnWallMs: nil, isStaleAtDraw: false
        )
        if timestampSeconds >= previousApplied {
            updated.contentStamp = content.stamp
            updated.appliedStamp = timestampSeconds
            if !isPushed { updated.endServerMs = content.endServerMs }
            updated.drawn = drawn
            updated.drawnWallMs = wallNow
            updated.isStaleAtDraw = effectiveStaleMs.map { wallNow >= $0 } ?? false
        }
        metaByID[cardID] = updated
        return Self.buildSnapshot(for: target, meta: updated)
    }

    func end(cardID: String, timestampSeconds: Int64) async throws {
        metaByID.removeValue(forKey: cardID)
        guard let activity = Activity<CountdownActivityAttributes>.activities.first(where: { $0.id == cardID }) else { return }
        nonisolated(unsafe) let target = activity
        await target.end(nil, dismissalPolicy: .immediate, timestamp: Date(timeIntervalSince1970: Double(timestampSeconds)))
    }

    nonisolated func events() -> AsyncStream<CountdownActivityEvent> {
        AsyncStream { continuation in
            let registry = WatcherRegistry()
            let rootTask = Task.detached(priority: .utility) { [weak self] in
                for activity in Activity<CountdownActivityAttributes>.activities where Self.isLive(activity) {
                    Self.attachWatchers(to: activity, owner: self, registry: registry, continuation: continuation)
                }
                registry.storeRoot(Task.detached(priority: .utility) {
                    for await enabled in ActivityAuthorizationInfo().activityEnablementUpdates {
                        continuation.yield(.enablementChanged(enabled))
                    }
                })
                for await activity in Activity<CountdownActivityAttributes>.activityUpdates {
                    Self.attachWatchers(to: activity, owner: self, registry: registry, continuation: continuation)
                    let cardID = activity.id, key = activity.attributes.c
                    let state = activity.content.state, staleDate = activity.content.staleDate
                    let snap = await Self.resolveSnapshot(owner: self, cardID: cardID, key: key, state: state, staleDate: staleDate)
                    continuation.yield(.started(snap))
                }
            }
            registry.storeRoot(rootTask)
            continuation.onTermination = { _ in registry.cancelAll() }
        }
    }

    // MARK: Private Helpers

    private func snapshot(
        forID cardID: String, key: String, state: CountdownActivityAttributes.ContentState, staleDate: Date?
    ) -> CountdownCardSnapshot {
        if let live = Activity<CountdownActivityAttributes>.activities.first(where: { $0.id == cardID }) {
            return Self.buildSnapshot(for: live, meta: metaByID[cardID])
        }
        return Self.buildSnapshot(cardID: cardID, key: key, state: state, staleDate: staleDate, meta: metaByID[cardID])
    }

    private func currentWallMs() -> UInt64 { clock?.wallNowMs() ?? Self.ms(from: Date().timeIntervalSince1970) }

    private func wallMs(ofServerMs serverMs: UInt64) -> UInt64 {
        guard let offset = clock?.serverMinusWallMs() else { return serverMs }
        let (wall, overflow) = Int64(clamping: serverMs).subtractingReportingOverflow(offset)
        if overflow { return offset < 0 ? UInt64.max : 0 }
        return wall > 0 ? UInt64(wall) : 0
    }

    private func renderCurrentRecord(for key: String, wallNowMs: UInt64, staleWallMs: UInt64?) async -> CountdownRecordContent? {
        guard let recordStore else { return nil }
        let unlocked = await recordStore.isUnlocked()
        let (_, records) = await recordStore.readAll()
        return CountdownEffects.renderCard(record: records[key], unlocked: unlocked, wallNowMs: wallNowMs, staleWallMs: staleWallMs)
    }

    nonisolated private static func attachWatchers(
        to activity: Activity<CountdownActivityAttributes>,
        owner: SystemActivityKit?,
        registry: WatcherRegistry,
        continuation: AsyncStream<CountdownActivityEvent>.Continuation
    ) {
        let cardID = activity.id, key = activity.attributes.c
        guard registry.claim(cardID) else { return }

        nonisolated(unsafe) let stateTarget = activity
        let stateTask = Task.detached(priority: .utility) {
            for await state in stateTarget.activityStateUpdates {
                let done = state == .dismissed || state == .ended
                continuation.yield(.stateChanged(cardID: cardID, key: key, dismissedOrEnded: done))
                if done { break }
            }
            registry.release(cardID)
        }

        nonisolated(unsafe) let contentTarget = activity
        let contentTask = Task.detached(priority: .utility) { [weak owner] in
            for await content in contentTarget.contentUpdates {
                let state = content.state, staleDate = content.staleDate
                let snap = await Self.resolveSnapshot(owner: owner, cardID: cardID, key: key, state: state, staleDate: staleDate)
                continuation.yield(.contentUpdated(snap))
            }
        }
        registry.store([stateTask, contentTask], for: cardID)
    }

    nonisolated private static func resolveSnapshot(
        owner: SystemActivityKit?, cardID: String, key: String, state: CountdownActivityAttributes.ContentState, staleDate: Date?
    ) async -> CountdownCardSnapshot {
        if let owner { return await owner.snapshot(forID: cardID, key: key, state: state, staleDate: staleDate) }
        return buildSnapshot(cardID: cardID, key: key, state: state, staleDate: staleDate, meta: nil)
    }

    nonisolated private static func buildSnapshot(for activity: Activity<CountdownActivityAttributes>, meta: CardMeta?) -> CountdownCardSnapshot {
        buildSnapshot(cardID: activity.id, key: activity.attributes.c, state: activity.content.state, staleDate: activity.content.staleDate, meta: meta)
    }

    nonisolated private static func buildSnapshot(
        cardID: String, key: String, state: CountdownActivityAttributes.ContentState, staleDate: Date?, meta: CardMeta?
    ) -> CountdownCardSnapshot {
        let stamp = meta?.contentStamp ?? 0
        return CountdownCardSnapshot(
            id: cardID, key: key, accountTag: meta?.accountTag, isPushed: meta?.isPushed ?? true,
            content: CountdownCardContent(endServerMs: meta?.endServerMs ?? ms(from: state.e), zero: state.z == 1, stamp: stamp),
            appliedStamp: meta?.appliedStamp ?? stamp, staleWallMs: staleDate.map { ms(from: $0.timeIntervalSince1970) },
            drawn: meta?.drawn, drawnWallMs: meta?.drawnWallMs, isStaleAtDraw: meta?.isStaleAtDraw ?? false
        )
    }

    nonisolated private static func isLive(_ activity: Activity<CountdownActivityAttributes>) -> Bool {
        activity.activityState == .active || activity.activityState == .stale
    }

    nonisolated private static func ms(from seconds: Double) -> UInt64 {
        UInt64(max(0, (seconds * 1_000.0).rounded()))
    }
}

nonisolated private struct CardMeta: Sendable {
    var accountTag: String?
    var isPushed: Bool
    var endServerMs: UInt64
    var contentStamp: Int64
    var appliedStamp: Int64
    var drawn: CountdownRecordContent?
    var drawnWallMs: UInt64?
    var isStaleAtDraw: Bool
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
