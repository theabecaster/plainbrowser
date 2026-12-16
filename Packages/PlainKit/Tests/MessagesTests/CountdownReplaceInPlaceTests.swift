import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Owner, 2026-12-15: "if you send a new message with a countdown and you had already sent one
/// that's still running it simply replaces it and it's not a new activity at that point just
/// update the one we had running with the new values". The real engine, facts and runner with
/// the fake ActivityKit: on the sender's phone (a local card) and on a recipient's (a pushed
/// card), a replace keeps the SAME activity, which now shows the new countdown, asks the system
/// for no new card, and keeps one reminder. Each test fails on the code before this lane, which
/// ended the old card and started a new one.
@Suite(.serialized, .timeLimit(.minutes(1))) struct CountdownReplaceInPlaceTests {
    struct Phone {
        let device: TestDevice
        let facts: EngineCountdownFacts
        let runner: CountdownEffectsRunner
        let activityKit: FakeActivityKit
        let notifications: FakeNotificationCenter
        let recordStore: FakeRecordStore
    }

    private func makePhone(
        _ name: String, server: FakeServer, directory: URL, clock: FakeClock, baseNowMs: UInt64
    ) async throws -> Phone {
        let serverTime = ServerTime(
            continuousNs: {
                let s = clock.sampledServerNowMs() ?? baseNowMs
                return s >= baseNowMs ? (s - baseNowMs) * 1_000_000 : 0
            },
            bootSession: { clock.bootSession }
        )
        let dir = directory.appending(path: name, directoryHint: .isDirectory)
        let device = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: InMemorySecretStore(),
            directory: dir, sleep: CountdownEngineTests.fastSleep,
            now: { clock.wallNowMs() }, serverTime: serverTime
        )
        try await device.signUp(name: name, handle: name)
        await device.engine.setActive(true)
        try await eventually("\(name) connects") {
            let conn = await device.probe.connection
            return conn == .connected
        }
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let journal = CountdownIntakeJournal(directory: directory.appending(path: "\(name)-journal", directoryHint: .isDirectory))
        await device.engine.attachCountdownIntakeJournal(journal)
        let facts = EngineCountdownFacts(
            engine: device.engine,
            effectsStore: CountdownAccountEffectsStore(storeDirectory: dir),
            intakeJournal: journal,
            clock: clock,
            isForeground: { true }
        )
        let runner = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore, clock: clock,
            lock: CountdownEffectLock(), facts: facts, scheduleBoundaryTimer: false
        )
        await device.engine.attachCountdownEffects(runner)
        await runner.startObservingActivityEvents()
        return Phone(
            device: device, facts: facts, runner: runner, activityKit: activityKit,
            notifications: notifications, recordStore: recordStore
        )
    }

    private func sendCountdown(_ d: TestDevice, _ text: String, seconds: Int, in conversation: String) async -> String {
        let now = await d.engine.nowMs
        let id = Identifiers.makeClientID(nowMs: now).uuidString
        let countdown = OutgoingCountdown(durationS: seconds, words: "\(seconds / 60) min", emptyText: "On in \(seconds / 60) min")
        await d.engine.send(OutgoingMessage(text: text, countdown: countdown), id: id, sentAt: Date(), conversationID: conversation)
        return id
    }

    private func settle(_ p: Phone) async {
        await p.runner.runPassAndWait()
        let settled = await p.runner.waitUntilSettled(within: 10)
        #expect(settled)
    }

    private func held(_ p: Phone, _ key: String, running: Bool = true) async throws {
        try await eventually("\(key) held") {
            let snap = await p.facts.snapshot()
            guard let f = snap.foldsByKey[key] else { return false }
            return f.held && !f.provisional && f.seq > 0 && (!running || f.state == .running)
        }
    }

    /// The sender's phone: the first countdown's local card becomes the second's.
    @Test func theSendersCardChangesInPlace() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "plain-cd-in-place-sender-\(UUID().uuidString)", directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let baseNowMs = UInt64(Date().timeIntervalSince1970 * 1_000)
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let server = FakeServer()
        await server.useNow { clock.trueServerNowMs() }
        let ana = try await makePhone("ana", server: server, directory: tempDir, clock: clock, baseNowMs: baseNowMs)
        let benDevice = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: InMemorySecretStore())
        try await benDevice.signUp(name: "ben", handle: "ben")
        await benDevice.engine.setActive(true)
        let conversationID = try await ana.device.engine.openConversation(withAccount: await benDevice.accountID)
        defer {
            Task {
                await ana.runner.stop()
                await ana.device.engine.setActive(false)
                await benDevice.engine.setActive(false)
            }
        }
        let anaAccount = try #require(ID16(uuidString: await ana.device.accountID))
        let conv = try #require(ID16(uuidString: conversationID))
        func key(_ id: String) throws -> String {
            CountdownBody.key(conversation: conv, sender: anaAccount, clientID: try #require(ID16(uuidString: id)))
        }

        let firstKey = try key(await sendCountdown(ana.device, "First", seconds: 1200, in: conversationID))
        try await held(ana, firstKey)
        await settle(ana)
        let first = try #require(ana.activityKit.liveSnapshot().first)
        #expect(ana.activityKit.liveSnapshot().map(\.key) == [firstKey])
        let requestsBefore = ana.activityKit.startAttempts
        #expect(requestsBefore == 1)

        let secondID = await sendCountdown(ana.device, "Second", seconds: 600, in: conversationID)
        let secondKey = try key(secondID)
        try await held(ana, secondKey)
        let delivery = await ana.device.engine.countdownDeliveryTask
        await delivery?.value
        await settle(ana)

        // The same activity, now showing the second countdown; no request to the system.
        let live = ana.activityKit.liveSnapshot()
        #expect(live.map(\.id) == [first.id])
        #expect(live.map(\.key) == [secondKey])
        #expect(ana.activityKit.startAttempts == requestsBefore)
        // A tap and the card's buttons read the record of the key the card shows: the second's.
        let records = ana.recordStore.snapshot().records
        #expect(records[secondKey]?.messageID.lowercased() == secondID.lowercased())
        #expect(records[firstKey] == nil)
        // One reminder, the second's.
        #expect(ana.notifications.pendingSnapshot().map(\.key) == [secondKey])
        let snap = await ana.facts.snapshot()
        #expect(snap.foldsByKey[firstKey]?.state == .replaced)

        // A third replace moves it again: still one card, still no request.
        let thirdKey = try key(await sendCountdown(ana.device, "Third", seconds: 900, in: conversationID))
        try await held(ana, thirdKey)
        let delivery3 = await ana.device.engine.countdownDeliveryTask
        await delivery3?.value
        await settle(ana)
        #expect(ana.activityKit.liveSnapshot().map(\.id) == [first.id])
        #expect(ana.activityKit.liveSnapshot().map(\.key) == [thirdKey])
        #expect(ana.activityKit.startAttempts == requestsBefore)
        #expect(ana.notifications.pendingSnapshot().map(\.key) == [thirdKey])
    }

    /// A recipient's phone: the first countdown's pushed card (push-to-start) becomes the second's
    /// at once, before the server's update comes; the first's end and settle never end it.
    @Test func aRecipientsPushedCardChangesInPlace() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "plain-cd-in-place-recipient-\(UUID().uuidString)", directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let baseNowMs = UInt64(Date().timeIntervalSince1970 * 1_000)
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let server = FakeServer()
        await server.useNow { clock.trueServerNowMs() }
        let anaDevice = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: InMemorySecretStore())
        try await anaDevice.signUp(name: "ana", handle: "ana")
        await anaDevice.engine.setActive(true)
        let ben = try await makePhone("ben", server: server, directory: tempDir, clock: clock, baseNowMs: baseNowMs)
        let conversationID = try await anaDevice.engine.openConversation(withAccount: await ben.device.accountID)
        defer {
            Task {
                await ben.runner.stop()
                await ben.device.engine.setActive(false)
                await anaDevice.engine.setActive(false)
            }
        }
        let anaAccount = try #require(ID16(uuidString: await anaDevice.accountID))
        let conv = try #require(ID16(uuidString: conversationID))
        func key(_ id: String) throws -> String {
            CountdownBody.key(conversation: conv, sender: anaAccount, clientID: try #require(ID16(uuidString: id)))
        }

        let firstID = await sendCountdown(anaDevice, "First", seconds: 300, in: conversationID)
        let firstKey = try key(firstID)
        try await held(ben, firstKey)
        let benTag = try #require(await ben.facts.snapshot().signedInAccountTag)
        let firstEnd = try #require(await ben.facts.snapshot().foldsByKey[firstKey]).endServerMs
        let stamp = Int64(baseNowMs / 1_000)
        let pushed = ben.activityKit.deliverPushToStart(
            accountTag: benTag, key: firstKey,
            content: CountdownCardContent(endServerMs: firstEnd, zero: false, stamp: stamp), staleWallMs: nil
        )
        await settle(ben)
        #expect(ben.activityKit.liveSnapshot().map(\.id) == [pushed.id])
        // A local card Plain may have started before the push came is gone (row 3); count from here.
        let requestsBefore = ben.activityKit.startAttempts

        let secondID = await sendCountdown(anaDevice, "Second", seconds: 1800, in: conversationID)
        let secondKey = try key(secondID)
        try await held(ben, secondKey)
        await settle(ben)

        // Plain keeps the pushed card for its server's move (no end, no request) and writes the
        // second countdown's record first.
        #expect(ben.activityKit.liveSnapshot().map(\.id) == [pushed.id])
        #expect(ben.activityKit.startAttempts == requestsBefore)
        #expect(ben.recordStore.snapshot().records[secondKey]?.messageID.lowercased() == secondID.lowercased())
        // Meanwhile the card (still the first's) shows the second's words; its tap and buttons
        // go to the second countdown, never to the replaced one.
        let waiting = ben.recordStore.snapshot().records[firstKey]
        #expect(waiting?.key == secondKey)
        #expect(waiting?.messageID.lowercased() == secondID.lowercased())
        #expect(waiting?.buttons == true)
        // ...and the second's time (the card's own content is still the first's).
        let secondEndWaiting = try #require(await ben.facts.snapshot().foldsByKey[secondKey]).endServerMs
        #expect(waiting?.shownEndServerMs == secondEndWaiting)
        // Hiding the replaced message never turns the waiting record back into the first's.
        #expect(await ben.device.engine.setHidden(true, messageID: firstID, conversationID: conversationID))
        await settle(ben)
        let afterHide = ben.recordStore.snapshot().records[firstKey]
        #expect(afterHide?.key == secondKey)
        #expect(afterHide?.messageID.lowercased() == secondID.lowercased())

        // The server moves the channel and sends one update naming the second countdown.
        let secondEnd = try #require(await ben.facts.snapshot().foldsByKey[secondKey]).endServerMs
        ben.activityKit.deliverChannelContent(
            key: firstKey,
            content: CountdownCardContent(endServerMs: secondEnd, zero: false, stamp: stamp + 20, shownKey: secondKey),
            staleWallMs: nil
        )
        await settle(ben)
        let live = ben.activityKit.liveSnapshot()
        #expect(live.map(\.id) == [pushed.id])
        #expect(live.map(\.key) == [secondKey])
        #expect(live.first?.content.endServerMs == secondEnd)
        #expect(ben.activityKit.startAttempts == requestsBefore)
        let records = ben.recordStore.snapshot().records
        #expect(records[secondKey]?.messageID.lowercased() == secondID.lowercased())
        #expect(records[secondKey]?.buttons == true)
        #expect(records[firstKey] == nil)
        // An answer from the card goes to the key it shows: the second countdown.
        let answered = await ben.runner.handleAnswer(.going, for: secondKey, expectedAccountTag: benTag, requireAccountTag: true)
        #expect(answered)
        await settle(ben)
        #expect(ben.notifications.pendingSnapshot().map(\.key) == [secondKey])

        // The first countdown's own end and settle pass: the card stays, the second's.
        clock.advanceServer(byMs: (firstEnd - baseNowMs) + 16 * 60_000)
        await settle(ben)
        #expect(ben.activityKit.liveSnapshot().map(\.id) == [pushed.id])
        #expect(ben.activityKit.liveSnapshot().map(\.key) == [secondKey])
        #expect(ben.activityKit.startAttempts == requestsBefore)
        #expect(ben.notifications.pendingSnapshot().map(\.key) == [secondKey])
    }

    /// Where the server cannot move the card (a phone before b77 in the chat), it ends the first
    /// countdown's card and starts the second's. Plain keeps the first's card until then, and its
    /// end is never read as the person swiping the second's away: the second's own card stays.
    @Test func aRecipientKeepsTheNewCardWhenTheServerFallsBack() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "plain-cd-in-place-fallback-\(UUID().uuidString)", directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let baseNowMs = UInt64(Date().timeIntervalSince1970 * 1_000)
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let server = FakeServer()
        await server.useNow { clock.trueServerNowMs() }
        let anaDevice = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: InMemorySecretStore())
        try await anaDevice.signUp(name: "ana", handle: "ana")
        await anaDevice.engine.setActive(true)
        let ben = try await makePhone("ben", server: server, directory: tempDir, clock: clock, baseNowMs: baseNowMs)
        let conversationID = try await anaDevice.engine.openConversation(withAccount: await ben.device.accountID)
        defer {
            Task {
                await ben.runner.stop()
                await ben.device.engine.setActive(false)
                await anaDevice.engine.setActive(false)
            }
        }
        let anaAccount = try #require(ID16(uuidString: await anaDevice.accountID))
        let conv = try #require(ID16(uuidString: conversationID))
        func key(_ id: String) throws -> String {
            CountdownBody.key(conversation: conv, sender: anaAccount, clientID: try #require(ID16(uuidString: id)))
        }
        let firstKey = try key(await sendCountdown(anaDevice, "First", seconds: 300, in: conversationID))
        try await held(ben, firstKey)
        let benTag = try #require(await ben.facts.snapshot().signedInAccountTag)
        let firstEnd = try #require(await ben.facts.snapshot().foldsByKey[firstKey]).endServerMs
        let stamp = Int64(baseNowMs / 1_000)
        _ = ben.activityKit.deliverPushToStart(
            accountTag: benTag, key: firstKey,
            content: CountdownCardContent(endServerMs: firstEnd, zero: false, stamp: stamp), staleWallMs: nil
        )
        await settle(ben)
        let secondKey = try key(await sendCountdown(anaDevice, "Second", seconds: 1800, in: conversationID))
        try await held(ben, secondKey)
        await settle(ben)

        // The first's end push, then the second's push-to-start.
        ben.activityKit.deliverChannelContent(
            key: firstKey, content: CountdownCardContent(endServerMs: firstEnd, zero: false, stamp: stamp + 20),
            staleWallMs: nil, end: true
        )
        await settle(ben)
        let secondEnd = try #require(await ben.facts.snapshot().foldsByKey[secondKey]).endServerMs
        let own = ben.activityKit.deliverPushToStart(
            accountTag: benTag, key: secondKey,
            content: CountdownCardContent(endServerMs: secondEnd, zero: false, stamp: stamp + 21), staleWallMs: nil
        )
        await settle(ben)
        #expect(ben.activityKit.liveSnapshot().map(\.id) == [own.id])
        #expect(ben.activityKit.liveSnapshot().map(\.key) == [secondKey])
        clock.advanceServer(byMs: 60_000)
        await settle(ben)
        #expect(ben.activityKit.liveSnapshot().map(\.id) == [own.id])
    }

    /// Several replaces read in one pass (A by B by C): A's card goes to C, the one that runs.
    @Test func aChainOfReplacesMovesTheOneCard() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "plain-cd-in-place-chain-\(UUID().uuidString)", directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let baseNowMs = UInt64(Date().timeIntervalSince1970 * 1_000)
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let server = FakeServer()
        await server.useNow { clock.trueServerNowMs() }
        let ana = try await makePhone("ana", server: server, directory: tempDir, clock: clock, baseNowMs: baseNowMs)
        let benDevice = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: InMemorySecretStore())
        try await benDevice.signUp(name: "ben", handle: "ben")
        await benDevice.engine.setActive(true)
        let conversationID = try await ana.device.engine.openConversation(withAccount: await benDevice.accountID)
        defer {
            Task {
                await ana.runner.stop()
                await ana.device.engine.setActive(false)
                await benDevice.engine.setActive(false)
            }
        }
        let anaAccount = try #require(ID16(uuidString: await ana.device.accountID))
        let conv = try #require(ID16(uuidString: conversationID))
        func key(_ id: String) throws -> String {
            CountdownBody.key(conversation: conv, sender: anaAccount, clientID: try #require(ID16(uuidString: id)))
        }
        let aKey = try key(await sendCountdown(ana.device, "A", seconds: 600, in: conversationID))
        try await held(ana, aKey)
        await settle(ana)
        let card = try #require(ana.activityKit.liveSnapshot().first)
        #expect(card.key == aKey && !card.isPushed)
        let requestsBefore = ana.activityKit.startAttempts

        // B and C are sent while Plain's effects do not run; then one runner reads both at once.
        await ana.runner.stop()
        let bKey = try key(await sendCountdown(ana.device, "B", seconds: 900, in: conversationID))
        let cKey = try key(await sendCountdown(ana.device, "C", seconds: 1200, in: conversationID))
        try await held(ana, cKey)
        try await held(ana, bKey, running: false)
        let next = CountdownEffectsRunner(
            notifications: ana.notifications, activityKit: ana.activityKit, recordStore: ana.recordStore, clock: clock,
            lock: CountdownEffectLock(), facts: ana.facts, scheduleBoundaryTimer: false
        )
        await ana.device.engine.attachCountdownEffects(next)
        defer { Task { await next.stop() } }
        await next.runPassAndWait()
        #expect(await next.waitUntilSettled(within: 10))
        #expect(ana.activityKit.liveSnapshot().map(\.id) == [card.id])
        #expect(ana.activityKit.liveSnapshot().map(\.key) == [cKey])
        #expect(ana.activityKit.startAttempts == requestsBefore)
        #expect(ana.notifications.pendingSnapshot().map(\.key) == [cKey])
    }

    /// A pushed card whose server never moves it (a lost push) waits a bounded time, then ends;
    /// it never stays as the replaced countdown's card.
    @Test func aPushedCardTheServerNeverMovesEnds() async throws {
        let (ben, clock, anaDevice, conversationID, key, tempDir) = try await recipientSetup("never")
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            Task { await ben.runner.stop(); await ben.device.engine.setActive(false); await anaDevice.engine.setActive(false) }
        }
        let firstKey = try key(await sendCountdown(anaDevice, "First", seconds: 300, in: conversationID))
        try await held(ben, firstKey)
        let benTag = try #require(await ben.facts.snapshot().signedInAccountTag)
        let firstEnd = try #require(await ben.facts.snapshot().foldsByKey[firstKey]).endServerMs
        let pushed = ben.activityKit.deliverPushToStart(
            accountTag: benTag, key: firstKey,
            content: CountdownCardContent(endServerMs: firstEnd, zero: false, stamp: Int64(clock.trueServerNowMs() / 1_000)),
            staleWallMs: nil
        )
        await settle(ben)
        let secondKey = try key(await sendCountdown(anaDevice, "Second", seconds: 1800, in: conversationID))
        try await held(ben, secondKey)
        await settle(ben)
        #expect(ben.activityKit.liveSnapshot().map(\.id) == [pushed.id])
        // Plain wakes at the end of the wait (no push needed to get there).
        let secondStart = try #require(await ben.facts.snapshot().foldsByKey[secondKey]).startServerMs
        #expect(await ben.runner.scheduledBoundaryServerMs == secondStart + CountdownChoices.handoffWaitMs)
        clock.advanceServer(byMs: CountdownChoices.handoffWaitMs + 1_000)
        await settle(ben)
        #expect(!ben.activityKit.liveSnapshot().contains { $0.id == pushed.id })
        #expect(ben.recordStore.snapshot().records[firstKey] == nil)
    }

    /// A by B fell back (B has its own pushed card while A's end push is still on its way), then C
    /// replaced B and its server moves B's card: B's card (the nearest) is kept for C, A's ends.
    @Test func theNearestCardOfAChainIsKept() async throws {
        let (ben, clock, anaDevice, conversationID, key, tempDir) = try await recipientSetup("nearest")
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            Task { await ben.runner.stop(); await ben.device.engine.setActive(false); await anaDevice.engine.setActive(false) }
        }
        let stamp = Int64(clock.trueServerNowMs() / 1_000)
        let aKey = try key(await sendCountdown(anaDevice, "A", seconds: 600, in: conversationID))
        try await held(ben, aKey)
        let benTag = try #require(await ben.facts.snapshot().signedInAccountTag)
        let aEnd = try #require(await ben.facts.snapshot().foldsByKey[aKey]).endServerMs
        _ = ben.activityKit.deliverPushToStart(
            accountTag: benTag, key: aKey, content: CountdownCardContent(endServerMs: aEnd, zero: false, stamp: stamp), staleWallMs: nil
        )
        await settle(ben)
        await ben.runner.stop()
        let bKey = try key(await sendCountdown(anaDevice, "B", seconds: 900, in: conversationID))
        try await held(ben, bKey)
        let bEnd = try #require(await ben.facts.snapshot().foldsByKey[bKey]).endServerMs
        let bCard = ben.activityKit.deliverPushToStart(
            accountTag: benTag, key: bKey, content: CountdownCardContent(endServerMs: bEnd, zero: false, stamp: stamp + 1), staleWallMs: nil
        )
        let cKey = try key(await sendCountdown(anaDevice, "C", seconds: 1200, in: conversationID))
        try await held(ben, cKey)
        try await held(ben, bKey, running: false)
        let next = CountdownEffectsRunner(
            notifications: ben.notifications, activityKit: ben.activityKit, recordStore: ben.recordStore, clock: clock,
            lock: CountdownEffectLock(), facts: ben.facts, scheduleBoundaryTimer: false
        )
        await ben.device.engine.attachCountdownEffects(next)
        defer { Task { await next.stop() } }
        await next.runPassAndWait()
        #expect(await next.waitUntilSettled(within: 10))
        #expect(ben.activityKit.liveSnapshot().map(\.id) == [bCard.id])
        let cEnd = try #require(await ben.facts.snapshot().foldsByKey[cKey]).endServerMs
        ben.activityKit.deliverChannelContent(
            key: bKey, content: CountdownCardContent(endServerMs: cEnd, zero: false, stamp: stamp + 30, shownKey: cKey), staleWallMs: nil
        )
        await next.runPassAndWait()
        #expect(await next.waitUntilSettled(within: 10))
        #expect(ben.activityKit.liveSnapshot().map(\.id) == [bCard.id])
        #expect(ben.activityKit.liveSnapshot().map(\.key) == [cKey])
    }

    // MARK: The waiting record leaves with the new countdown's words (card lane review, High)

    enum Trigger: String, CaseIterable, Sendable { case hide, delete, unsend, never, signOut }

    /// While the first countdown's pushed card waits to be moved, its record carries the second's
    /// words and face. Hiding, deleting, unsending the second, Show Previews Never and Sign Out
    /// clear every record that carries them, the waiting one included, in the same step as the
    /// second's own record.
    @Test(arguments: Trigger.allCases)
    func everyRecordWithTheNewWordsClears(_ trigger: Trigger) async throws {
        let (ben, clock, anaDevice, conversationID, key, tempDir) = try await recipientSetup("clear-\(trigger.rawValue)")
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            Task { await ben.runner.stop(); await ben.device.engine.setActive(false); await anaDevice.engine.setActive(false) }
        }
        let firstKey = try key(await sendCountdown(anaDevice, "First words", seconds: 300, in: conversationID))
        try await held(ben, firstKey)
        let benTag = try #require(await ben.facts.snapshot().signedInAccountTag)
        let firstEnd = try #require(await ben.facts.snapshot().foldsByKey[firstKey]).endServerMs
        _ = ben.activityKit.deliverPushToStart(
            accountTag: benTag, key: firstKey,
            content: CountdownCardContent(endServerMs: firstEnd, zero: false, stamp: Int64(clock.trueServerNowMs() / 1_000)),
            staleWallMs: nil
        )
        await settle(ben)
        let secondID = await sendCountdown(anaDevice, "Second words", seconds: 1800, in: conversationID)
        let secondKey = try key(secondID)
        try await held(ben, secondKey)
        await settle(ben)
        #expect(ben.recordStore.snapshot().records[firstKey]?.key == secondKey)
        #expect(ben.recordStore.snapshot().records[firstKey]?.words == .full)

        // Nothing on the phone shows the second countdown's words or face.
        let clean: () -> Bool = {
            ben.recordStore.snapshot().records.values.allSatisfy { r in
                r.key != secondKey || (r.words == .redacted && r.label == nil && r.senderName == nil && r.face == nil)
            }
        }
        switch trigger {
        case .hide:
            #expect(await ben.device.engine.setHidden(true, messageID: secondID, conversationID: conversationID))
            try await eventually("the hide is folded") { await ben.facts.snapshot().foldsByKey[secondKey]?.isHidden == true }
            await ben.runner.handleHide(key: secondKey)
            #expect(clean())
        case .delete:
            // As the engine calls it: no keys; the facts name the deleted chat's countdowns.
            await ben.runner.stop()
            try await ben.device.engine.deleteConversation(conversationID: conversationID)
            try await eventually("the delete is folded") { await ben.facts.snapshot().deletedKeys.contains(secondKey) }
            let next = CountdownEffectsRunner(
                notifications: ben.notifications, activityKit: ben.activityKit, recordStore: ben.recordStore, clock: clock,
                lock: CountdownEffectLock(), facts: ben.facts, scheduleBoundaryTimer: false
            )
            defer { Task { await next.stop() } }
            await next.handleDeleteConversation()
            #expect(clean())
        case .unsend:
            try await anaDevice.engine.unsend(messageID: secondID, conversationID: conversationID)
            try await eventually("the unsend reaches ben") {
                let f = await ben.facts.snapshot().foldsByKey[secondKey]
                return f?.held != true || f?.state != .running
            }
            await settle(ben)
            #expect(clean())
        case .never:
            ben.notifications.setSettings(CountdownNotificationSettings(authorizationAllowed: true, showPreviewsAlways: false))
            await ben.runner.handleForeground()
            await settle(ben)
            #expect(clean())
        case .signOut:
            await ben.runner.handleSignOut(accountTag: benTag)
            #expect(ben.recordStore.snapshot().records.values.allSatisfy { $0.accountTag != benTag })
        }
    }

    // MARK: After zero (TestFlight b84)

    // The owner, 2026-12-15 23:30, on b84: a countdown replaced by a new one from the same sender,
    // sent 76 s after the first one's zero, left two cards on the phone: the first, ended (Now),
    // and the new one. A card past zero stays up to settle (15 min), and only a countdown that
    // still ran was "replaced", so nothing moved it. Each test below fails on b84's code.

    private func phase(_ d: TestDevice, _ id: String, in conversation: String) async -> MessageCountdown.Phase? {
        let items = await d.engine.messages(conversationID: conversation, limit: 200).items
        return items.first { $0.id == id }?.countdown?.phase
    }

    /// The sender's phone: the first countdown's card, past zero (Now), becomes the next one's,
    /// the same activity with the next one's time and no Now. The chat still shows the first as
    /// ended, not replaced.
    @Test func theSendersCardPastZeroChangesInPlace() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "plain-cd-after-zero-sender-\(UUID().uuidString)", directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let baseNowMs = UInt64(Date().timeIntervalSince1970 * 1_000)
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let server = FakeServer()
        await server.useNow { clock.trueServerNowMs() }
        let ana = try await makePhone("ana", server: server, directory: tempDir, clock: clock, baseNowMs: baseNowMs)
        let benDevice = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: InMemorySecretStore())
        try await benDevice.signUp(name: "ben", handle: "ben")
        await benDevice.engine.setActive(true)
        let conversationID = try await ana.device.engine.openConversation(withAccount: await benDevice.accountID)
        defer {
            Task {
                await ana.runner.stop()
                await ana.device.engine.setActive(false)
                await benDevice.engine.setActive(false)
            }
        }
        let anaAccount = try #require(ID16(uuidString: await ana.device.accountID))
        let conv = try #require(ID16(uuidString: conversationID))
        func key(_ id: String) throws -> String {
            CountdownBody.key(conversation: conv, sender: anaAccount, clientID: try #require(ID16(uuidString: id)))
        }

        let firstID = await sendCountdown(ana.device, "First", seconds: 60, in: conversationID)
        let firstKey = try key(firstID)
        try await held(ana, firstKey)
        await settle(ana)
        let first = try #require(ana.activityKit.liveSnapshot().first)
        let requestsBefore = ana.activityKit.startAttempts
        #expect(requestsBefore == 1)

        // 76 s past the first's zero: its card shows Now.
        clock.advanceServer(byMs: 60_000 + 76_000)
        await settle(ana)
        #expect(ana.activityKit.liveSnapshot().map(\.id) == [first.id])
        #expect(ana.activityKit.liveSnapshot().first?.content.zero == true)

        let secondID = await sendCountdown(ana.device, "Second", seconds: 600, in: conversationID)
        let secondKey = try key(secondID)
        try await held(ana, secondKey)
        let delivery = await ana.device.engine.countdownDeliveryTask
        await delivery?.value
        await settle(ana)

        let live = ana.activityKit.liveSnapshot()
        #expect(live.map(\.id) == [first.id])
        #expect(live.map(\.key) == [secondKey])
        let secondEnd = try #require(await ana.facts.snapshot().foldsByKey[secondKey]).endServerMs
        #expect(live.first?.content.endServerMs == secondEnd)
        #expect(live.first?.content.zero == false)
        #expect(ana.activityKit.startAttempts == requestsBefore)
        let records = ana.recordStore.snapshot().records
        #expect(records[secondKey]?.messageID.lowercased() == secondID.lowercased())
        #expect(records[firstKey] == nil)
        // The chat: the first stays ended (only the card changed hands), the second runs.
        #expect(await phase(ana.device, firstID, in: conversationID) == .ended)
        #expect(await phase(ana.device, secondID, in: conversationID) == .running)

        // The first's settle passes: the card stays, the second's.
        clock.advanceServer(byMs: 16 * 60_000)
        await settle(ana)
        #expect(ana.activityKit.liveSnapshot().map(\.id) == [first.id])
        #expect(ana.activityKit.liveSnapshot().map(\.key) == [secondKey])
    }

    /// A recipient whose pushed card is past zero (the server's zero push came): Plain keeps it
    /// for the server's move and meanwhile its record shows the next countdown (words, time; the
    /// widget then draws no Now); the server's update moves it.
    @Test func aRecipientsPushedCardPastZeroChangesInPlace() async throws {
        let (ben, clock, anaDevice, conversationID, key, tempDir) = try await recipientSetup("after-zero-moved")
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            Task { await ben.runner.stop(); await ben.device.engine.setActive(false); await anaDevice.engine.setActive(false) }
        }
        let (firstKey, pushed, stamp) = try await pushedPastZero(ben, clock, anaDevice, conversationID, key)
        let requestsBefore = ben.activityKit.startAttempts

        let secondID = await sendCountdown(anaDevice, "Second", seconds: 1800, in: conversationID)
        let secondKey = try key(secondID)
        try await held(ben, secondKey)
        await settle(ben)

        #expect(ben.activityKit.liveSnapshot().map(\.id) == [pushed.id])
        #expect(ben.activityKit.startAttempts == requestsBefore)
        let secondEnd = try #require(await ben.facts.snapshot().foldsByKey[secondKey]).endServerMs
        let waiting = ben.recordStore.snapshot().records[firstKey]
        #expect(waiting?.key == secondKey)
        #expect(waiting?.messageID.lowercased() == secondID.lowercased())
        #expect(waiting?.shownEndServerMs == secondEnd)

        ben.activityKit.deliverChannelContent(
            key: firstKey,
            content: CountdownCardContent(endServerMs: secondEnd, zero: false, stamp: stamp + 20, shownKey: secondKey),
            staleWallMs: nil
        )
        await settle(ben)
        let live = ben.activityKit.liveSnapshot()
        #expect(live.map(\.id) == [pushed.id])
        #expect(live.map(\.key) == [secondKey])
        #expect(live.first?.content.zero == false)
        #expect(ben.recordStore.snapshot().records[firstKey] == nil)
        // The first's own settle: nothing of it ends the moved card.
        clock.advanceServer(byMs: 16 * 60_000)
        await settle(ben)
        #expect(ben.activityKit.liveSnapshot().map(\.id) == [pushed.id])
    }

    /// Today's production server (or its fallback) starts the next countdown's own card and ends
    /// the first's only at settle: Plain ends the first's card as soon as the next one's is there,
    /// so one card stays, never two and never none.
    @Test func aPastZeroCardEndsOnceTheNextOneHasItsOwn() async throws {
        let (ben, clock, anaDevice, conversationID, key, tempDir) = try await recipientSetup("after-zero-own")
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            Task { await ben.runner.stop(); await ben.device.engine.setActive(false); await anaDevice.engine.setActive(false) }
        }
        let (_, pushed, stamp) = try await pushedPastZero(ben, clock, anaDevice, conversationID, key)
        let secondKey = try key(await sendCountdown(anaDevice, "Second", seconds: 1800, in: conversationID))
        try await held(ben, secondKey)
        await settle(ben)
        #expect(ben.activityKit.liveSnapshot().map(\.id) == [pushed.id])

        let benTag = try #require(await ben.facts.snapshot().signedInAccountTag)
        let secondEnd = try #require(await ben.facts.snapshot().foldsByKey[secondKey]).endServerMs
        let own = ben.activityKit.deliverPushToStart(
            accountTag: benTag, key: secondKey,
            content: CountdownCardContent(endServerMs: secondEnd, zero: false, stamp: stamp + 21), staleWallMs: nil
        )
        await settle(ben)
        #expect(ben.activityKit.liveSnapshot().map(\.id) == [own.id])
        #expect(ben.activityKit.liveSnapshot().map(\.key) == [secondKey])
        clock.advanceServer(byMs: 60_000)
        await settle(ben)
        #expect(ben.activityKit.liveSnapshot().map(\.id) == [own.id])
    }

    /// The next countdown cannot have a card here (no push came and Plain may not start one: this
    /// person did not answer it): the first's card stays as it was, never none, and shows its own
    /// countdown again once the wait for the server is over.
    @Test func aPastZeroCardStaysWhenTheNextOneCannotHaveACard() async throws {
        let (ben, clock, anaDevice, conversationID, key, tempDir) = try await recipientSetup("after-zero-none")
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            Task { await ben.runner.stop(); await ben.device.engine.setActive(false); await anaDevice.engine.setActive(false) }
        }
        let (firstKey, pushed, _) = try await pushedPastZero(ben, clock, anaDevice, conversationID, key)
        let secondKey = try key(await sendCountdown(anaDevice, "Second", seconds: 1800, in: conversationID))
        try await held(ben, secondKey)
        await settle(ben)
        clock.advanceServer(byMs: CountdownChoices.handoffWaitMs + 1_000)
        await settle(ben)
        #expect(ben.activityKit.liveSnapshot().map(\.id) == [pushed.id])
        #expect(ben.recordStore.snapshot().records[firstKey]?.key == firstKey)
    }

    /// The next countdown is cancelled before any card shows it: the first's card is not taken
    /// for nothing; it stays the first's.
    @Test func aCancelledNextOneLeavesThePastZeroCard() async throws {
        let (ben, clock, anaDevice, conversationID, key, tempDir) = try await recipientSetup("after-zero-cancel")
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            Task { await ben.runner.stop(); await ben.device.engine.setActive(false); await anaDevice.engine.setActive(false) }
        }
        let (firstKey, pushed, _) = try await pushedPastZero(ben, clock, anaDevice, conversationID, key)
        let secondID = await sendCountdown(anaDevice, "Second", seconds: 1800, in: conversationID)
        let secondKey = try key(secondID)
        // Accepted first (a cancel needs it acked and running); no card shows it before the cancel.
        try await held(ben, secondKey)
        try await eventually("ana's second is acked and cancelled") {
            (try? await anaDevice.engine.changeCountdown(
                messageID: secondID, conversationID: conversationID, change: .cancel, words: "Cancelled"
            )) != nil
        }
        try await eventually("ben folds the second as cancelled") {
            await ben.facts.snapshot().foldsByKey[secondKey]?.state == .cancelled
        }
        await settle(ben)
        #expect(ben.activityKit.liveSnapshot().map(\.id) == [pushed.id])
        #expect(ben.activityKit.liveSnapshot().map(\.key) == [firstKey])
        #expect(ben.recordStore.snapshot().records[firstKey]?.key == firstKey)
    }

    /// Two senders: the recipient's own countdown past zero and the other person's new one are
    /// two cards, as they should be; nothing hands one to the other.
    @Test func anotherSendersCountdownAfterZeroIsASecondCard() async throws {
        let (ben, clock, anaDevice, conversationID, key, tempDir) = try await recipientSetup("after-zero-two")
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            Task { await ben.runner.stop(); await ben.device.engine.setActive(false); await anaDevice.engine.setActive(false) }
        }
        let benAccount = try #require(ID16(uuidString: await ben.device.accountID))
        let conv = try #require(ID16(uuidString: conversationID))
        let benFirstID = await sendCountdown(ben.device, "Mine", seconds: 60, in: conversationID)
        let benFirstKey = CountdownBody.key(conversation: conv, sender: benAccount, clientID: try #require(ID16(uuidString: benFirstID)))
        try await held(ben, benFirstKey)
        await settle(ben)
        let mine = try #require(ben.activityKit.liveSnapshot().first)
        clock.advanceServer(byMs: 60_000 + 76_000)
        await settle(ben)

        let anaKey = try key(await sendCountdown(anaDevice, "Theirs", seconds: 600, in: conversationID))
        try await held(ben, anaKey)
        let benTag = try #require(await ben.facts.snapshot().signedInAccountTag)
        let anaEnd = try #require(await ben.facts.snapshot().foldsByKey[anaKey]).endServerMs
        let theirs = ben.activityKit.deliverPushToStart(
            accountTag: benTag, key: anaKey,
            content: CountdownCardContent(endServerMs: anaEnd, zero: false, stamp: Int64(clock.trueServerNowMs() / 1_000)),
            staleWallMs: nil
        )
        await settle(ben)
        #expect(await ben.facts.snapshot().foldsByKey[benFirstKey]?.replacedByKey == nil)
        #expect(Set(ben.activityKit.liveSnapshot().map(\.id)) == [mine.id, theirs.id])
        #expect(ben.activityKit.liveSnapshot().first { $0.id == mine.id }?.key == benFirstKey)
    }

    /// Ana's countdown of 60 s on Ben's phone as a pushed card, then its zero push, 76 s past
    /// zero (the owner's case).
    private func pushedPastZero(
        _ ben: Phone, _ clock: FakeClock, _ anaDevice: TestDevice, _ conversationID: String, _ key: (String) throws -> String
    ) async throws -> (String, CountdownCardSnapshot, Int64) {
        let firstKey = try key(await sendCountdown(anaDevice, "First", seconds: 60, in: conversationID))
        try await held(ben, firstKey)
        let benTag = try #require(await ben.facts.snapshot().signedInAccountTag)
        let firstEnd = try #require(await ben.facts.snapshot().foldsByKey[firstKey]).endServerMs
        let stamp = Int64(clock.trueServerNowMs() / 1_000)
        let pushed = ben.activityKit.deliverPushToStart(
            accountTag: benTag, key: firstKey,
            content: CountdownCardContent(endServerMs: firstEnd, zero: false, stamp: stamp), staleWallMs: nil
        )
        await settle(ben)
        clock.advanceServer(byMs: 60_000)
        ben.activityKit.deliverChannelContent(
            key: firstKey, content: CountdownCardContent(endServerMs: firstEnd, zero: true, stamp: stamp + 10), staleWallMs: nil
        )
        clock.advanceServer(byMs: 76_000)
        await settle(ben)
        #expect(ben.activityKit.liveSnapshot().map(\.id) == [pushed.id])
        #expect(ben.activityKit.liveSnapshot().first?.content.zero == true)
        return (firstKey, pushed, stamp)
    }

    private func recipientSetup(_ name: String) async throws -> (
        Phone, FakeClock, TestDevice, String, (String) throws -> String, URL
    ) {
        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "plain-cd-in-place-\(name)-\(UUID().uuidString)", directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let baseNowMs = UInt64(Date().timeIntervalSince1970 * 1_000)
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let server = FakeServer()
        await server.useNow { clock.trueServerNowMs() }
        let anaDevice = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: InMemorySecretStore())
        try await anaDevice.signUp(name: "ana", handle: "ana")
        await anaDevice.engine.setActive(true)
        let ben = try await makePhone("ben", server: server, directory: tempDir, clock: clock, baseNowMs: baseNowMs)
        let conversationID = try await anaDevice.engine.openConversation(withAccount: await ben.device.accountID)
        let anaAccount = try #require(ID16(uuidString: await anaDevice.accountID))
        let conv = try #require(ID16(uuidString: conversationID))
        let key: (String) throws -> String = { id in
            guard let client = ID16(uuidString: id) else { throw TimedOut(what: "a client id") }
            return CountdownBody.key(conversation: conv, sender: anaAccount, clientID: client)
        }
        return (ben, clock, anaDevice, conversationID, key, tempDir)
    }
}

