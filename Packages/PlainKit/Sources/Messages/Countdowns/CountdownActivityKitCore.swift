import Foundation
import PlainShared

// The ActivityKit adapter's testable core (no `ActivityKit` import). It keeps every handle
// `request` returned until it is ended or no longer live: `Activity.activities` and a post-`update`
// `activity.content` lag, which could make a new card vanish or an `end` miss and leave an orphan.

/// A live ActivityKit handle, or a fake in tests.
public protocol CountdownActivityHandleLike: Sendable {
    var id: String { get }
    var attributes: CountdownActivityAttributes { get }
    /// `.active` or `.stale`.
    var isLive: Bool { get }
    var state: CountdownActivityAttributes.ContentState { get }
    var staleDate: Date? { get }
    func update(
        state: CountdownActivityAttributes.ContentState,
        staleDate: Date?,
        timestamp: Date
    ) async
    func end(timestamp: Date) async
}

/// ActivityKit's system queries and start request, or a fake in tests.
public protocol CountdownActivitySystemLike: Sendable {
    func areActivitiesEnabled() async -> Bool
    /// May lag behind recent `request` calls.
    func listed() -> [any CountdownActivityHandleLike]
    func request(
        attributes: CountdownActivityAttributes,
        state: CountdownActivityAttributes.ContentState,
        staleDate: Date?
    ) throws -> any CountdownActivityHandleLike
}

/// The `ActivityKitLike` core shared by `SystemActivityKit` on iOS and unit tests on macOS.
///
/// Everything persistent comes from the card's own `attributes` and `ContentState` through
/// `CountdownActivityMapping`, so a card maps the same after a relaunch. `metaByID` holds only what
/// ActivityKit does not expose (what was drawn, and when), and is forgotten across relaunches: the
/// first pass then redraws every live card once.
public actor CountdownActivityKitCore: ActivityKitLike {
    private struct CardRenderMeta: Sendable {
        var drawn: CountdownRecordContent?
        var drawnWallMs: UInt64?
        var isStaleAtDraw: Bool
    }

    private struct AppliedContent: Sendable {
        var state: CountdownActivityAttributes.ContentState
        var staleDate: Date?
    }

    private let system: any CountdownActivitySystemLike
    private let clock: (any CountdownClockLike)?
    private let recordStore: (any CountdownRecordStoreLike)?
    private var handlesByID: [String: any CountdownActivityHandleLike] = [:]
    private var metaByID: [String: CardRenderMeta] = [:]
    private var lastAppliedByID: [String: AppliedContent] = [:]

    public init(
        system: any CountdownActivitySystemLike,
        clock: (any CountdownClockLike)? = nil,
        recordStore: (any CountdownRecordStoreLike)? = nil
    ) {
        self.system = system
        self.clock = clock
        self.recordStore = recordStore
    }

    public func areActivitiesEnabled() async -> Bool {
        await system.areActivitiesEnabled()
    }

    public func liveActivities() async -> [CountdownCardSnapshot] {
        var snapshots: [CountdownCardSnapshot] = []
        var liveIDs = Set<String>()

        for handle in system.listed() {
            if handle.isLive {
                guard liveIDs.insert(handle.id).inserted else { continue }
                let resolved = effectiveContent(for: handle)
                snapshots.append(
                    Self.buildSnapshot(
                        cardID: handle.id,
                        attributes: handle.attributes,
                        state: resolved.state,
                        staleDate: resolved.staleDate,
                        meta: metaByID[handle.id]
                    )
                )
            } else {
                handlesByID.removeValue(forKey: handle.id)
                lastAppliedByID.removeValue(forKey: handle.id)
            }
        }

        var deadKeptIDs: [String] = []
        for (id, handle) in handlesByID {
            if handle.isLive {
                guard liveIDs.insert(id).inserted else { continue }
                let resolved = effectiveContent(for: handle)
                snapshots.append(
                    Self.buildSnapshot(
                        cardID: id,
                        attributes: handle.attributes,
                        state: resolved.state,
                        staleDate: resolved.staleDate,
                        meta: metaByID[id]
                    )
                )
            } else {
                deadKeptIDs.append(id)
            }
        }
        for id in deadKeptIDs {
            handlesByID.removeValue(forKey: id)
        }

        metaByID = metaByID.filter { liveIDs.contains($0.key) }
        lastAppliedByID = lastAppliedByID.filter { liveIDs.contains($0.key) }
        return snapshots
    }

    public func start(_ request: CountdownActivityStartRequest) async throws -> CountdownCardSnapshot {
        // Never ask the system for a second card of the same countdown: `Activity.activities` lags
        // new requests, and a pass that missed the card would start another until ActivityKit's
        // request budget ran out. A card moved in place to this countdown counts too.
        let existing = Array(handlesByID.values).first { shows($0, request) }
            ?? system.listed().first { shows($0, request) }
        if let existing {
            handlesByID[existing.id] = existing
            let resolved = effectiveContent(for: existing)
            return Self.buildSnapshot(
                cardID: existing.id,
                attributes: existing.attributes,
                state: resolved.state,
                staleDate: resolved.staleDate,
                meta: metaByID[existing.id]
            )
        }
        let payload = CountdownActivityMapping.startPayload(for: request)
        let handle = try system.request(
            attributes: payload.attributes,
            state: payload.state,
            staleDate: payload.staleDate
        )
        handlesByID[handle.id] = handle
        lastAppliedByID.removeValue(forKey: handle.id)

        let wallNow = currentWallMs()
        let drawn = await renderCurrentRecord(
            for: request.key,
            accountTag: request.accountTag,
            wallNowMs: wallNow,
            staleWallMs: request.staleWallMs
        )
        let meta = CardRenderMeta(
            drawn: drawn,
            drawnWallMs: wallNow,
            isStaleAtDraw: wallNow >= request.staleWallMs
        )
        metaByID[handle.id] = meta
        return Self.buildSnapshot(
            cardID: handle.id,
            attributes: handle.attributes,
            state: handle.state,
            staleDate: handle.staleDate,
            meta: meta
        )
    }

    public func update(
        cardID: String,
        content: CountdownCardContent,
        staleWallMs: UInt64?,
        timestampSeconds: Int64
    ) async throws -> CountdownCardSnapshot? {
        guard let handle = resolveHandle(for: cardID), handle.isLive else {
            handlesByID.removeValue(forKey: cardID)
            metaByID.removeValue(forKey: cardID)
            lastAppliedByID.removeValue(forKey: cardID)
            return nil
        }

        // Every update sends content and timestamp of the same stamp. Never pair a pushed card's
        // live state with an older timestamp: sent this way, ActivityKit rejects a stale write once
        // a server push advanced `w`, and the caller retries with the new `(content, w)`.
        var state = CountdownActivityMapping.contentState(for: content)
        let sendStamp = content.stamp
        let currentStaleDate = effectiveContent(for: handle).staleDate
        let staleDate = CountdownActivityMapping.staleDate(forWallMs: staleWallMs) ?? currentStaleDate
        // The record this update draws, read before the write: its revision goes in the state
        // (`ContentState.d`), so a changed record sends a different state at the same stamp. iOS
        // may keep showing a card sent the very same state and stamp.
        let wallNow = currentWallMs()
        let effectiveStaleMs = staleDate.map {
            CountdownActivityMapping.milliseconds(fromUnixSeconds: $0.timeIntervalSince1970)
        } ?? staleWallMs
        let drawn = await renderCurrentRecord(
            for: state.key(for: handle.attributes),
            accountTag: handle.attributes.a,
            wallNowMs: wallNow,
            staleWallMs: effectiveStaleMs
        )
        state.d = drawn?.rev
        await handle.update(
            state: state,
            staleDate: staleDate,
            timestamp: Date(timeIntervalSince1970: Double(sendStamp))
        )

        guard handle.isLive else {
            handlesByID.removeValue(forKey: cardID)
            metaByID.removeValue(forKey: cardID)
            lastAppliedByID.removeValue(forKey: cardID)
            return nil
        }

        let readState = handle.state
        let readStaleDate = handle.staleDate
        let newerPushWon = readState.w.map { $0 > sendStamp } ?? false
        if newerPushWon {
            lastAppliedByID.removeValue(forKey: cardID)
            return Self.buildSnapshot(
                cardID: cardID,
                attributes: handle.attributes,
                state: readState,
                staleDate: readStaleDate,
                meta: metaByID[cardID]
            )
        }

        // Read-back at or below `sendStamp`: the update counts as applied. ActivityKit's `content`
        // can lag `await update(...)`, so the snapshot is built from the sent content and
        // remembered until the handle catches up.
        let snapshotState = state
        let snapshotStaleDate = staleDate
        if readState != snapshotState || readStaleDate != snapshotStaleDate {
            lastAppliedByID[cardID] = AppliedContent(state: snapshotState, staleDate: snapshotStaleDate)
        } else {
            lastAppliedByID.removeValue(forKey: cardID)
        }

        metaByID[cardID] = CardRenderMeta(
            drawn: drawn,
            drawnWallMs: wallNow,
            isStaleAtDraw: effectiveStaleMs.map { wallNow >= $0 } ?? false
        )
        return Self.buildSnapshot(
            cardID: cardID,
            attributes: handle.attributes,
            state: snapshotState,
            staleDate: snapshotStaleDate,
            meta: metaByID[cardID]
        )
    }

    public func end(cardID: String, timestampSeconds: Int64) async throws {
        let handle = resolveHandle(for: cardID)
        handlesByID.removeValue(forKey: cardID)
        metaByID.removeValue(forKey: cardID)
        lastAppliedByID.removeValue(forKey: cardID)
        guard let handle else { return }
        await handle.end(timestamp: Date(timeIntervalSince1970: Double(timestampSeconds)))
    }

    public nonisolated func events() -> AsyncStream<CountdownActivityEvent> {
        AsyncStream { $0.finish() }
    }

    /// Tracks a handle seen elsewhere (`Activity.activityUpdates`) before `system.listed()` shows
    /// it.
    public func adopt(_ handle: any CountdownActivityHandleLike) {
        guard handle.isLive else { return }
        if handlesByID[handle.id] == nil {
            handlesByID[handle.id] = handle
        }
    }

    /// Drops the cached `lastAppliedByID` and draw metadata when the incoming state has a higher
    /// stamp, so the runner sees the newer push and redraws.
    public func snapshot(
        forID cardID: String,
        attributes: CountdownActivityAttributes,
        state: CountdownActivityAttributes.ContentState,
        staleDate: Date?
    ) -> CountdownCardSnapshot {
        let resolved = resolveEffectiveContent(cardID: cardID, state: state, staleDate: staleDate)
        return Self.buildSnapshot(
            cardID: cardID,
            attributes: attributes,
            state: resolved.state,
            staleDate: resolved.staleDate,
            meta: metaByID[cardID]
        )
    }

    /// For when the core actor is gone.
    public nonisolated static func snapshotWithoutMeta(
        cardID: String,
        attributes: CountdownActivityAttributes,
        state: CountdownActivityAttributes.ContentState,
        staleDate: Date?
    ) -> CountdownCardSnapshot {
        buildSnapshot(cardID: cardID, attributes: attributes, state: state, staleDate: staleDate, meta: nil)
    }

    // MARK: Private Helpers

    /// A live card of the request's account that shows the request's countdown now, its own or one
    /// moved to it.
    private func shows(_ handle: any CountdownActivityHandleLike, _ request: CountdownActivityStartRequest) -> Bool {
        handle.isLive && handle.attributes.a == request.accountTag
            && effectiveContent(for: handle).state.key(for: handle.attributes) == request.key
    }

    /// Draws Plain's own mark (an answer waiting or refused: `ContentState.p`, `t`, `f`) on the
    /// live card that shows `key`. `change` gets the content as this core last applied it and
    /// returns what to draw, or nil to leave the card alone. Sent at the card's own stamp, never
    /// ahead of the server's; a card with no stamp is left alone. Returns what was drawn.
    @discardableResult
    public func mark(
        key: String,
        accountTag: String?,
        _ change: @Sendable (CountdownActivityAttributes.ContentState) -> CountdownActivityAttributes.ContentState?
    ) async -> CountdownActivityAttributes.ContentState? {
        let candidates = Array(handlesByID.values) + system.listed().filter { handlesByID[$0.id] == nil }
        guard let handle = candidates.first(where: { handle in
            handle.isLive && handle.attributes.a == accountTag
                && effectiveContent(for: handle).state.key(for: handle.attributes) == key
        }) else { return nil }
        let current = effectiveContent(for: handle)
        guard let stamp = current.state.w, let next = change(current.state), next != current.state else { return nil }
        let cardID = handle.id
        handlesByID[cardID] = handle
        await handle.update(state: next, staleDate: current.staleDate, timestamp: Date(timeIntervalSince1970: Double(stamp)))
        guard handle.isLive else {
            handlesByID.removeValue(forKey: cardID)
            metaByID.removeValue(forKey: cardID)
            lastAppliedByID.removeValue(forKey: cardID)
            return nil
        }
        let read = handle.state
        if read.w.map({ $0 > stamp }) ?? false {
            // A newer push won: it carries no marks.
            lastAppliedByID.removeValue(forKey: cardID)
            return nil
        }
        if read != next || handle.staleDate != current.staleDate {
            lastAppliedByID[cardID] = AppliedContent(state: next, staleDate: current.staleDate)
        } else {
            lastAppliedByID.removeValue(forKey: cardID)
        }
        return next
    }

    private func resolveHandle(for cardID: String) -> (any CountdownActivityHandleLike)? {
        if let kept = handlesByID[cardID] {
            return kept
        }
        return system.listed().first(where: { $0.id == cardID })
    }

    private func effectiveContent(for handle: any CountdownActivityHandleLike) -> AppliedContent {
        resolveEffectiveContent(cardID: handle.id, state: handle.state, staleDate: handle.staleDate)
    }

    private func resolveEffectiveContent(
        cardID: String,
        state: CountdownActivityAttributes.ContentState,
        staleDate: Date?
    ) -> AppliedContent {
        guard let applied = lastAppliedByID[cardID] else {
            return AppliedContent(state: state, staleDate: staleDate)
        }
        if let readStamp = state.w, applied.state.w.map({ readStamp > $0 }) ?? true {
            lastAppliedByID.removeValue(forKey: cardID)
            metaByID.removeValue(forKey: cardID)
            return AppliedContent(state: state, staleDate: staleDate)
        }
        if state == applied.state && staleDate == applied.staleDate {
            lastAppliedByID.removeValue(forKey: cardID)
            return AppliedContent(state: state, staleDate: staleDate)
        }
        return applied
    }

    private func currentWallMs() -> UInt64 {
        clock?.wallNowMs() ?? CountdownActivityMapping.milliseconds(fromUnixSeconds: Date().timeIntervalSince1970)
    }

    private func renderCurrentRecord(
        for key: String,
        accountTag: String?,
        wallNowMs: UInt64,
        staleWallMs: UInt64?
    ) async -> CountdownRecordContent? {
        guard let recordStore else { return nil }
        let unlocked = await recordStore.isUnlocked()
        let (_, records) = await recordStore.readAll()
        let matched = records[key].flatMap {
            CountdownActivityRecord.matchesAccountTag($0.accountTag, cardAccountTag: accountTag) ? $0 : nil
        }
        return CountdownEffects.renderCard(
            record: matched,
            unlocked: unlocked,
            wallNowMs: wallNowMs,
            staleWallMs: staleWallMs
        )
    }

    private nonisolated static func buildSnapshot(
        cardID: String,
        attributes: CountdownActivityAttributes,
        state: CountdownActivityAttributes.ContentState,
        staleDate: Date?,
        meta: CardRenderMeta?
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
}
