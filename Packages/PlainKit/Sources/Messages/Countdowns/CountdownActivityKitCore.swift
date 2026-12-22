import Foundation
import PlainShared

// Testable ActivityKit adapter core in `Messages` (no `ActivityKit` import; compiles on macOS and
// iOS). Keeps every handle returned by `request` until ended or no longer live so XPC sync lag in
// `Activity<CountdownActivityAttributes>.activities` and post-`update` `activity.content` reads
// cannot cause a newly started card to vanish or an `end` call to miss and leave an orphan.

/// Abstraction over a single live ActivityKit handle (`Activity<CountdownActivityAttributes>` on
/// iOS, controllable fake in tests).
public protocol CountdownActivityHandleLike: Sendable {
    var id: String { get }
    var attributes: CountdownActivityAttributes { get }
    /// True while the activity is `.active` or `.stale`.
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

/// Abstraction over ActivityKit's system queries and start request (`ActivityAuthorizationInfo`
/// and `Activity<CountdownActivityAttributes>` on iOS, controllable fake in tests).
public protocol CountdownActivitySystemLike: Sendable {
    func areActivitiesEnabled() async -> Bool
    /// The system's current activity list, which may lag behind recent `request` calls.
    func listed() -> [any CountdownActivityHandleLike]
    func request(
        attributes: CountdownActivityAttributes,
        state: CountdownActivityAttributes.ContentState,
        staleDate: Date?
    ) throws -> any CountdownActivityHandleLike
}

/// Pure-Swift `ActivityKitLike` core shared by `SystemActivityKit` on iOS and unit tests on macOS.
///
/// Uses `CountdownActivityMapping` exclusively so `accountTag`, `isPushed`, `localStartIntentID`,
/// `endServerMs`, `zero`, and `stamp` come from persisted `attributes` (`c`, `a`, `o`) and
/// `ContentState` (`e`, `z`, `w`) and map identically after a relaunch.
///
/// `metaByID` keeps only runtime-only draw tracking (`drawn`, `drawnWallMs`, `isStaleAtDraw`),
/// which ActivityKit does not expose and Plain intentionally forgets across relaunches (§13.4
/// "The redraw rule": the first pass after relaunch redraws every live card once).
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
        // Never ask the system for a second card of the same countdown: reuse the live one.
        // `Activity.activities` lags new requests, so a pass that missed the card used to start
        // another, and another, until ActivityKit's request budget ran out.
        // A card moved in place to this countdown by a replace counts as its card too.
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

        // §13.4 Stamps / Writers: every update sends content and timestamp of the SAME stamp.
        // Never re-read a pushed card's live `content.state` and pair it with an older caller
        // timestamp; sending `content` at `content.stamp` ensures ActivityKit rejects a stale
        // write if a server push already advanced `w`, and the caller's read-back loop retries
        // with the new `(content, w)`.
        var state = CountdownActivityMapping.contentState(for: content)
        let sendStamp = content.stamp
        let currentStaleDate = effectiveContent(for: handle).staleDate
        let staleDate = CountdownActivityMapping.staleDate(forWallMs: staleWallMs) ?? currentStaleDate
        // The record this update draws, read before the write: its revision goes in the state
        // (`ContentState.d`), so a card whose record changed since its last draw (an answer
        // tapped on it) is sent a state that differs from the one it shows, at the same stamp.
        // iOS may keep showing a card sent the very same state and stamp (owner, 2026-12-18).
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

        // Read-back stamp is equal to or lower than `sendStamp`: treat the update as applied.
        // When ActivityKit's `content` lags behind `await update(...)` (returning the prior
        // stamp or stale fields), build the snapshot from the sent content and remember it until
        // the handle catches up so subsequent `liveActivities()` calls do not regress.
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

    /// Tracks an externally observed live handle (for example from `Activity.activityUpdates`)
    /// before it appears in `system.listed()`, so `liveActivities()`, `update(...)`, and `end(...)`
    /// see it immediately.
    public func adopt(_ handle: any CountdownActivityHandleLike) {
        guard handle.isLive else { return }
        if handlesByID[handle.id] == nil {
            handlesByID[handle.id] = handle
        }
    }

    /// Builds a snapshot for an ActivityKit event stream using the core's tracked draw metadata.
    /// Drops any cached `lastAppliedByID` (and stale draw metadata) when the incoming state carries
    /// a stamp higher than the cached applied update, so the runner sees the newer push and redraws.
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

    /// Fallback snapshot builder when the core actor is no longer alive (no runtime draw metadata).
    public nonisolated static func snapshotWithoutMeta(
        cardID: String,
        attributes: CountdownActivityAttributes,
        state: CountdownActivityAttributes.ContentState,
        staleDate: Date?
    ) -> CountdownCardSnapshot {
        buildSnapshot(cardID: cardID, attributes: attributes, state: state, staleDate: staleDate, meta: nil)
    }

    // MARK: Private Helpers

    /// A live card of the request's account that shows the request's countdown now (its own, or
    /// one moved to it in place by a replace).
    private func shows(_ handle: any CountdownActivityHandleLike, _ request: CountdownActivityStartRequest) -> Bool {
        handle.isLive && handle.attributes.a == request.accountTag
            && effectiveContent(for: handle).state.key(for: handle.attributes) == request.key
    }

    /// Plain's own mark on the live card that shows `key` for `accountTag` (countdown-answer-pending:
    /// an answer waiting or refused, `ContentState.p`, `t`, `f`). `change` gets the card's content as
    /// this core last applied it (ActivityKit's read-back may lag) and returns the content to draw,
    /// or nil to leave the card alone. Sent at the card's own stamp, never ahead of the server's; a
    /// card with no stamp is left alone. Through this actor, so it is ordered with the runner's own
    /// updates, whose content (built from the record) carries no marks. Returns what was drawn.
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
