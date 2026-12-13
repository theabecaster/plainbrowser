import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import Testing

/// End-to-end integration tests driving the real `MessagesEngine` + `EngineCountdownFacts` +
/// `CountdownEffectsRunner` + `CountdownAccountEffectsStore` with deterministic port fakes
/// (build/l2-design-plan.md §5.2, §5.6).
@Suite(.serialized, .timeLimit(.minutes(3))) struct CountdownEffectsIntegrationTests {
    private func makePerson(
        _ name: String, server: FakeServer, directory: URL? = nil
    ) async throws -> (device: TestDevice, secrets: InMemorySecretStore) {
        let secrets = InMemorySecretStore()
        let device = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: secrets,
            directory: directory, sleep: CountdownEngineTests.fastSleep
        )
        try await device.signUp(name: name, handle: name)
        await device.engine.setActive(true)
        try await eventually("stream") {
            let conn = await device.probe.connection
            return conn == .connected
        }
        return (device, secrets)
    }

    private func makeGroup(of ana: TestDevice, with others: [TestDevice]) async throws -> String {
        var ids = [String]()
        for d in others {
            let id = await d.accountID
            ids.append(id)
            _ = try await ana.engine.openConversation(withAccount: id)
        }
        let group = try await ana.engine.createGroup(name: "Game night", memberAccountIDs: ids)
        for d in others {
            try await eventually("group arrives") {
                let convs = await d.probe.conversations
                return convs.contains { $0.id == group }
            }
        }
        return group
    }

    private func sendCountdown(_ d: TestDevice, _ text: String, seconds: Int, in conversation: String) async -> String {
        let now = await d.engine.nowMs
        let id = Identifiers.makeClientID(nowMs: now).uuidString
        let countdown = OutgoingCountdown(durationS: seconds, words: "\(seconds / 60) min", emptyText: "On in \(seconds / 60) min")
        await d.engine.send(OutgoingMessage(text: text, countdown: countdown), id: id, sentAt: Date(), conversationID: conversation)
        return id
    }

    private func countdown(_ d: TestDevice, _ id: String, in conversation: String) async -> MessageCountdown? {
        let items = await d.engine.messages(conversationID: conversation, limit: 200).items
        return items.first { $0.id == id }?.countdown
    }

    /// Real engine + `EngineCountdownFacts` + `CountdownEffectsRunner` + port fakes:
    /// 1. Countdown arrives -> In arms reminder with 3-part ID `countdown.<accountTag>.<key>` and
    ///    starts local Live Activity card + writes App Group record.
    /// 2. Can't removes pending reminder at once, ends the live card, and deletes the record.
    /// 3. Real `engine.signOut()` removes every reminder (3-part and legacy 2-part), card, and
    ///    App Group record for that account and closes `signOutOpen`.
    @Test func arriveArmCantAndSignOutCleanThroughRealEngineAndRunner() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-int-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let effectsStore = CountdownAccountEffectsStore(storeDirectory: benDir)
        let facts = EngineCountdownFacts(
            engine: ben.engine,
            effectsStore: effectsStore,
            clock: clock,
            isForeground: { true }
        )
        let lock = CountdownEffectLock()
        let runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore,
            clock: clock,
            lock: lock,
            facts: facts,
            scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(runner)

        // 1. Countdown #1 arrives on Ben -> In arms 3-part reminder + starts verified local card.
        let id1 = await sendCountdown(ana, "Dinner", seconds: 600, in: group)
        try await eventually("countdown 1 reaches Ben") {
            let item = await countdown(ben, id1, in: group)
            return item?.phase == .running
        }
        let cd1Raw = await countdown(ben, id1, in: group)
        let cd1 = try #require(cd1Raw)
        let key1 = cd1.key
        #expect(!key1.isEmpty)

        await runner.handleAnswer(.going, for: key1, fromRow: false)
        await runner.waitUntilIdle()

        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, readingFrom: benPair.secrets))
        let expectedID1 = CountdownNotifications.reminderID(accountTag: benTag, key: key1)

        let pending1 = notifications.pendingSnapshot()
        #expect(pending1.count == 1)
        #expect(pending1.first?.id == expectedID1)
        #expect(pending1.first?.accountTag == benTag)
        #expect(pending1.first?.key == key1)
        #expect(pending1.first?.body == "ana: Dinner")

        let cards1 = activityKit.liveSnapshot()
        #expect(cards1.count == 1)
        #expect(cards1.first?.key == key1 && cards1.first?.accountTag == benTag)
        #expect(recordStore.record(for: key1)?.label == "Dinner")
        let afterIn = await countdown(ben, id1, in: group)
        #expect(afterIn?.myAnswer == CountdownAnswer.going)

        // 2. Can't removes the pending reminder at once, ends the live card, and clears the record.
        await runner.handleCant(key: key1, fromRow: false)
        await runner.waitUntilIdle()

        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(recordStore.record(for: key1) == nil)
        let afterCant = await countdown(ben, id1, in: group)
        #expect(afterCant?.myAnswer == CountdownAnswer.out)

        // 3. Countdown #2 arrives -> armed with 3-part ID + live card + legacy 2-part notification;
        //    real `ben.engine.signOut()` clears everything of Ben's account and closes `signOutOpen`.
        let id2 = await sendCountdown(ana, "Leave now", seconds: 600, in: group)
        try await eventually("countdown 2 reaches Ben") {
            let item = await countdown(ben, id2, in: group)
            return item?.phase == .running
        }
        let cd2Raw = await countdown(ben, id2, in: group)
        let cd2 = try #require(cd2Raw)
        let key2 = cd2.key

        await runner.handleAnswer(.going, for: key2, fromRow: false)
        await runner.waitUntilIdle()

        let expectedID2 = CountdownNotifications.reminderID(accountTag: benTag, key: key2)
        #expect(notifications.pendingSnapshot().map(\CountdownRequestSnapshot.id) == [expectedID2])
        #expect(activityKit.liveSnapshot().count == 1)
        #expect(recordStore.record(for: key2)?.label == "Leave now")

        // Seed a legacy 2-part notification too so sign-out proves pre-L2 cleanup.
        try await notifications.add(CountdownReminderPayload(
            id: "countdown.legacyOld", key: "legacyOld", accountTag: "", fireServerMs: baseNowMs + 300_000,
            intervalSeconds: 300, redacted: false, endServerMs: baseNowMs + 300_000,
            title: "Ana", subtitle: "Now", body: "Legacy", isMine: false,
            conversationID: group, thread: nil, senderAccountID: "s1", seq: 1
        ))
        #expect(notifications.pendingSnapshot().count == 2)

        try await ben.engine.signOut()
        await runner.waitUntilIdle()

        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(notifications.deliveredSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(recordStore.snapshot().records.isEmpty)

        let openAfterSignOut = await effectsStore.openSignOutAccountTag(preferred: benTag)
        #expect(openAfterSignOut == nil)
        let finalSnap = await facts.snapshot()
        #expect(finalSnap.signedInAccountTag == nil)
        #expect(finalSnap.signOutOpenForAccountTag == nil)

        await runner.stop()
        await ana.engine.setActive(false)
    }

    /// Real engine triggers: Hide immediately redacts reminder & App Group record, and Leave
    /// removes reminder, ends live card, and clears record via engine-fired runner triggers.
    @Test func realEngineHideAndLeaveTriggersDriveRunner() async throws {
        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benPair = try await makePerson("ben", server: server)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let facts = EngineCountdownFacts(engine: ben.engine, clock: clock, isForeground: { true })
        let runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore,
            clock: clock,
            lock: CountdownEffectLock(),
            facts: facts,
            scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(runner)

        let id = await sendCountdown(ana, "Secret spot", seconds: 600, in: group)
        try await eventually("countdown reaches Ben") {
            let item = await countdown(ben, id, in: group)
            return item?.phase == .running
        }
        let cdRaw = await countdown(ben, id, in: group)
        let cd = try #require(cdRaw)
        await runner.handleAnswer(.going, for: cd.key, fromRow: false)
        await runner.waitUntilIdle()
        #expect(notifications.pendingSnapshot().first?.redacted == false)
        #expect(recordStore.record(for: cd.key)?.words == .full)

        // Engine `setHidden(true)` triggers `runner.handleHide(key:)`.
        let hid = await ben.engine.setHidden(true, messageID: id, conversationID: group)
        #expect(hid == true)
        try await eventually("Hide redacts reminder and record") {
            await runner.waitUntilIdle()
            let req = notifications.pendingSnapshot().first
            let rec = recordStore.record(for: cd.key)
            return req?.redacted == true && rec?.words == .redacted && rec?.label == nil
        }

        // Engine `changeGroup(.leave)` triggers `runner.handleLeave()`.
        try await ben.engine.changeGroup(conversationID: group, change: .leave)
        try await eventually("Leave clears reminder, card, and record") {
            await runner.waitUntilIdle()
            return notifications.pendingSnapshot().isEmpty
                && activityKit.liveSnapshot().isEmpty
                && recordStore.record(for: cd.key) == nil
        }

        await runner.stop()
        await ana.engine.setActive(false)
        await ben.engine.setActive(false)
    }

    /// L2 r1 #10: a countdown change committed from the stream notifies the runner immediately
    /// alongside `messagesCommitted`, BEFORE `ackCommitted`, `flushReceipts`, and publication.
    /// With `POST /v1/queue/ack` stalled, a committed cancel still removes the pending reminder
    /// and live card immediately while the ack remains held.
    @Test func streamCommittedCancelRemovesReminderWhileAckStalled() async throws {
        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benPair = try await makePerson("ben", server: server)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let facts = EngineCountdownFacts(engine: ben.engine, clock: clock, isForeground: { true })
        let runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore,
            clock: clock,
            lock: CountdownEffectLock(),
            facts: facts,
            scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(runner)

        let id = await sendCountdown(ana, "Board games", seconds: 600, in: group)
        try await eventually("countdown reaches Ben") {
            let item = await countdown(ben, id, in: group)
            return item?.phase == .running
        }
        let cdRaw = await countdown(ben, id, in: group)
        let cd = try #require(cdRaw)
        await runner.handleAnswer(.going, for: cd.key, fromRow: false)
        await runner.waitUntilIdle()
        #expect(notifications.pendingSnapshot().count == 1)
        #expect(activityKit.liveSnapshot().count == 1)

        // Hold Ben's queue ack on the server, then have Ana cancel the countdown.
        await server.hold("POST /v1/queue/ack", of: "ben")
        try await ana.engine.changeCountdown(messageID: id, conversationID: group, change: .cancel, words: "Cancelled")

        try await eventually("ack is stalled on server") {
            let waiting = await server.waitingCount("POST /v1/queue/ack")
            return waiting > 0
        }
        try await eventually("committed cancel removes reminder while ack is still stalled") {
            await runner.waitUntilIdle()
            return notifications.pendingSnapshot().isEmpty && activityKit.liveSnapshot().isEmpty
        }
        let stillHeld = await server.waitingCount("POST /v1/queue/ack")
        #expect(stillHeld > 0)

        await server.release("POST /v1/queue/ack")
        await runner.stop()
        await ana.engine.setActive(false)
        await ben.engine.setActive(false)
    }

    /// L2 r1 #8: real `MessagesEngine` + disk SQLite + `EngineCountdownFacts` + runner row 8
    /// boundary: (a) a drain already in progress when an unmatched pushed card appears does NOT
    /// qualify; (b) relaunching on the same SQLite store normalizes prior sightings so a new drain
    /// started AFTER launch is still required; (c) once a post-launch drain starts and completes,
    /// the unmatched card ends via `13.4#8end`.
    @Test func unmatchedPushedCardRow8InProgressDrainAndRelaunch() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-row8-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)

        let server = FakeServer()
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ben = benPair.device

        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, ensuringIn: benPair.secrets))

        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let effectsStore = CountdownAccountEffectsStore(storeDirectory: benDir)
        let facts1 = EngineCountdownFacts(
            engine: ben.engine, effectsStore: effectsStore, clock: clock, isForeground: { true }
        )
        let runner1 = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts1, scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(runner1)

        // Start a drain and stall it in flight (`GET /v1/queue` held).
        await server.hold("GET /v1/queue", of: "ben")
        let inFlightDrain = Task { await ben.engine.runCountdownCatchUp() }
        try await eventually("in-flight drain reaches server") {
            let waiting = await server.waitingCount("GET /v1/queue")
            return waiting > 0
        }
        let genWhileDraining = await ben.engine.queueDrainStartGeneration
        let completedWhileDraining = await ben.engine.queueCompletedDrainStartGeneration
        #expect(genWhileDraining > completedWhileDraining)

        // Card appears WHILE that drain is already in progress.
        let pushed = activityKit.deliverPushToStart(
            accountTag: benTag, key: "unmatched-k1",
            content: CountdownCardContent(endServerMs: baseNowMs + 600_000, zero: false, stamp: 10),
            staleWallMs: baseNowMs + 600_000
        )
        await runner1.handleActivityEvent(.started(pushed))
        await runner1.waitUntilIdle()

        let snapAfterSighting = await facts1.snapshot()
        #expect(snapAfterSighting.localByKey["unmatched-k1"]?.seenDrainByCardID[pushed.id] == genWhileDraining)
        #expect(activityKit.liveSnapshot().map(\.id) == [pushed.id])

        // Detach runner1 before releasing the in-flight drain so it finishes cleanly without
        // automatically firing a follow-up drain before we inspect the boundary.
        await ben.engine.attachCountdownEffects(nil)
        await server.release("GET /v1/queue")
        let inFlightResult = await inFlightDrain.value
        #expect(inFlightResult == true)

        // Fail any new catch-up drain, then run a pass: the drain that started BEFORE sighting
        // completed (`completed == genWhileDraining == seenDrain`), which MUST NOT qualify!
        await server.fail("/v1/queue", times: 10, of: "ben")
        await runner1.runPassAndWait()

        let completedAfterInFlight = await ben.engine.queueCompletedDrainStartGeneration
        #expect(completedAfterInFlight == genWhileDraining)
        #expect(activityKit.liveSnapshot().map(\.id) == [pushed.id])

        // Stop process #1 and relaunch process #2 against the SAME SQLite directory & secrets.
        await runner1.stop()
        await ben.engine.setActive(false)

        let ben2 = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: benPair.secrets,
            directory: benDir, sleep: CountdownEngineTests.fastSleep
        )
        await ben2.engine.boot()
        let facts2 = EngineCountdownFacts(
            engine: ben2.engine, effectsStore: effectsStore, clock: clock, isForeground: { true }
        )
        let runner2 = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts2, scheduleBoundaryTimer: false
        )
        await ben2.engine.attachCountdownEffects(runner2)

        // Prior sighting was normalized to 0 at launch before any drain starts in this process.
        let snapBeforeLaunch = await facts2.snapshot()
        #expect(snapBeforeLaunch.drainStartGeneration == 0)
        #expect(snapBeforeLaunch.completedDrainStartGeneration == 0)
        #expect(snapBeforeLaunch.localByKey["unmatched-k1"]?.seenDrainByCardID[pushed.id] == 0)

        // With new drains still failing, the launch pass does NOT end the card.
        await runner2.handleLaunch()
        await runner2.waitUntilIdle()

        let snapAfterLaunch = await facts2.snapshot()
        #expect(snapAfterLaunch.completedDrainStartGeneration == 0)
        #expect(snapAfterLaunch.localByKey["unmatched-k1"]?.seenDrainByCardID[pushed.id] == 0)
        #expect(activityKit.liveSnapshot().map(\.id) == [pushed.id])

        // Now allow drains and run a fresh drain that STARTED after relaunch -> qualifies and ends card.
        await server.fail("/v1/queue", times: 0, of: "ben")
        let postLaunchDrainOK = await ben2.engine.runCountdownCatchUp()
        #expect(postLaunchDrainOK == true)
        try await eventually("post-launch drain ends unmatched card") {
            await runner2.waitUntilIdle()
            return activityKit.liveSnapshot().isEmpty
        }

        await runner2.stop()
        await ben2.engine.setActive(false)
    }

    /// L2 r1 #15: `MessagesService.attachCountdownEffects` installs the runner onto `MessagesEngine`
    /// via the engine actor executor (no `CountdownEffectsHolder` lock on the main thread), and
    /// `CountdownEffectsRunner.observeServerTime` registers `ServerTime.onSample` off the main
    /// actor and triggers `handleTimeChange()` when a server-time sample arrives.
    @Test func attachCountdownEffectsAndObserveServerTimeWorkOffMainThread() async throws {
        let server = FakeServer()
        let benPair = try await makePerson("ben", server: server)
        let ben = benPair.device

        let clock = FakeClock(serverNowMs: 10_000_000, sampled: false, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let facts = FakeFactsSource(initial: CountdownFactsSnapshot(signedInAccountTag: "acctA", isForeground: true, drainsCompleted: 1))
        facts.setFold(CountdownFoldSnapshot(
            key: "k1", conversationID: "c1", messageID: "m1", thread: "t1", title: "Ana",
            senderName: "Ana", senderAccountID: "s1", isGroup: false, label: "Ready", seq: 1,
            startServerMs: 9_940_000, endServerMs: 10_600_000, state: .running,
            held: true, void: false, member: true, deleted: false, isMine: false, provisional: false,
            senderLeft: false, goingNames: [], effectiveAnswer: .going, selectionAnswer: .going,
            isHidden: false, isMuted: false, senderBlocked: false, isSuppressed: false, historyIncomplete: false
        ))
        let runner = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts, scheduleBoundaryTimer: false
        )

        // 1. Main-actor `MessagesService.attachCountdownEffects` dispatches installation onto the
        //    engine's actor executor with no synchronous lock on the main thread.
        let service = await MainActor.run {
            let s = MessagesService(backend: ben.engine)
            s.attachCountdownEffects(runner)
            return s
        }
        try await eventually("engine receives runner via actor executor") {
            let attached = await ben.engine.countdownEffects
            return attached === runner
        }
        let serviceRunner = await MainActor.run { service.countdownEffects }
        #expect(serviceRunner === runner)

        // 2. `observeServerTime` registers `onSample` on the runner's actor executor (off main
        //    thread) and a server sample drives `handleTimeChange()` to arm the waiting countdown.
        let serverTime = ServerTime(continuousNs: { 1_000_000_000 }, bootSession: { 1 })
        await runner.observeServerTime(serverTime)
        await runner.runPassAndWait()
        #expect(notifications.pendingSnapshot().isEmpty)

        clock.sample(skewMs: 0)
        serverTime.observe(serverMs: 10_000_000)
        try await eventually("serverTime sample drives runner.handleTimeChange()") {
            await runner.waitUntilIdle()
            return notifications.pendingSnapshot().count == 1
        }

        // 3. Guard against reintroducing main-thread locks in AppMessages / MessagesEngine.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // MessagesTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // PlainKit
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // worktree root
        let appMessagesSource = try String(contentsOf: repoRoot.appending(path: "Plain/AppMessages.swift"), encoding: .utf8)
        let engineCountdownSource = try String(contentsOf: repoRoot.appending(path: "Packages/PlainKit/Sources/Messages/Engine/MessagesEngine+Countdown.swift"), encoding: .utf8)
        #expect(!appMessagesSource.contains("ServerTime.shared.onSample ="))
        #expect(!engineCountdownSource.contains("class CountdownEffectsHolder"))

        await runner.stop()
        await ben.engine.setActive(false)
    }

    // MARK: L2 Review Round 1 — Part D Attach-Gap Buffer, Replay & ServerTime Tests (#15)

    private static func makeFold(
        key: String, conversationID: String, label: String,
        startServerMs: UInt64, endServerMs: UInt64, answer: CountdownAnswer? = .going
    ) -> CountdownFoldSnapshot {
        CountdownFoldSnapshot(
            key: key, conversationID: conversationID, messageID: "m-" + key, thread: "t-" + conversationID,
            title: "Ana", senderName: "Ana", senderAccountID: "s1", isGroup: false, label: label,
            seq: 1, startServerMs: startServerMs, endServerMs: endServerMs, state: .running,
            held: true, void: false, member: true, deleted: false, isMine: false, provisional: false,
            senderLeft: false, goingNames: [], effectiveAnswer: answer, selectionAnswer: answer,
            isHidden: false, isMuted: false, senderBlocked: false, isSuppressed: false, historyIncomplete: false
        )
    }

    private final class OrderLog: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []

        func append(_ entry: String) {
            lock.lock(); defer { lock.unlock() }
            entries.append(entry)
        }

        func snapshot() -> [String] {
            lock.lock(); defer { lock.unlock() }
            return entries
        }
    }

    private final class OneShotGate: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false

        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if claimed { return false }
            claimed = true
            return true
        }
    }

    private final class OrderRecordingFacts: CountdownFactsSource, @unchecked Sendable {
        private let base: FakeFactsSource
        private let log: OrderLog
        private let watchedChatOpenKey: String
        private let watchedChatOpenLabel: String

        init(
            base: FakeFactsSource,
            log: OrderLog,
            watchedChatOpenKey: String,
            watchedChatOpenLabel: String
        ) {
            self.base = base
            self.log = log
            self.watchedChatOpenKey = watchedChatOpenKey
            self.watchedChatOpenLabel = watchedChatOpenLabel
        }

        func snapshot() async -> CountdownFactsSnapshot {
            await base.snapshot()
        }

        func saveLocalState(_ state: CountdownLocalState, for key: String, accountTag: String?) async {
            let wasOpened = base.localState(for: key).chatOpened
            await base.saveLocalState(state, for: key, accountTag: accountTag)
            if key == watchedChatOpenKey, !wasOpened, state.chatOpened {
                log.append(watchedChatOpenLabel)
            }
        }

        func setSignOutOpen(for accountTag: String) async {
            log.append("signOut:\(accountTag)")
            await base.setSignOutOpen(for: accountTag)
        }

        func completeSignOut(for accountTag: String) async {
            await base.completeSignOut(for: accountTag)
        }

        func recordAnswer(_ answer: CountdownAnswer?, for key: String, fromRow: Bool) async -> CountdownAnswerOutcome {
            await base.recordAnswer(answer, for: key, fromRow: fromRow)
        }

        @discardableResult
        func requestCatchUp() async -> Bool {
            await base.requestCatchUp()
        }
    }

    /// L2 r1 #15a: a stop event (`leave`) emitted by `MessagesEngine` while no runner is attached
    /// is buffered and replayed once the runner attaches, ending the live card and removing the
    /// pending reminder.
    @Test func eventBeforeAttachIsApplied() async throws {
        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benPair = try await makePerson("ben", server: server)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let facts = EngineCountdownFacts(engine: ben.engine, clock: clock, isForeground: { true })
        let runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore,
            clock: clock,
            lock: CountdownEffectLock(),
            facts: facts,
            scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(runner)

        let id = await sendCountdown(ana, "Late night", seconds: 600, in: group)
        try await eventually("countdown reaches Ben") {
            let item = await countdown(ben, id, in: group)
            return item?.phase == .running
        }
        let cdRaw = await countdown(ben, id, in: group)
        let cd = try #require(cdRaw)
        await runner.handleAnswer(.going, for: cd.key, fromRow: false)
        let setupDelivery = await ben.engine.countdownDeliveryTask
        await setupDelivery?.value
        await runner.waitUntilIdle()

        #expect(notifications.pendingSnapshot().count == 1)
        #expect(activityKit.liveSnapshot().count == 1)
        #expect(recordStore.record(for: cd.key) != nil)

        // Detach runner so `leave` is emitted while `countdownEffects == nil`.
        await ben.engine.attachCountdownEffects(nil)
        let detachedRunner = await ben.engine.countdownEffects
        #expect(detachedRunner == nil)

        try await ben.engine.changeGroup(conversationID: group, change: .leave)
        await ben.engine.setActive(false)

        // While detached, card and pending reminder still exist; leave is buffered on the engine.
        #expect(notifications.pendingSnapshot().count == 1)
        #expect(activityKit.liveSnapshot().count == 1)

        // Attaching the runner replays the buffered leave and clears the card, reminder, and record.
        await ben.engine.attachCountdownEffects(runner)
        let replay = await ben.engine.countdownDeliveryTask
        await replay?.value
        await runner.waitUntilIdle()

        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(recordStore.record(for: cd.key) == nil)

        await runner.stop()
        await ana.engine.setActive(false)
    }

    /// L2 r1 #15b: sign-out emitted before attach is buffered (preserving its `accountTag` captured
    /// before Keychain erasure), replayed on attach, sets `lastCountdownSignOutTask`, and clears
    /// every card, pending reminder, and App Group record of that account before the task finishes.
    @Test func signOutBeforeAttachIsAppliedAndAwaited() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-signout-attach-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let effectsStore = CountdownAccountEffectsStore(storeDirectory: benDir)
        let facts = EngineCountdownFacts(
            engine: ben.engine,
            effectsStore: effectsStore,
            clock: clock,
            isForeground: { true }
        )
        let runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore,
            clock: clock,
            lock: CountdownEffectLock(),
            facts: facts,
            scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(runner)

        let id = await sendCountdown(ana, "Flight", seconds: 600, in: group)
        try await eventually("countdown reaches Ben") {
            let item = await countdown(ben, id, in: group)
            return item?.phase == .running
        }
        let cdRaw = await countdown(ben, id, in: group)
        let cd = try #require(cdRaw)
        await runner.handleAnswer(.going, for: cd.key, fromRow: false)
        let setupDelivery = await ben.engine.countdownDeliveryTask
        await setupDelivery?.value
        await runner.waitUntilIdle()

        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, readingFrom: benPair.secrets))

        #expect(notifications.pendingSnapshot().count == 1)
        #expect(activityKit.liveSnapshot().count == 1)
        #expect(recordStore.record(for: cd.key) != nil)

        // Detach runner before sign-out so sign-out buffers instead of running live.
        await ben.engine.attachCountdownEffects(nil)
        try await ben.engine.signOut()

        let taskBeforeAttach = await ben.engine.lastCountdownSignOutTask
        #expect(taskBeforeAttach == nil)
        #expect(notifications.pendingSnapshot().count == 1)
        #expect(activityKit.liveSnapshot().count == 1)

        // Attaching the runner replays sign-out and sets `lastCountdownSignOutTask` synchronously.
        await ben.engine.attachCountdownEffects(runner)
        let signOutTaskRaw = await ben.engine.lastCountdownSignOutTask
        let signOutTask = try #require(signOutTaskRaw)
        await signOutTask.value

        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(notifications.deliveredSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(recordStore.snapshot().records.isEmpty)
        let openAfterSignOut = await effectsStore.openSignOutAccountTag(preferred: benTag)
        #expect(openAfterSignOut == nil)

        await runner.stop()
        await ana.engine.setActive(false)
    }

    /// L2 r1 #15c: buffered events replay sequentially in original order inside a single task, and
    /// a live event emitted immediately after attach while replay is running waits behind the
    /// replay instead of overtaking it.
    @Test func replayKeepsOrderAndLiveEventsDoNotOvertake() async throws {
        let server = FakeServer()
        let ben = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: InMemorySecretStore(),
            sleep: CountdownEngineTests.fastSleep
        )

        let nowMs: UInt64 = 10_000_000
        let clock = FakeClock(serverNowMs: nowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let baseFacts = FakeFactsSource(initial: CountdownFactsSnapshot(signedInAccountTag: "acctA", isForeground: true, drainsCompleted: 1))
        baseFacts.setFold(Self.makeFold(
            key: "k1", conversationID: "c1", label: "First",
            startServerMs: nowMs - 60_000, endServerMs: nowMs + 600_000
        ))
        baseFacts.setFold(Self.makeFold(
            key: "k2", conversationID: "c2", label: "Second",
            startServerMs: nowMs - 60_000, endServerMs: nowMs + 900_000
        ))
        let orderLog = OrderLog()
        let recordingFacts = OrderRecordingFacts(
            base: baseFacts,
            log: orderLog,
            watchedChatOpenKey: "k2",
            watchedChatOpenLabel: "chatOpen:c2"
        )
        let runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore,
            clock: clock,
            lock: CountdownEffectLock(),
            facts: recordingFacts,
            scheduleBoundaryTimer: false
        )

        // Arm both countdowns, then fire k2's reminder so k2 holds a delivered row awaiting chatOpen.
        await runner.runPassAndWait()
        #expect(recordStore.record(for: "k1")?.words == .full)
        let k2ReminderID = CountdownEffects.reminderID(accountTag: "acctA", key: "k2")
        #expect(notifications.fire(id: k2ReminderID))
        await runner.runPassAndWait()
        #expect(notifications.deliveredSnapshot().contains { $0.key == "k2" })
        #expect(baseFacts.localState(for: "k2").chatOpened == false)

        // Mark k1 hidden so buffered event #1 (`hide("k1")`) redacts k1's record via `recordStore.update`.
        baseFacts.mutate { s in s.foldsByKey["k1"]?.isHidden = true }

        // Pause buffered event #1 mid-execution so we can prove buffered #2 and live #3 both wait.
        let gate = OneShotGate()
        let (enteredStream, enteredCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        recordStore.setBeforeUpdateHook {
            guard gate.claim() else { return }
            orderLog.append("hide:k1")
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            enteredCont.yield(releaseCont)
            enteredCont.finish()
            for await _ in releaseStream { break }
        }

        // Buffer two ordered events while detached: hide(k1) then chatOpen(c2).
        let bufferedInitially = await ben.engine.pendingCountdownEffects
        #expect(bufferedInitially.isEmpty)
        await ben.engine.notifyCountdownHide(key: "k1")
        await ben.engine.notifyCountdownChatOpen(conversationID: "c2")
        #expect(orderLog.snapshot().isEmpty)

        // Attach starts one replay task; wait until event #1 is actively paused inside replay.
        await ben.engine.attachCountdownEffects(runner)
        let deliveryTaskRaw = await ben.engine.countdownDeliveryTask
        _ = try #require(deliveryTaskRaw)
        var iter = enteredStream.makeAsyncIterator()
        let nextCont = await iter.next()
        let releaseFirst = try #require(nextCont)
        recordStore.setBeforeUpdateHook(nil)

        // Neither buffered #2 nor any later event has run while #1 is in flight.
        #expect(orderLog.snapshot() == ["hide:k1"])

        // Emit live event #3 (`signOut`) right after attach while replay is still running.
        // If live #3 overtook replay, it would clear the account before `chatOpen(c2)` could mark k2.
        await ben.engine.notifyCountdownSignOut(accountTag: "acctA")
        for _ in 0..<5 {
            await Task.yield()
        }
        #expect(orderLog.snapshot() == ["hide:k1"])
        #expect(baseFacts.currentSnapshot().signOutOpenForAccountTag == nil)
        #expect(baseFacts.localState(for: "k2").chatOpened == false)

        // Release #1 and wait for the serialized replay + live sign-out to complete.
        releaseFirst.yield()
        releaseFirst.finish()
        let signOutTaskRaw = await ben.engine.lastCountdownSignOutTask
        let signOutTask = try #require(signOutTaskRaw)
        await signOutTask.value
        await runner.waitUntilIdle()

        #expect(orderLog.snapshot() == ["hide:k1", "chatOpen:c2", "signOut:acctA"])
        #expect(baseFacts.localState(for: "k2").chatOpened == true)
        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(notifications.deliveredSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(recordStore.snapshot().records.isEmpty)
        #expect(baseFacts.signOutCompletions == ["acctA"])

        await runner.stop()
    }

    /// L2 r1 #15d: filling the pre-attach buffer past `CountdownChoices.maxBufferedEffectsBeforeAttach`
    /// collapses droppable triggers into a single `.schedulePass` marker while preserving every
    /// stop event in original order, so stop events still apply once the runner attaches.
    @Test func bufferOverflowKeepsStopEvents() async throws {
        // Pure compaction invariants: stop events keep order; droppable events collapse to one marker.
        var compacted: [PendingCountdownEffect] = []
        let smallCap = 4
        MessagesEngine.appendBufferedCountdownEffect(.drained(keys: ["d1"]), to: &compacted, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.hide(key: "h1"), to: &compacted, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.chatOpen(conversationID: "c1"), to: &compacted, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.signOut(accountTag: "t1"), to: &compacted, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.plainReaction(key: "p1"), to: &compacted, limit: smallCap)
        #expect(compacted == [.hide(key: "h1"), .signOut(accountTag: "t1"), .schedulePass])
        MessagesEngine.appendBufferedCountdownEffect(.block(keys: ["b1"]), to: &compacted, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.deleteConversation(keys: ["x1"]), to: &compacted, limit: smallCap)
        #expect(compacted == [
            .hide(key: "h1"),
            .signOut(accountTag: "t1"),
            .schedulePass,
            .block(keys: ["b1"]),
            .deleteConversation(keys: ["x1"]),
        ])

        // End-to-end through the real engine and runner: flood past the bound before and after a leave.
        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benPair = try await makePerson("ben", server: server)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let facts = EngineCountdownFacts(engine: ben.engine, clock: clock, isForeground: { true })
        let runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore,
            clock: clock,
            lock: CountdownEffectLock(),
            facts: facts,
            scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(runner)

        let id = await sendCountdown(ana, "Boardwalk", seconds: 600, in: group)
        try await eventually("countdown reaches Ben") {
            let item = await countdown(ben, id, in: group)
            return item?.phase == .running
        }
        let cdRaw = await countdown(ben, id, in: group)
        let cd = try #require(cdRaw)
        await runner.handleAnswer(.going, for: cd.key, fromRow: false)
        let setupDelivery = await ben.engine.countdownDeliveryTask
        await setupDelivery?.value
        await runner.waitUntilIdle()

        #expect(notifications.pendingSnapshot().count == 1)
        #expect(activityKit.liveSnapshot().count == 1)
        #expect(recordStore.record(for: cd.key) != nil)

        await ben.engine.attachCountdownEffects(nil)
        let bound = CountdownChoices.maxBufferedEffectsBeforeAttach
        #expect(bound > 0)

        for i in 0..<(bound + 10) {
            switch i % 4 {
            case 0: await ben.engine.notifyCountdownDrained(keys: ["drop-\(i)"])
            case 1: await ben.engine.notifyCountdownSchedulePass()
            case 2: await ben.engine.notifyCountdownChatOpen(conversationID: "conv-\(i)")
            default: await ben.engine.notifyCountdownPlainReaction(key: "drop-\(i)")
            }
        }
        try await ben.engine.changeGroup(conversationID: group, change: .leave)
        await ben.engine.setActive(false)
        for i in 0..<(bound + 10) {
            switch i % 4 {
            case 0: await ben.engine.notifyCountdownDrained(keys: ["after-\(i)"])
            case 1: await ben.engine.notifyCountdownSchedulePass()
            case 2: await ben.engine.notifyCountdownChatOpen(conversationID: "after-conv-\(i)")
            default: await ben.engine.notifyCountdownPlainReaction(key: "after-\(i)")
            }
        }

        let buffered = await ben.engine.pendingCountdownEffects
        #expect(buffered.count <= bound)
        #expect(buffered.contains(.leave(keys: nil)))

        await ben.engine.attachCountdownEffects(runner)
        let replay = await ben.engine.countdownDeliveryTask
        await replay?.value
        await runner.waitUntilIdle()

        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(recordStore.record(for: cd.key) == nil)

        await runner.stop()
        await ana.engine.setActive(false)
    }

    /// L2 r1 #15e: a `ServerTime` sample recorded BEFORE `CountdownEffectsRunner.observeServerTime`
    /// is applied immediately upon registration without waiting for another sample.
    @Test func sampleBeforeObserveIsApplied() async throws {
        let wallMs: UInt64 = 10_000_000
        let sampleOffsetMs: Int64 = 45_000
        let sampledServerMs: UInt64 = 10_045_000
        let endServerMs: UInt64 = 10_645_000

        let serverTime = ServerTime(continuousNs: { 1_000_000_000 }, bootSession: { 1 })
        let systemClock = SystemCountdownClock(serverTime: serverTime, wallNow: { wallMs })
        let fakeWallClock = FakeClock(serverNowMs: wallMs, wallOffsetMs: 0, sampled: false, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: fakeWallClock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: fakeWallClock, recordStore: recordStore)
        let facts = FakeFactsSource(initial: CountdownFactsSnapshot(signedInAccountTag: "acctA", isForeground: true, drainsCompleted: 1))
        facts.setFold(Self.makeFold(
            key: "k1", conversationID: "c1", label: "Kickoff",
            startServerMs: sampledServerMs - 60_000, endServerMs: endServerMs
        ))
        let runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore,
            clock: systemClock,
            lock: CountdownEffectLock(),
            facts: facts,
            scheduleBoundaryTimer: false
        )

        // Before any sample, an ordinary pass cannot arm reminders or write records.
        await runner.runPassAndWait()
        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(recordStore.record(for: "k1") == nil)
        #expect(activityKit.liveSnapshot().isEmpty)

        // Take a ServerTime sample BEFORE `observeServerTime` registers `onSample`.
        serverTime.observe(serverMs: sampledServerMs)
        await runner.waitUntilIdle()
        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(recordStore.record(for: "k1") == nil)

        // Registering the observer calls `handleTimeChange()` once so the earlier sample applies.
        await runner.observeServerTime(serverTime)
        await runner.waitUntilIdle()

        let pending = notifications.pendingSnapshot()
        #expect(pending.count == 1)
        let req = try #require(pending.first)
        #expect(req.endServerMs == endServerMs)
        #expect(req.fireWallMs == wallMs + 600_000)

        let record = try #require(recordStore.record(for: "k1"))
        #expect(record.serverMinusWallMs == sampleOffsetMs)
        #expect(activityKit.liveSnapshot().count == 1)

        await runner.stop()
    }
}
