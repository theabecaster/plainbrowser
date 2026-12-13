#if canImport(ActivityKit) && os(iOS)
import ActivityKit
import Foundation
import Messages
import PlainShared

/// `ActivityKitLike` adapter over `Activity<CountdownActivityAttributes>` in the app target
/// (plan §3.2; §5.3, §13.4). Uses `CountdownActivityMapping` exclusively so `accountTag`,
/// `isPushed`, `localStartIntentID`, `endServerMs`, `zero`, and `stamp` all come directly from
/// ActivityKit's persisted `attributes` (`c`, `a`, `o`) and `content.state` (`e`, `z`, `w`) and
/// map identically after a relaunch.
///
/// `metaByID` keeps only runtime-only draw tracking (`drawn`, `drawnWallMs`, `isStaleAtDraw`),
/// which ActivityKit does not expose and Plain intentionally forgets across relaunches (§13.4
/// "The redraw rule": the first pass after relaunch redraws every live card once).
actor SystemActivityKit: ActivityKitLike {
    private let clock: (any CountdownClockLike)?
    private let recordStore: (any CountdownRecordStoreLike)?
    private var metaByID: [String: CardRenderMeta] = [:]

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
        let payload = CountdownActivityMapping.startPayload(for: request)
        let content = ActivityContent(state: payload.state, staleDate: payload.staleDate)
        let activity = try Activity.request(attributes: payload.attributes, content: content, pushType: nil)
        let wallNow = currentWallMs()
        let drawn = await renderCurrentRecord(
            for: request.key, accountTag: request.accountTag, wallNowMs: wallNow, staleWallMs: request.staleWallMs
        )
        let meta = CardRenderMeta(
            drawn: drawn,
            drawnWallMs: wallNow,
            isStaleAtDraw: wallNow >= request.staleWallMs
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

        let isPushed = CountdownActivityMapping.isPushed(origin: activity.attributes.o)
        // Model L8 / §13.4 Writers: never rewrite a pushed card's `e`, `z`, or `w`; local cards
        // write server-time `e`, `z` (0 or 1), and `w` from `content`.
        let state = isPushed
            ? activity.content.state
            : CountdownActivityMapping.contentState(for: content)
        let staleDate = CountdownActivityMapping.staleDate(forWallMs: staleWallMs) ?? activity.content.staleDate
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

        let readState = target.content.state
        let wallNow = currentWallMs()
        let effectiveStaleMs = target.content.staleDate.map {
            CountdownActivityMapping.milliseconds(fromUnixSeconds: $0.timeIntervalSince1970)
        } ?? staleWallMs
        let applied: Bool
        if isPushed {
            applied = readState.w.map { timestampSeconds >= $0 } ?? true
        } else {
            applied = readState.w == content.stamp
        }
        if applied {
            let drawn = await renderCurrentRecord(
                for: target.attributes.c, accountTag: target.attributes.a, wallNowMs: wallNow, staleWallMs: effectiveStaleMs
            )
            metaByID[cardID] = CardRenderMeta(
                drawn: drawn,
                drawnWallMs: wallNow,
                isStaleAtDraw: effectiveStaleMs.map { wallNow >= $0 } ?? false
            )
        }
        return Self.buildSnapshot(for: target, meta: metaByID[cardID])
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
                    let cardID = activity.id, attributes = activity.attributes
                    let state = activity.content.state, staleDate = activity.content.staleDate
                    let snap = await Self.resolveSnapshot(owner: self, cardID: cardID, attributes: attributes, state: state, staleDate: staleDate)
                    continuation.yield(.started(snap))
                }
            }
            registry.storeRoot(rootTask)
            continuation.onTermination = { _ in registry.cancelAll() }
        }
    }

    // MARK: Private Helpers

    private func snapshot(
        forID cardID: String, attributes: CountdownActivityAttributes, state: CountdownActivityAttributes.ContentState, staleDate: Date?
    ) -> CountdownCardSnapshot {
        if let live = Activity<CountdownActivityAttributes>.activities.first(where: { $0.id == cardID }) {
            return Self.buildSnapshot(for: live, meta: metaByID[cardID])
        }
        return Self.buildSnapshot(cardID: cardID, attributes: attributes, state: state, staleDate: staleDate, meta: metaByID[cardID])
    }

    private func currentWallMs() -> UInt64 {
        clock?.wallNowMs() ?? CountdownActivityMapping.milliseconds(fromUnixSeconds: Date().timeIntervalSince1970)
    }

    private func renderCurrentRecord(
        for key: String, accountTag: String?, wallNowMs: UInt64, staleWallMs: UInt64?
    ) async -> CountdownRecordContent? {
        guard let recordStore else { return nil }
        let unlocked = await recordStore.isUnlocked()
        let (_, records) = await recordStore.readAll()
        let matched = records[key].flatMap {
            CountdownActivityRecord.matchesAccountTag($0.accountTag, cardAccountTag: accountTag) ? $0 : nil
        }
        return CountdownEffects.renderCard(record: matched, unlocked: unlocked, wallNowMs: wallNowMs, staleWallMs: staleWallMs)
    }

    nonisolated private static func attachWatchers(
        to activity: Activity<CountdownActivityAttributes>,
        owner: SystemActivityKit?,
        registry: WatcherRegistry,
        continuation: AsyncStream<CountdownActivityEvent>.Continuation
    ) {
        let cardID = activity.id, attributes = activity.attributes
        let key = attributes.c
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
                let snap = await Self.resolveSnapshot(owner: owner, cardID: cardID, attributes: attributes, state: state, staleDate: staleDate)
                continuation.yield(.contentUpdated(snap))
            }
        }
        registry.store([stateTask, contentTask], for: cardID)
    }

    nonisolated private static func resolveSnapshot(
        owner: SystemActivityKit?, cardID: String, attributes: CountdownActivityAttributes, state: CountdownActivityAttributes.ContentState, staleDate: Date?
    ) async -> CountdownCardSnapshot {
        if let owner { return await owner.snapshot(forID: cardID, attributes: attributes, state: state, staleDate: staleDate) }
        return buildSnapshot(cardID: cardID, attributes: attributes, state: state, staleDate: staleDate, meta: nil)
    }

    nonisolated private static func buildSnapshot(for activity: Activity<CountdownActivityAttributes>, meta: CardRenderMeta?) -> CountdownCardSnapshot {
        buildSnapshot(cardID: activity.id, attributes: activity.attributes, state: activity.content.state, staleDate: activity.content.staleDate, meta: meta)
    }

    nonisolated private static func buildSnapshot(
        cardID: String, attributes: CountdownActivityAttributes, state: CountdownActivityAttributes.ContentState, staleDate: Date?, meta: CardRenderMeta?
    ) -> CountdownCardSnapshot {
        CountdownActivityMapping.snapshot(
            cardID: cardID,
            attributes: attributes,
            state: state,
            staleDate: staleDate,
            drawn: meta?.drawn,
            drawnWallMs: meta?.drawnWallMs,
            isStaleAtDraw: meta?.isStaleAtDraw ?? false
        )
    }

    nonisolated private static func isLive(_ activity: Activity<CountdownActivityAttributes>) -> Bool {
        activity.activityState == .active || activity.activityState == .stale
    }
}

/// Runtime-only draw state tracked per live card in this process run (never persisted; ActivityKit
/// does not report what App Group record the widget last rendered, and §13.4 redraws every live
/// card once after a relaunch).
nonisolated private struct CardRenderMeta: Sendable {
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
