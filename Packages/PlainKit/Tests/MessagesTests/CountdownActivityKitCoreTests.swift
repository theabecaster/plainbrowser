import Foundation
@testable import Messages
import MessagesCore
import PlainShared
import Testing

/// Controllable ActivityKit handle fake whose `state`/`staleDate` lag behind `update(...)` until
/// explicitly released, modeling ActivityKit's async XPC state propagation.
private final class LaggingActivityHandle: CountdownActivityHandleLike, @unchecked Sendable {
    private struct Box {
        var live = true
        var visibleState: CountdownActivityAttributes.ContentState
        var visibleStaleDate: Date?
        var pendingState: CountdownActivityAttributes.ContentState
        var pendingStaleDate: Date?
        var lagUpdates: Bool
        var updateCalls: [(state: CountdownActivityAttributes.ContentState, staleDate: Date?, timestamp: Date)] = []
        var endCalls: [Date] = []
    }

    let id: String
    let attributes: CountdownActivityAttributes
    private let lock = NSLock()
    private var box: Box

    init(
        id: String,
        attributes: CountdownActivityAttributes,
        state: CountdownActivityAttributes.ContentState,
        staleDate: Date?,
        lagUpdates: Bool
    ) {
        self.id = id
        self.attributes = attributes
        self.box = Box(
            visibleState: state,
            visibleStaleDate: staleDate,
            pendingState: state,
            pendingStaleDate: staleDate,
            lagUpdates: lagUpdates
        )
    }

    var isLive: Bool {
        lock.withLock { box.live }
    }

    var state: CountdownActivityAttributes.ContentState {
        lock.withLock { box.visibleState }
    }

    var staleDate: Date? {
        lock.withLock { box.visibleStaleDate }
    }

    var updateCallCount: Int {
        lock.withLock { box.updateCalls.count }
    }

    var endCallCount: Int {
        lock.withLock { box.endCalls.count }
    }

    func update(
        state: CountdownActivityAttributes.ContentState,
        staleDate: Date?,
        timestamp: Date
    ) async {
        lock.withLock {
            box.updateCalls.append((state: state, staleDate: staleDate, timestamp: timestamp))
            guard box.live else { return }
            if let currentW = box.pendingState.w, let sentW = state.w, currentW > sentW {
                // ActivityKit rejects an update whose timestamp/stamp is older than a newer push.
                return
            }
            box.pendingState = state
            box.pendingStaleDate = staleDate
            if !box.lagUpdates {
                box.visibleState = state
                box.visibleStaleDate = staleDate
            }
        }
    }

    func end(timestamp: Date) async {
        lock.withLock {
            box.endCalls.append(timestamp)
            box.live = false
        }
    }

    /// Simulates a server push advancing `w` ahead of local writes (immediately visible on the handle).
    func simulateNewerPush(state: CountdownActivityAttributes.ContentState, staleDate: Date?) {
        lock.withLock {
            box.pendingState = state
            box.pendingStaleDate = staleDate
            box.visibleState = state
            box.visibleStaleDate = staleDate
        }
    }

    /// Simulates a server push advancing `w` ahead of local writes while the handle's visible
    /// `state`/`staleDate` continue to lag until `releaseUpdates()` is called.
    func simulateLaggingNewerPush(state: CountdownActivityAttributes.ContentState, staleDate: Date?) {
        lock.withLock {
            box.pendingState = state
            box.pendingStaleDate = staleDate
        }
    }

    /// Publishes any pending lagging update to `state`/`staleDate`.
    func releaseUpdates() {
        lock.withLock {
            box.visibleState = box.pendingState
            box.visibleStaleDate = box.pendingStaleDate
        }
    }
}

/// Controllable ActivityKit system fake whose `listed()` lags behind `request(...)` (either for
/// `listedCallsBeforeVisible` calls or until `releaseListing()` is called).
private final class LaggingActivitySystem: CountdownActivitySystemLike, @unchecked Sendable {
    private struct Entry {
        var handle: LaggingActivityHandle
        /// `0` means visible in `listed()`; `> 0` decrements each `listed()` call; `nil` stays
        /// hidden until `releaseListing()` is called.
        var remainingLagCalls: Int?
    }

    private struct Box {
        var enabled = true
        var lagListing: Bool
        var listedCallsBeforeVisible: Int?
        var lagUpdates: Bool
        var nextID = 1
        var requestCount = 0
        var entries: [Entry] = []
    }

    private let lock = NSLock()
    private var box: Box

    init(
        lagListing: Bool = true,
        listedCallsBeforeVisible: Int? = nil,
        lagUpdates: Bool = true
    ) {
        self.box = Box(
            lagListing: lagListing,
            listedCallsBeforeVisible: listedCallsBeforeVisible,
            lagUpdates: lagUpdates
        )
    }

    func areActivitiesEnabled() async -> Bool {
        lock.withLock { box.enabled }
    }

    func listed() -> [any CountdownActivityHandleLike] {
        lock.withLock {
            var visible: [any CountdownActivityHandleLike] = []
            for idx in box.entries.indices {
                if let remaining = box.entries[idx].remainingLagCalls {
                    if remaining == 0 {
                        visible.append(box.entries[idx].handle)
                    } else {
                        let next = remaining - 1
                        box.entries[idx].remainingLagCalls = next
                        if next == 0 {
                            visible.append(box.entries[idx].handle)
                        }
                    }
                }
            }
            return visible
        }
    }

    func request(
        attributes: CountdownActivityAttributes,
        state: CountdownActivityAttributes.ContentState,
        staleDate: Date?
    ) throws -> any CountdownActivityHandleLike {
        lock.withLock {
            let id = "lag-card-\(box.nextID)"
            box.nextID += 1
            box.requestCount += 1
            let handle = LaggingActivityHandle(
                id: id,
                attributes: attributes,
                state: state,
                staleDate: staleDate,
                lagUpdates: box.lagUpdates
            )
            let lag: Int? = box.lagListing ? box.listedCallsBeforeVisible : 0
            box.entries.append(Entry(handle: handle, remainingLagCalls: lag))
            return handle
        }
    }

    /// Seeds a handle already present in the OS list (e.g. surviving a process relaunch).
    @discardableResult
    func seedListedHandle(
        id: String,
        attributes: CountdownActivityAttributes,
        state: CountdownActivityAttributes.ContentState,
        staleDate: Date?,
        lagUpdates: Bool = false
    ) -> LaggingActivityHandle {
        lock.withLock {
            let handle = LaggingActivityHandle(
                id: id,
                attributes: attributes,
                state: state,
                staleDate: staleDate,
                lagUpdates: lagUpdates
            )
            box.entries.append(Entry(handle: handle, remainingLagCalls: 0))
            return handle
        }
    }

    func releaseListing() {
        lock.withLock {
            for idx in box.entries.indices {
                box.entries[idx].remainingLagCalls = 0
            }
        }
    }

    func releaseAllUpdates() {
        let handles = lock.withLock { box.entries.map(\.handle) }
        for handle in handles {
            handle.releaseUpdates()
        }
    }

    var totalRequests: Int {
        lock.withLock { box.requestCount }
    }

    var allHandles: [LaggingActivityHandle] {
        lock.withLock { box.entries.map(\.handle) }
    }

    var liveOSHandles: [LaggingActivityHandle] {
        lock.withLock { box.entries.map(\.handle).filter(\.isLive) }
    }
}

private final class RecordedRules: @unchecked Sendable {
    private let lock = NSLock()
    private var rules: [String] = []

    func record(_ rule: String) {
        lock.withLock { rules.append(rule) }
    }

    func snapshot() -> [String] {
        lock.withLock { rules }
    }
}

@Suite(.timeLimit(.minutes(1)))
struct CountdownActivityKitCoreTests {
    private static let account = "acctA"
    private static let nowMs: UInt64 = 10_000_000

    private static let cardEndRuleSet: Set<String> = [
        CountdownEffectsRule.cardWrongAccountOrStop,
        CountdownEffectsRule.cardConversationLeft,
        CountdownEffectsRule.cardUnmatchedEnded,
        CountdownEffectsRule.cardLocalUnderPushed,
        CountdownEffectsRule.cardSecondPushed,
        CountdownEffectsRule.cardNotKept,
        CountdownEffectsRule.cardUnverifiedEnded,
        CountdownEffectsRule.cardRoomEvicted,
        CountdownEffectsRule.cardGoneForBoot,
        CountdownEffectsRule.signOutEnd,
        CountdownEffectsRule.queueClosesStop,
        CountdownEffectsRule.cantEndsCardsFirst,
    ]

    private static func ownRunningFold(
        key: String = "own-k1",
        conversationID: String = "c1",
        label: String = "Coffee soon",
        endServerMs: UInt64 = nowMs + 600_000,
        provisional: Bool = false
    ) -> CountdownFoldSnapshot {
        CountdownFoldSnapshot(
            key: key,
            conversationID: conversationID,
            messageID: "m-" + key,
            thread: "t1",
            title: "Ben",
            senderName: "Ana",
            senderAccountID: "acct-ana",
            isGroup: false,
            label: label,
            seq: provisional ? 0 : 7,
            startServerMs: nowMs - 5_000,
            endServerMs: endServerMs,
            state: .running,
            held: true,
            void: false,
            member: true,
            deleted: false,
            isMine: true,
            provisional: provisional,
            senderLeft: false,
            goingNames: [],
            isHidden: false,
            isMuted: false,
            senderBlocked: false,
            historyIncomplete: false,
            orderState: .synthetic(held: true, state: .running, endServerMs: endServerMs, answer: nil)
        )
    }

    private struct Harness {
        let clock: FakeClock
        let recordStore: FakeRecordStore
        let notifications: FakeNotificationCenter
        let system: LaggingActivitySystem
        let core: CountdownActivityKitCore
        let facts: FakeFactsSource
        let rules: RecordedRules
        let runner: CountdownEffectsRunner
        let config: CountdownEffectsConfig
    }

    private static func makeHarness(
        lagListing: Bool = true,
        listedCallsBeforeVisible: Int? = nil,
        lagUpdates: Bool = true,
        fold: CountdownFoldSnapshot? = ownRunningFold(),
        accountTag: String? = account,
        readLc: Int64 = 0,
        fullReadLc: Int64 = 0,
        nextLc: Int64 = 1
    ) -> Harness {
        let config = CountdownEffectsConfig.default
        let clock = FakeClock(serverNowMs: nowMs, sampled: true, bootSession: 1)
        let recordStore = FakeRecordStore()
        let notifications = FakeNotificationCenter(clock: clock, dueWindowMs: config.dueWindowMs)
        let system = LaggingActivitySystem(
            lagListing: lagListing,
            listedCallsBeforeVisible: listedCallsBeforeVisible,
            lagUpdates: lagUpdates
        )
        let core = CountdownActivityKitCore(system: system, clock: clock, recordStore: recordStore)
        let facts = FakeFactsSource(
            initial: CountdownFactsSnapshot(
                signedInAccountTag: accountTag,
                isForeground: true,
                readLc: readLc,
                fullReadLc: fullReadLc,
                nextLc: nextLc
            )
        )
        if let fold {
            facts.setFold(fold)
        }
        let rules = RecordedRules()
        let runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: core,
            recordStore: recordStore,
            clock: clock,
            lock: CountdownEffectLock(),
            facts: facts,
            config: config,
            scheduleBoundaryTimer: false,
            onRuleHit: { rules.record($0) }
        )
        return Harness(
            clock: clock,
            recordStore: recordStore,
            notifications: notifications,
            system: system,
            core: core,
            facts: facts,
            rules: rules,
            runner: runner,
            config: config
        )
    }

    // (a) Start then verification update while both `listed()` and `handle.state` lag:
    // the card stays live and verified, and a follow-up pass ends nothing.
    @Test func startAndVerificationUpdateStaysLiveAndVerifiedWhileSystemLags() async throws {
        let h = Self.makeHarness(lagListing: true, listedCallsBeforeVisible: nil, lagUpdates: true)
        defer { Task { await h.runner.stop() } }

        await h.runner.runPassAndWait()

        let liveAfterStart = await h.core.liveActivities()
        try #require(liveAfterStart.count == 1)
        let card = try #require(liveAfterStart.first)
        let handlesAfterStart = h.system.allHandles
        try #require(handlesAfterStart.count == 1)
        let handle = try #require(handlesAfterStart.first)
        let verifiedIDs = h.facts.localState(for: "own-k1").verifiedCardIDs
        let isVerified = verifiedIDs.contains(card.id)
        let endRulesAfterStart = h.rules.snapshot().filter { Self.cardEndRuleSet.contains($0) }

        #expect(h.system.totalRequests == 1)
        #expect(handle.isLive == true)
        #expect(handle.endCallCount == 0)
        #expect(handle.updateCallCount >= 1)
        #expect(isVerified == true)
        #expect(endRulesAfterStart.isEmpty)

        // Follow-up pass while `listed()` and `handle.state` STILL lag must end nothing.
        h.clock.advanceServer(byMs: 500)
        await h.runner.runPassAndWait()

        let liveAfterFollowUp = await h.core.liveActivities()
        try #require(liveAfterFollowUp.count == 1)
        let cardAfterFollowUp = try #require(liveAfterFollowUp.first)
        let endRulesAfterFollowUp = h.rules.snapshot().filter { Self.cardEndRuleSet.contains($0) }

        #expect(cardAfterFollowUp.id == card.id)
        #expect(h.system.totalRequests == 1)
        #expect(handle.isLive == true)
        #expect(handle.endCallCount == 0)
        #expect(endRulesAfterFollowUp.isEmpty)

        // Release both listing and update lag and run one more pass: still the exact same live card.
        h.system.releaseListing()
        h.system.releaseAllUpdates()
        await h.runner.runPassAndWait()

        let liveAfterRelease = await h.core.liveActivities()
        try #require(liveAfterRelease.count == 1)
        let cardAfterRelease = try #require(liveAfterRelease.first)
        let endRulesAfterRelease = h.rules.snapshot().filter { Self.cardEndRuleSet.contains($0) }

        #expect(cardAfterRelease.id == card.id)
        #expect(h.system.totalRequests == 1)
        #expect(handle.isLive == true)
        #expect(handle.endCallCount == 0)
        #expect(endRulesAfterRelease.isEmpty)
    }

    // (b) Exactly one card while the countdown runs (no second start while `listed()` lags for N calls).
    @Test func exactlyOneCardWhileRunningAndListLags() async throws {
        let h = Self.makeHarness(lagListing: true, listedCallsBeforeVisible: 8, lagUpdates: true)
        defer { Task { await h.runner.stop() } }

        await h.runner.runPassAndWait()
        let firstLive = await h.core.liveActivities()
        try #require(firstLive.count == 1)
        let initialCard = try #require(firstLive.first)

        for _ in 0..<3 {
            h.clock.advanceServer(byMs: 1_000)
            await h.runner.runPassAndWait()
            let currentLive = await h.core.liveActivities()
            try #require(currentLive.count == 1)
            let currentCard = try #require(currentLive.first)
            #expect(currentCard.id == initialCard.id)
            #expect(h.system.totalRequests == 1)
            #expect(h.system.liveOSHandles.count == 1)
        }

        // Once the list catches up, `liveActivities()` deduplicates by ID and keeps exactly one card.
        h.system.releaseListing()
        await h.runner.runPassAndWait()

        let finalLive = await h.core.liveActivities()
        try #require(finalLive.count == 1)
        let finalCard = try #require(finalLive.first)
        #expect(finalCard.id == initialCard.id)
        #expect(h.system.totalRequests == 1)
        #expect(h.system.liveOSHandles.count == 1)
    }

    // (c1) Zero then past settle window ends the card via the kept handle even while `listed()` lags.
    @Test func zeroAndPastSettleEndsCardWhileListLags() async throws {
        let endMs = Self.nowMs + 600_000
        let h = Self.makeHarness(
            lagListing: true,
            listedCallsBeforeVisible: nil,
            lagUpdates: true,
            fold: Self.ownRunningFold(endServerMs: endMs)
        )
        defer { Task { await h.runner.stop() } }

        await h.runner.runPassAndWait()
        let startedHandles = h.system.allHandles
        try #require(startedHandles.count == 1)
        let handle = try #require(startedHandles.first)
        #expect(handle.isLive == true)

        // At zero (inside settle window): card stays live with zero = true.
        h.clock.advanceServer(byMs: 600_000)
        await h.runner.runPassAndWait()
        let liveAtZero = await h.core.liveActivities()
        try #require(liveAtZero.count == 1)
        let zeroCard = try #require(liveAtZero.first)
        #expect(zeroCard.content.zero == true)
        #expect(handle.isLive == true)

        // Past settle window (while `listed()` still returns empty): card ends via kept handle.
        h.clock.advanceServer(byMs: h.config.settleAfterMs + 1_000)
        await h.runner.runPassAndWait()

        let liveAfterSettle = await h.core.liveActivities()
        #expect(liveAfterSettle.isEmpty)
        #expect(h.system.liveOSHandles.isEmpty)
        #expect(handle.isLive == false)
        #expect(handle.endCallCount == 1)
    }

    // (c2) Cancel ends the card via the kept handle even while `listed()` still lags.
    @Test func cancelEndsCardWhileListLags() async throws {
        let h = Self.makeHarness(lagListing: true, listedCallsBeforeVisible: nil, lagUpdates: true)
        defer { Task { await h.runner.stop() } }

        await h.runner.runPassAndWait()
        let handles = h.system.allHandles
        try #require(handles.count == 1)
        let handle = try #require(handles.first)
        #expect(handle.isLive == true)

        h.facts.mutate { snap in
            guard var fold = snap.foldsByKey["own-k1"] else { return }
            fold.state = .cancelled
            fold.orderState.fold.state = .cancelled
            snap.foldsByKey["own-k1"] = fold
        }
        await h.runner.runPassAndWait()

        let liveAfterCancel = await h.core.liveActivities()
        #expect(liveAfterCancel.isEmpty)
        #expect(h.system.liveOSHandles.isEmpty)
        #expect(handle.isLive == false)
        #expect(handle.endCallCount == 1)
    }

    // (c3) Delete / remove ends the card via the kept handle even while `listed()` still lags.
    @Test func deleteEndsCardWhileListLags() async throws {
        let h = Self.makeHarness(lagListing: true, listedCallsBeforeVisible: nil, lagUpdates: true)
        defer { Task { await h.runner.stop() } }

        await h.runner.runPassAndWait()
        let handles = h.system.allHandles
        try #require(handles.count == 1)
        let handle = try #require(handles.first)
        #expect(handle.isLive == true)

        h.facts.mutate { snap in
            snap.foldsByKey.removeValue(forKey: "own-k1")
            snap.deletedKeys.insert("own-k1")
        }
        await h.runner.runPassAndWait()

        let liveAfterDelete = await h.core.liveActivities()
        #expect(liveAfterDelete.isEmpty)
        #expect(h.system.liveOSHandles.isEmpty)
        #expect(handle.isLive == false)
        #expect(handle.endCallCount == 1)
    }

    // (c4) Sign-out ends the card via the kept handle even while `listed()` still lags.
    @Test func signOutEndsCardWhileListLags() async throws {
        let h = Self.makeHarness(lagListing: true, listedCallsBeforeVisible: nil, lagUpdates: true)
        defer { Task { await h.runner.stop() } }

        await h.runner.runPassAndWait()
        let handles = h.system.allHandles
        try #require(handles.count == 1)
        let handle = try #require(handles.first)
        #expect(handle.isLive == true)

        await h.runner.handleSignOut(accountTag: Self.account)
        h.facts.mutate { snap in
            snap.signedInAccountTag = nil
            snap.accountIdentity = .signedOut
            snap.foldsByKey.removeAll()
        }
        await h.runner.runPassAndWait()
        let settled = await h.runner.waitUntilSettled(within: 10)
        #expect(settled == true)

        let liveAfterSignOut = await h.core.liveActivities()
        #expect(liveAfterSignOut.isEmpty)
        #expect(h.system.liveOSHandles.isEmpty)
        #expect(handle.isLive == false)
        #expect(handle.endCallCount == 1)
    }

    // (d) Relaunch with orphan activities (local, pushed, and wrong-account) whose countdowns are
    // not running: after the first full read pass, zero handles remain live.
    @Test func relaunchSweepsOrphanActivitiesAfterFirstFullRead() async throws {
        let h = Self.makeHarness(
            lagListing: false,
            lagUpdates: false,
            fold: nil,
            accountTag: Self.account,
            readLc: 0,
            fullReadLc: 0,
            nextLc: 1
        )
        defer { Task { await h.runner.stop() } }

        let endSeconds = CountdownActivityMapping.unixSeconds(fromMilliseconds: Self.nowMs + 600_000)
        let stale = Date(timeIntervalSince1970: endSeconds)

        let orphanLocal = h.system.seedListedHandle(
            id: "orphan-local-card",
            attributes: CountdownActivityAttributes(
                c: "orphan-local-key",
                a: Self.account,
                o: CountdownActivityAttributes.localOrigin(startIntentID: "prev-boot-intent")
            ),
            state: CountdownActivityAttributes.ContentState(e: endSeconds, z: 0, w: 100),
            staleDate: stale
        )
        let orphanPushed = h.system.seedListedHandle(
            id: "orphan-pushed-card",
            attributes: CountdownActivityAttributes(
                c: "orphan-pushed-key",
                a: Self.account,
                o: CountdownActivityAttributes.originPushed
            ),
            state: CountdownActivityAttributes.ContentState(e: endSeconds, z: 0, w: 200),
            staleDate: stale
        )
        let orphanOtherAccount = h.system.seedListedHandle(
            id: "orphan-other-acct-card",
            attributes: CountdownActivityAttributes(
                c: "orphan-other-key",
                a: "acctOther",
                o: CountdownActivityAttributes.originPushed
            ),
            state: CountdownActivityAttributes.ContentState(e: endSeconds, z: 0, w: 300),
            staleDate: stale
        )

        // Simulate the first full queue read advancing `fullReadLc` past `seenLc`.
        h.facts.setCatchUpHandler { snap in
            let target = snap.nextLc
            snap.readLc = max(snap.readLc, target)
            snap.fullReadLc = max(snap.fullReadLc, target)
            snap.nextLc = max(snap.nextLc, target + 1)
            return true
        }

        await h.runner.handleLaunch()
        // A guard against a hang, never a measurement (docs/testing.md: 30 s for our own
        // pipelines). Unlike the other bounded waits here, which follow `runPassAndWait()`, this
        // one holds the whole launch pass (three card ends and the catch-up read): in a loaded,
        // parallel MessagesTests run this suite's tests took 20-35 s each and the 10 s it had ran
        // out with the pass still going (flakes-5 jobB 2/5, jobC 3/8; flakes-6).
        let settled = await h.runner.waitUntilSettled(within: 30)
        #expect(settled == true)

        let liveAfterLaunch = await h.core.liveActivities()
        #expect(liveAfterLaunch.isEmpty)
        #expect(h.system.liveOSHandles.isEmpty)
        #expect(orphanLocal.isLive == false)
        #expect(orphanLocal.endCallCount == 1)
        #expect(orphanPushed.isLive == false)
        #expect(orphanPushed.endCallCount == 1)
        #expect(orphanOtherAccount.isLive == false)
        #expect(orphanOtherAccount.endCallCount == 1)
        #expect(h.facts.catchUpRequests >= 1)
    }

    // (e) A newer pushed stamp than the sent stamp is reported not applied (returns the pushed
    // snapshot with the higher stamp and preserves the prior draw metadata).
    @Test func newerPushedStampIsReportedNotApplied() async throws {
        let clock = FakeClock(serverNowMs: Self.nowMs, sampled: true, bootSession: 1)
        let recordStore = FakeRecordStore()
        let key = "pushed-k1"

        let initialRecord = CountdownRecordContent(
            rev: 1,
            accountTag: Self.account,
            key: key,
            conversationID: "c1",
            messageID: "m1",
            words: .full,
            label: "Before",
            senderName: "Ana",
            startServerMs: Self.nowMs - 5_000,
            selection: nil,
            buttons: true,
            serverMinusWallMs: 0,
            goingNames: [],
            isMine: false
        )
        try await recordStore.write(revCounter: 1, records: [key: initialRecord])

        let system = LaggingActivitySystem(lagListing: false, lagUpdates: false)
        let initialEndMs = Self.nowMs + 600_000
        let pushedEndMs = Self.nowMs + 900_000
        let handle = system.seedListedHandle(
            id: "pushed-card-1",
            attributes: CountdownActivityAttributes(
                c: key,
                a: Self.account,
                o: CountdownActivityAttributes.originPushed
            ),
            state: CountdownActivityAttributes.ContentState(
                e: CountdownActivityMapping.unixSeconds(fromMilliseconds: initialEndMs),
                z: 0,
                w: 500
            ),
            staleDate: CountdownActivityMapping.staleDate(forWallMs: initialEndMs)
        )
        let core = CountdownActivityKitCore(system: system, clock: clock, recordStore: recordStore)

        // First update at stamp 500 succeeds and records draw metadata for "Before".
        let firstSnapOpt = try await core.update(
            cardID: handle.id,
            content: CountdownCardContent(endServerMs: initialEndMs, zero: false, stamp: 500),
            staleWallMs: initialEndMs,
            timestampSeconds: 500
        )
        let firstSnap = try #require(firstSnapOpt)
        #expect(firstSnap.content.stamp == 500)
        #expect(firstSnap.drawn?.label == "Before")

        // Record changes to "After", while a newer server push advances `w` to 505 and `e` to +5 min.
        var updatedRecord = initialRecord
        updatedRecord.rev = 2
        updatedRecord.label = "After"
        try await recordStore.write(revCounter: 2, records: [key: updatedRecord])
        handle.simulateNewerPush(
            state: CountdownActivityAttributes.ContentState(
                e: CountdownActivityMapping.unixSeconds(fromMilliseconds: pushedEndMs),
                z: 0,
                w: 505
            ),
            staleDate: CountdownActivityMapping.staleDate(forWallMs: pushedEndMs)
        )

        // Sending an older stamp (500) must report the newer pushed stamp (505) and NOT overwrite `metaByID`.
        let rejectedSnapOpt = try await core.update(
            cardID: handle.id,
            content: CountdownCardContent(endServerMs: initialEndMs, zero: false, stamp: 500),
            staleWallMs: initialEndMs,
            timestampSeconds: 500
        )
        let rejectedSnap = try #require(rejectedSnapOpt)
        #expect(rejectedSnap.content.stamp == 505)
        #expect(rejectedSnap.appliedStamp == 505)
        #expect(rejectedSnap.content.endServerMs == pushedEndMs)
        #expect(rejectedSnap.drawn?.label == "Before")
    }

    // (f) When a handle lags at 500 while a newer push at 505 already won on the system, a local
    // update at 503 is rejected by the system yet looks applied while lagging. Once the handle
    // catches up to 505, `liveActivities()` and `snapshot(...)` drop `lastAppliedByID` (and stale
    // draw metadata) and report stamp 505 so the runner redraws.
    @Test func laggingRejectedUpdateDropsCachedAppliedWhenHandleCatchesUpToNewerPush() async throws {
        let clock = FakeClock(serverNowMs: Self.nowMs, sampled: true, bootSession: 1)
        let recordStore = FakeRecordStore()
        let key = "pushed-lag-k1"

        let record = CountdownRecordContent(
            rev: 1,
            accountTag: Self.account,
            key: key,
            conversationID: "c1",
            messageID: "m1",
            words: .full,
            label: "Coffee",
            senderName: "Ana",
            startServerMs: Self.nowMs - 5_000,
            selection: nil,
            buttons: true,
            serverMinusWallMs: 0,
            goingNames: [],
            isMine: false
        )
        try await recordStore.write(revCounter: 1, records: [key: record])

        let system = LaggingActivitySystem(lagListing: false, lagUpdates: true)
        let initialEndMs = Self.nowMs + 600_000
        let pushedEndMs = Self.nowMs + 900_000
        let initialState = CountdownActivityAttributes.ContentState(
            e: CountdownActivityMapping.unixSeconds(fromMilliseconds: initialEndMs),
            z: 0,
            w: 500
        )
        let initialStale = CountdownActivityMapping.staleDate(forWallMs: initialEndMs)
        let handle = system.seedListedHandle(
            id: "pushed-lag-card-1",
            attributes: CountdownActivityAttributes(
                c: key,
                a: Self.account,
                o: CountdownActivityAttributes.originPushed
            ),
            state: initialState,
            staleDate: initialStale,
            lagUpdates: true
        )
        let core = CountdownActivityKitCore(system: system, clock: clock, recordStore: recordStore)

        // A newer push at 505 won on the system, while the handle's read-back still lags at 500.
        let pushedState = CountdownActivityAttributes.ContentState(
            e: CountdownActivityMapping.unixSeconds(fromMilliseconds: pushedEndMs),
            z: 0,
            w: 505
        )
        let pushedStale = CountdownActivityMapping.staleDate(forWallMs: pushedEndMs)
        handle.simulateLaggingNewerPush(state: pushedState, staleDate: pushedStale)

        // Local update at 503 is rejected by the system (505 > 503), yet looks applied while
        // `handle.state` lags at 500 and is cached in `lastAppliedByID`.
        let appliedSnapOpt = try await core.update(
            cardID: handle.id,
            content: CountdownCardContent(endServerMs: initialEndMs, zero: false, stamp: 503),
            staleWallMs: initialEndMs,
            timestampSeconds: 503
        )
        let appliedSnap = try #require(appliedSnapOpt)
        #expect(appliedSnap.content.stamp == 503)
        #expect(appliedSnap.drawn?.label == "Coffee")

        let laggingLive = await core.liveActivities()
        try #require(laggingLive.count == 1)
        let laggingCard = try #require(laggingLive.first)
        #expect(laggingCard.content.stamp == 503)

        // A lagging snapshot at 500 does not regress from the cached 503 state.
        let laggingEventSnap = await core.snapshot(
            forID: handle.id,
            attributes: handle.attributes,
            state: initialState,
            staleDate: initialStale
        )
        #expect(laggingEventSnap.content.stamp == 503)

        // Once the handle catches up and releases to 505, `liveActivities()` must drop
        // `lastAppliedByID` (and the rejected update's draw metadata) and report stamp 505.
        handle.releaseUpdates()
        let caughtUpLive = await core.liveActivities()
        try #require(caughtUpLive.count == 1)
        let caughtUpCard = try #require(caughtUpLive.first)
        #expect(caughtUpCard.content.stamp == 505)
        #expect(caughtUpCard.appliedStamp == 505)
        #expect(caughtUpCard.content.endServerMs == pushedEndMs)
        #expect(caughtUpCard.drawn == nil)

        // Likewise, a content-update event snapshot carrying a stamp higher than a cached applied
        // update must drop `lastAppliedByID` and report the newer stamp so the runner redraws.
        let nextEndMs = Self.nowMs + 1_200_000
        let nextPushedState = CountdownActivityAttributes.ContentState(
            e: CountdownActivityMapping.unixSeconds(fromMilliseconds: nextEndMs),
            z: 0,
            w: 510
        )
        let nextPushedStale = CountdownActivityMapping.staleDate(forWallMs: nextEndMs)
        handle.simulateLaggingNewerPush(state: nextPushedState, staleDate: nextPushedStale)

        let secondAppliedOpt = try await core.update(
            cardID: handle.id,
            content: CountdownCardContent(endServerMs: pushedEndMs, zero: false, stamp: 508),
            staleWallMs: pushedEndMs,
            timestampSeconds: 508
        )
        let secondApplied = try #require(secondAppliedOpt)
        #expect(secondApplied.content.stamp == 508)

        let eventSnap = await core.snapshot(
            forID: handle.id,
            attributes: handle.attributes,
            state: nextPushedState,
            staleDate: nextPushedStale
        )
        #expect(eventSnap.content.stamp == 510)
        #expect(eventSnap.appliedStamp == 510)
        #expect(eventSnap.content.endServerMs == nextEndMs)
        #expect(eventSnap.drawn == nil)
    }

    // (g) A pushed activity arriving through `activityUpdates` before `Activity.activities` lists
    // it is adopted into `handlesByID`, so `liveActivities()` reports it live and `end(cardID:)`
    // ends it rather than missing and leaving an orphan or wrong-account card behind.
    @Test func adoptedUnlistedHandleIsReportedLiveAndEnded() async throws {
        let clock = FakeClock(serverNowMs: Self.nowMs, sampled: true, bootSession: 1)
        let recordStore = FakeRecordStore()
        let system = LaggingActivitySystem(lagListing: true, listedCallsBeforeVisible: nil, lagUpdates: false)
        let core = CountdownActivityKitCore(system: system, clock: clock, recordStore: recordStore)

        let endMs = Self.nowMs + 600_000
        let unlistedHandle = LaggingActivityHandle(
            id: "pushed-unlisted-card-1",
            attributes: CountdownActivityAttributes(
                c: "orphan-pushed-unlisted-k1",
                a: "acctOther",
                o: CountdownActivityAttributes.originPushed
            ),
            state: CountdownActivityAttributes.ContentState(
                e: CountdownActivityMapping.unixSeconds(fromMilliseconds: endMs),
                z: 0,
                w: 700
            ),
            staleDate: CountdownActivityMapping.staleDate(forWallMs: endMs),
            lagUpdates: false
        )

        // System listing does not contain the pushed handle yet.
        let beforeAdopt = await core.liveActivities()
        #expect(beforeAdopt.isEmpty)

        await core.adopt(unlistedHandle)

        let afterAdopt = await core.liveActivities()
        try #require(afterAdopt.count == 1)
        let adoptedCard = try #require(afterAdopt.first)
        #expect(adoptedCard.id == unlistedHandle.id)
        #expect(adoptedCard.key == "orphan-pushed-unlisted-k1")
        #expect(adoptedCard.accountTag == "acctOther")
        #expect(adoptedCard.isPushed == true)
        #expect(adoptedCard.content.stamp == 700)

        try await core.end(cardID: unlistedHandle.id, timestampSeconds: 700 + CountdownChoices.endStampOffsetSeconds)

        let afterEnd = await core.liveActivities()
        #expect(afterEnd.isEmpty)
        #expect(unlistedHandle.isLive == false)
        #expect(unlistedHandle.endCallCount == 1)
    }

    // Owner, 2026-12-15 (countdown replace in place): a card moved in place to countdown B (its
    // content's `k`) is B's card. A start for B reuses it, never a second request; an update keeps
    // the pointer; the snapshot names B and remembers the key it started for.
    @Test func aCardMovedInPlaceIsTheNewCountdownsCard() async throws {
        let clock = FakeClock(serverNowMs: Self.nowMs, sampled: true, bootSession: 1)
        let system = LaggingActivitySystem(lagListing: false, lagUpdates: false)
        let core = CountdownActivityKitCore(system: system, clock: clock, recordStore: FakeRecordStore())
        let endMs = Self.nowMs + 600_000
        let handle = LaggingActivityHandle(
            id: "moved-card",
            attributes: CountdownActivityAttributes(c: "key-A", a: Self.account, o: CountdownActivityAttributes.originPushed),
            state: CountdownActivityAttributes.ContentState(
                e: CountdownActivityMapping.unixSeconds(fromMilliseconds: endMs), z: 0, w: 700, k: "key-B"
            ),
            staleDate: CountdownActivityMapping.staleDate(forWallMs: endMs),
            lagUpdates: false
        )
        await core.adopt(handle)
        let live = await core.liveActivities()
        #expect(live.map(\.key) == ["key-B"])
        #expect(live.first?.startKey == "key-A")
        #expect(live.first?.content.shownKey == "key-B")

        let reused = try await core.start(CountdownActivityStartRequest(
            accountTag: Self.account, key: "key-B", endServerMs: endMs, staleWallMs: endMs, initialStamp: 800
        ))
        #expect(reused.id == "moved-card")
        #expect(system.totalRequests == 0)
        // Another account's start never takes it.
        _ = try await core.start(CountdownActivityStartRequest(
            accountTag: "acctOther", key: "key-B", endServerMs: endMs, staleWallMs: endMs, initialStamp: 800
        ))
        #expect(system.totalRequests == 1)

        var content = try #require(live.first?.content)
        content.endServerMs = endMs + 60_000
        content.stamp = 701
        let updated = try await core.update(cardID: "moved-card", content: content, staleWallMs: endMs + 60_000, timestampSeconds: 701)
        #expect(updated?.key == "key-B")
        #expect(handle.state.k == "key-B")
    }

    // An answer tapped on a card (owner, 2026-12-18: In on a locked phone was taken, the card
    // never showed it): the card's record changes, and the redraw at the card's own stamp must send
    // a content state that differs from the one the card shows, each time the answer changes.
    @Test func aRedrawAfterAnAnswerSendsANewContentState() async throws {
        let clock = FakeClock(serverNowMs: Self.nowMs, sampled: true, bootSession: 1)
        let system = LaggingActivitySystem(lagListing: false, lagUpdates: false)
        let records = FakeRecordStore()
        let core = CountdownActivityKitCore(system: system, clock: clock, recordStore: records)
        let endMs = Self.nowMs + 600_000
        let pushed = CountdownActivityAttributes.ContentState(e: CountdownActivityMapping.unixSeconds(fromMilliseconds: endMs), z: 0, w: 700)
        let handle = LaggingActivityHandle(
            id: "friends-card",
            attributes: CountdownActivityAttributes(c: "key-A", a: Self.account, o: CountdownActivityAttributes.originPushed),
            state: pushed,
            staleDate: CountdownActivityMapping.staleDate(forWallMs: endMs),
            lagUpdates: false
        )
        await core.adopt(handle)
        func write(_ answer: CountdownAnswer?) async throws {
            try await records.update { rev, all in
                rev += 1
                all["key-A"] = CountdownRecordContent(
                    rev: rev, accountTag: Self.account, key: "key-A", conversationID: "c", messageID: "m",
                    words: .full, label: "Dinner", senderName: "Ana", startServerMs: Self.nowMs,
                    selection: answer, buttons: true, serverMinusWallMs: 0, goingNames: [], isMine: false
                )
            }
        }
        let content = try #require(await core.liveActivities().first?.content)
        var shown = [handle.state]
        for answer in [nil, CountdownAnswer.going, .late, .going] as [CountdownAnswer?] {
            try await write(answer)
            let drawn = try await core.update(cardID: "friends-card", content: content, staleWallMs: endMs, timestampSeconds: content.stamp)
            #expect(drawn?.drawn?.selection == answer)
            // Same stamp and fields as the server's: only the drawn record's revision differs.
            #expect(handle.state.w == 700 && handle.state.e == pushed.e && handle.state.z == pushed.z)
            #expect(!shown.contains(handle.state))
            shown.append(handle.state)
        }
        // The snapshot the runner reads is the server's content, the mark left out.
        #expect(try #require(await core.liveActivities().first).content == content)
        // A server push at a newer stamp (no mark) wins over the marked redraw, and Plain's next
        // redraw at that stamp marks it again.
        var newer = pushed
        newer.w = 701
        handle.simulateNewerPush(state: newer, staleDate: CountdownActivityMapping.staleDate(forWallMs: endMs))
        let live = try #require(await core.liveActivities().first)
        #expect(live.appliedStamp == 701 && handle.state.d == nil)
        let redrawn = try await core.update(cardID: "friends-card", content: live.content, staleWallMs: endMs, timestampSeconds: 701)
        #expect(redrawn?.drawn?.selection == .going)
        #expect(handle.state.w == 701 && handle.state.d == shown.last?.d)
    }

    /// A card answer's wait (countdown-answer-pending) is drawn at the card's own stamp, through
    /// the core so it is ordered with the runner's updates; a lagging read-back still gives the
    /// next mark the content last drawn, and the runner's next update (from the record) clears it.
    @Test func anAnswersMarkIsDrawnAtTheCardsStampAndTheRecordClearsIt() async throws {
        let clock = FakeClock(serverNowMs: Self.nowMs, sampled: true, bootSession: 1)
        let system = LaggingActivitySystem(lagListing: false, lagUpdates: false)
        let records = FakeRecordStore()
        let core = CountdownActivityKitCore(system: system, clock: clock, recordStore: records)
        let endMs = Self.nowMs + 600_000
        let pushed = CountdownActivityAttributes.ContentState(e: CountdownActivityMapping.unixSeconds(fromMilliseconds: endMs), z: 0, w: 700)
        let handle = LaggingActivityHandle(
            id: "friends-card",
            attributes: CountdownActivityAttributes(c: "key-A", a: Self.account, o: CountdownActivityAttributes.originPushed),
            state: pushed,
            staleDate: CountdownActivityMapping.staleDate(forWallMs: endMs),
            lagUpdates: true
        )
        await core.adopt(handle)
        let marked = await core.mark(key: "key-A", accountTag: Self.account) { CountdownCardPending.pending($0, answer: "late", since: 1) }
        #expect(marked?.p == "late" && marked?.w == 700)
        #expect(handle.updateCallCount == 1)
        // The read-back lags: the next mark still sees the wait.
        let seen = await core.mark(key: "key-A", accountTag: Self.account) { $0.p == "late" ? CountdownCardPending.settled($0) : nil }
        #expect(seen?.p == nil && handle.updateCallCount == 2)
        // Another account's card, or one with no stamp, is left alone.
        #expect(await core.mark(key: "key-A", accountTag: "other") { CountdownCardPending.pending($0, answer: "in", since: 1) } == nil)
        _ = await core.mark(key: "key-A", accountTag: Self.account) { CountdownCardPending.pending($0, answer: "in", since: 2) }
        handle.releaseUpdates()
        try await records.update { rev, all in
            rev += 1
            all["key-A"] = CountdownRecordContent(
                rev: rev, accountTag: Self.account, key: "key-A", conversationID: "c", messageID: "m",
                words: .full, label: "Dinner", senderName: "Ana", startServerMs: Self.nowMs,
                selection: .going, buttons: true, serverMinusWallMs: 0, goingNames: [], isMine: false
            )
        }
        let content = try #require(await core.liveActivities().first?.content)
        _ = try await core.update(cardID: "friends-card", content: content, staleWallMs: endMs, timestampSeconds: content.stamp)
        handle.releaseUpdates()
        #expect(handle.state.p == nil && handle.state.t == nil && handle.state.w == 700, "the record's draw carries no wait")
    }

    // Old builds (b68 to b76) decode the content state with no `k`: their decoder must read a
    // state that carries one, and this build must read theirs.
    @Test func theContentStatePointerIsSafeAcrossBuilds() throws {
        struct OldContentState: Codable {
            var e: Double
            var z: Int?
            var w: Int64?
            enum CodingKeys: String, CodingKey { case e, z, w }
            init(from decoder: any Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                e = try c.decode(Double.self, forKey: .e)
                z = try c.decodeIfPresent(Int.self, forKey: .z)
                w = try c.decodeIfPresent(Int64.self, forKey: .w)
            }
        }
        let pushed = Data(#"{"e":1796401200,"z":0,"w":1796400000,"k":"2IjN394M6ZDurAcUIrF4gA"}"#.utf8)
        let old = try JSONDecoder().decode(OldContentState.self, from: pushed)
        #expect(old.e == 1796401200 && old.w == 1796400000)
        let new = try JSONDecoder().decode(CountdownActivityAttributes.ContentState.self, from: pushed)
        #expect(new.k == "2IjN394M6ZDurAcUIrF4gA")
        let attributes = CountdownActivityAttributes(c: "first", a: "acct", o: "p")
        #expect(new.key(for: attributes) == "2IjN394M6ZDurAcUIrF4gA")
        // A pointer of the wrong shape, or empty, is ignored: the card shows its own countdown.
        for bad in [#"{"e":1,"k":5}"#, #"{"e":1,"k":""}"#, #"{"e":1,"k":null}"#, #"{"e":1}"#] {
            let state = try JSONDecoder().decode(CountdownActivityAttributes.ContentState.self, from: Data(bad.utf8))
            #expect(state.k == nil)
            #expect(state.key(for: attributes) == "first")
        }
        // A card with no pointer encodes none (what the app writes for its own countdown's card).
        let plain = CountdownActivityMapping.contentState(for: CountdownCardContent(endServerMs: 1_000, zero: false, stamp: 1))
        let json = String(decoding: try JSONEncoder().encode(plain), as: UTF8.self)
        #expect(!json.contains("\"k\""))
        #expect(!json.contains("\"d\""))
        // The draw mark: read when it is a number, ignored otherwise; old builds read past it.
        let marked = Data(#"{"e":1796401200,"z":0,"w":1796400000,"d":7}"#.utf8)
        #expect(try JSONDecoder().decode(CountdownActivityAttributes.ContentState.self, from: marked).d == 7)
        #expect(try JSONDecoder().decode(OldContentState.self, from: marked).w == 1796400000)
        let wrong = Data(#"{"e":1,"d":"x"}"#.utf8)
        #expect(try JSONDecoder().decode(CountdownActivityAttributes.ContentState.self, from: wrong).d == nil)
    }
}
