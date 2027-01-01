import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Plain comes to the front while a read of the queue begun in the background is on its way: its page
/// is waited for, unless it cannot come whole (api §6 "Page size in bytes"). Then it is given up for
/// the small one in front, and its read goes on behind. What waits for that read still gets its answer.
@Suite(.serialized, .timeLimit(.minutes(2))) struct FrontReadTests {
    private static let ask = "GET /v1/queue"

    private struct People {
        let server: FakeServer, ana: TestDevice, ben: TestDevice, chat: String
        func stop() async {
            for person in [ana, ben] {
                await person.engine.setActive(false)
                await person.probe.stop()
            }
        }
    }

    /// Ben's Plain is in the background, and the server holds his reads of the queue.
    private static func people() async throws -> People {
        let server = FakeServer()
        func person(_ name: String) async throws -> TestDevice {
            let device = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", sleep: CountdownEngineTests.fastSleep)
            try await device.signUp(name: name, handle: name)
            await device.engine.setActive(true)
            try await eventually("stream") { await device.probe.connection == .connected }
            return device
        }
        let ana = try await person("ana"), ben = try await person("ben")
        let chat = try await ana.engine.openConversation(withAccount: await ben.accountID)
        _ = await ana.send("hi", in: chat)
        try await eventually("Ben has hi") { await ben.texts(in: chat) == ["hi"] }
        try await eventually("acknowledged") { await server.queuedEnvelopes("ben") == 0 }
        await ben.engine.setActive(false)
        try await ben.engine.closeForTest()
        await server.dropCancelledRequests()
        await server.hold(ask, of: "ben")
        return People(server: server, ana: ana, ben: ben, chat: chat)
    }

    private static func countdown(_ p: People) async throws -> String {
        let id = Identifiers.makeClientID(nowMs: await p.ana.engine.nowMs).uuidString
        await p.ana.engine.send(
            OutgoingMessage(text: "I'm on", countdown: OutgoingCountdown(durationS: 600, words: "10 min", emptyText: "On in 10 min")),
            id: id, sentAt: Date(), conversationID: p.chat
        )
        try await eventually("it waits for Ben") { await p.server.queuedEnvelopes("ben") == 1 }
        return id
    }

    private static func item(_ d: TestDevice, _ id: String, in chat: String) async -> MessageItem? {
        await d.engine.messages(conversationID: chat, limit: 50).items.first { $0.id == id }
    }

    /// `work`'s read is given up and waits; the one in front is on its way.
    private static func meet(_ p: People, front: @escaping @Sendable () async -> Void) async throws {
        try await eventually("the read in the background asks") { await p.server.waitingCount(ask) == 1 }
        await front()
        try await eventually("the one in front waits for it") { await p.ben.engine.queueReadsForPageBehind.count == 1 }
        try #require(await p.ben.engine.pageBehindForTest()).cannotComeForTest()
        await p.server.releaseNext(ask)
        try await eventually("the first waits") { await p.ben.engine.queueReadsBehind.count == 1 }
        try await eventually("the one in front asks") { await p.server.waitingCount(ask) == 1 }
    }

    // MARK: What was answered in a notification

    @Test func aReplyGoesOutOnce() async throws {
        let p = try await Self.people(), ben = p.ben.engine, server = p.server
        let benID = await p.ben.accountID
        let group = try await p.ana.engine.createGroup(name: "", memberAccountIDs: [benID])
        _ = await p.ana.send("dinner?", in: group)
        try await eventually("it waits for Ben") { await server.queuedEnvelopes("ben") == 1 }
        let thread = PushRef.ref(pushSecret: try PushSecret.ensure(in: p.ben.secrets), conversation: try #require(ID16(uuidString: group)))
        // The chat is not stored yet, so the reply reads the queue first.
        let reply = Task { await ben.replyFromNotification("yes!", conversationID: nil, pushThread: thread, originAccount: benID, within: 20) }
        try await Self.meet(p) { Task { await ben.setActive(true) } }
        await server.release(Self.ask)
        #expect(await reply.value == .sent)
        try await eventually("Ana has it") { await p.ana.texts(in: group).contains("yes!") }
        // Behind it in the same order: a second copy would be there by now.
        _ = await p.ben.send("after", in: group)
        try await eventually("and what came after") { await p.ana.texts(in: group).last == "after" }
        #expect(await p.ana.texts(in: group).filter { $0 == "yes!" }.count == 1)
        await p.stop()
    }

    @Test func aCountdownAnswerGoesOutOnce() async throws {
        let p = try await Self.people(), ben = p.ben.engine, server = p.server, chat = p.chat
        let id = try await Self.countdown(p)
        let answer = Task { try await ben.answerCountdown(.going, messageID: id, conversationID: chat) }
        try await Self.meet(p) { Task { await ben.setActive(true) } }
        await server.release(Self.ask)
        try await answer.value
        try await eventually("Ana counts Ben in") {
            await Self.item(p.ana, id, in: chat)?.countdown?.answers.contains { $0.person.handle == "ben" && $0.answer == .going } == true
        }
        _ = await p.ben.send("after", in: chat)
        try await eventually("and what came after") { await p.ana.texts(in: chat).last == "after" }
        #expect(await Self.item(p.ana, id, in: chat)?.reactions.map(\.count) == [1])
        await p.stop()
    }

    // MARK: A countdown's own reads

    @Test func aCountdownsCatchUpReachesTheHead() async throws {
        let p = try await Self.people(), ben = p.ben.engine
        let id = try await Self.countdown(p)
        let catchUp = Task { await ben.runCountdownCatchUp() }
        try await Self.meet(p) {
            await ben.setActiveForTest()
            Task { _ = await ben.drainQueue() }
        }
        await p.server.release(Self.ask)
        #expect(await catchUp.value)
        #expect(await Self.item(p.ben, id, in: p.chat)?.countdown?.phase == .running)
        await p.stop()
    }

    /// A tap's read has a time limit. Met behind the read in front, it ends as any read that is too
    /// slow: the tap may settle, and no full read is claimed until the one in front is through.
    @Test func aTapsReadKeepsItsTimeLimit() async throws {
        let p = try await Self.people(), ben = p.ben.engine
        let id = try await Self.countdown(p)
        let tag = try #require(await ben.currentSignedInCountdownAccountTag(ensureSecret: true))
        let store = try #require(await ben.store?.base)
        let tap: Int64 = 5
        let read = Task { await ben.catchUpForCountdownTap(throughLc: tap, within: 3) }
        let front = Task {
            try await Self.meet(p) {
                await ben.setActiveForTest()
                Task { _ = await ben.drainQueue() }
            }
        }
        try await front.value
        #expect(await !read.value)
        try await eventually("it waits no more") { await ben.queueReadsBehind.isEmpty }
        let cut = try await CountdownActionStore.readMeta(accountTag: tag, from: store)
        #expect(cut.readLc > tap)
        #expect(cut.fullReadLc <= tap)
        await p.server.release(Self.ask)
        try await eventually("the read in front is the full one") {
            (try? await CountdownActionStore.readMeta(accountTag: tag, from: store))?.fullReadLc ?? 0 > tap
        }
        #expect(await Self.item(p.ben, id, in: p.chat)?.countdown?.phase == .running)
        await p.stop()
    }

    @Test func aTapsReadInTimeIsAFullOne() async throws {
        let p = try await Self.people(), ben = p.ben.engine
        _ = try await Self.countdown(p)
        let read = Task { await ben.catchUpForCountdownTap(throughLc: 5, within: 60) }
        try await Self.meet(p) {
            await ben.setActiveForTest()
            Task { _ = await ben.drainQueue() }
        }
        await p.server.release(Self.ask)
        #expect(await read.value)
        await p.stop()
    }

    // MARK: An answer that has begun

    /// It is left to finish, and the read in front asks nothing beside it. Cut off, the read in front
    /// asks its small page at once.
    @Test(arguments: [false, true]) func anAnswerThatHasBegunIsLeftToFinish(isCut: Bool) async throws {
        let p = try await Self.people(), ben = p.ben.engine, server = p.server, queue = "/v1/queue"
        let id = try await Self.countdown(p)
        await server.release(Self.ask)
        await server.holdAnswers(queue, of: "ben", true)
        let before = await server.pageBytes(queue, of: "ben").count
        let behind = Task { await ben.drainQueue() }
        try await eventually("its answer begins") { await server.answersWaiting(queue) == 1 }
        ben.pagePace.forget()
        await ben.setActiveForTest()
        let front = Task { await ben.drainQueue() }
        try await eventually("the read in front waits for it") { await ben.queueReadsForPageBehind.count == 1 }
        #expect(await server.pageBytes(queue, of: "ben").count == before + 1)
        if isCut {
            await server.cutFirstAnswer(queue)
            #expect(await !behind.value)
            try await eventually("the read in front asks") { await server.answersWaiting(queue) == 1 }
        }
        await server.releaseAnswers(queue)
        #expect(await front.value)
        if !isCut { #expect(await behind.value) }
        #expect(await Self.item(p.ben, id, in: p.chat) != nil)
        let asked = await Array(server.pageBytes(queue, of: "ben").dropFirst(before).prefix(2))
        #expect(asked.first == .some(nil))
        #expect(asked.last == FixedChoices.messagesFirstPageBytes, "asked: \(asked)")
        #expect(await ben.queueReadsForPageBehind.isEmpty)
        await p.stop()
    }

    /// Nothing of it shows yet, or its pieces say that it comes in time: it is not
    /// ended, its rows come once, and the read in front returns when they are stored.
    @Test(arguments: [false, true], [false, true]) func aPageThatMayComeInTimeIsNotEnded(isSeen: Bool, plainLeaves: Bool) async throws {
        let p = try await Self.people()
        let ben = p.ben.engine, server = p.server, queue = "/v1/queue"
        let texts = (0..<20).map { "text \($0)" }
        for text in texts { _ = await p.ana.send(text, in: p.chat) }
        try await eventually("they wait for Ben") { await server.queuedEnvelopes("ben") == texts.count }
        if isSeen {
            await server.release(Self.ask)
            await server.holdAnswers(queue, of: "ben", true)
        }
        let before = await server.pageBytes(queue, of: "ben").count, rows = await server.queueRowsSent["ben"] ?? 0
        let behind = Task { await ben.drainQueue() }
        try await eventually("it is on its way") { isSeen ? await server.answersWaiting(queue) == 1 : await server.waitingCount(Self.ask) == 1 }
        if isSeen {
            // 113,000 bytes at 2,500 a second, of which 60 s are allowed.
            let start = try #require(await ben.pageBehindForTest()), sent = ContinuousClock.now
            start.begin(length: 113_000, end: sent + .seconds(60))
            start.came(10_000, at: sent + .seconds(4))
            start.came(12_500, at: sent + .seconds(5))
        }
        await ben.setActiveForTest()
        let front = Task { await ben.drainQueue() }
        try await eventually("the read in front waits for it") { await ben.queueReadsForPageBehind.count == 1 }
        #expect(await !ben.hasGivenUpPageForTest())
        if plainLeaves { await ben.setActive(false) }
        #expect(await server.waitingCount(Self.ask) == (isSeen ? 0 : 1))
        await server.releaseAnswers(queue)
        await server.release(Self.ask)
        #expect(await front.value)
        #expect(await p.ben.texts(in: p.chat) == ["hi"] + texts)
        #expect(await behind.value)
        #expect(await server.queueRowsSent["ben"] == rows + texts.count)
        #expect(await server.pageBytes(queue, of: "ben")[before] == nil)
        await p.stop()
    }

    /// Nobody is in front any more: a read that made way goes on, though the other's request hangs.
    @Test func leavingTheFrontEndsTheWaitBehindIt() async throws {
        let p = try await Self.people(), ben = p.ben.engine, server = p.server
        let id = try await Self.countdown(p)
        let behind = Task { await ben.drainQueue() }
        try await Self.meet(p) {
            await ben.setActiveForTest()
            Task { _ = await ben.drainQueue() }
        }
        await ben.setActive(false)
        try await eventually("the one behind asks beside it") { await server.waitingCount(Self.ask) == 2 }
        #expect(await ben.queueReadsBehind.isEmpty)
        await server.release(Self.ask)
        #expect(await behind.value)
        #expect(await Self.item(p.ben, id, in: p.chat) != nil)
        await p.stop()
    }

    /// Found while it is waited for, or known before.
    @Test(arguments: [false, true]) func anAnswerThatCannotComeWholeIsGivenUp(isKnown: Bool) async throws {
        let p = try await Self.people(), ben = p.ben.engine, server = p.server, queue = "/v1/queue"
        let id = try await Self.countdown(p)
        await server.release(Self.ask)
        await server.holdAnswers(queue, of: "ben", true)
        let behind = Task { await ben.drainQueue() }
        try await eventually("its answer begins") { await server.answersWaiting(queue) == 1 }
        let start = try #require(await ben.pageBehindForTest())
        // 226,000 bytes at 2,500 a second, of which 60 s are allowed.
        let sent = ContinuousClock.now
        start.begin(length: 226_000, end: sent + .seconds(60))
        start.came(10_000, at: sent + .seconds(4))
        if isKnown { start.came(12_500, at: sent + .seconds(5)) }
        await ben.setActiveForTest()
        let front = Task { await ben.drainQueue() }
        if !isKnown {
            try await eventually("the read in front waits for it") { await ben.queueReadsForPageBehind.count == 1 }
            start.came(12_500, at: sent + .seconds(5))
        }
        try await eventually("it is given up") { await ben.hasGivenUpPageForTest() }
        // The network ends a request that is given up.
        await server.cutFirstAnswer(queue)
        try await eventually("the one behind waits") { await ben.queueReadsBehind.count == 1 }
        try await eventually("the read in front asks") { await server.answersWaiting(queue) == 1 }
        await server.releaseAnswers(queue)
        #expect(await front.value)
        #expect(await behind.value)
        #expect(await Self.item(p.ben, id, in: p.chat) != nil)
        await p.stop()
    }

    @Test func anAnswerIsLateOnlyWhenItsPiecesSaySo() {
        let sent = ContinuousClock.now
        func isLate(length: Int64 = 100_000, _ pieces: (bytes: Int, second: Double)...) -> Bool {
            let start = AnswerStart(), isLate = Flag()
            start.ifLate { isLate.set() }
            start.begin(length: length, end: sent + .seconds(60))
            for piece in pieces { start.came(piece.bytes, at: sent + .seconds(piece.second)) }
            return isLate.isSet
        }
        #expect(!isLate((16_000, 10)), "one piece tells no speed")
        #expect(!isLate((16_000, 10), (32_000, 17)))
        #expect(isLate((16_000, 10), (32_000, 24)))
        #expect(!isLate((16_000, 10), (100_000, 59)), "it is all here")
        #expect(!isLate(length: -1, (16_000, 10), (32_000, 24)), "no length header")
    }

    /// Plain is stopped or leaves the front while it waits.
    @Test func aStoppedReadDoesNotWaitForThePage() async throws {
        let p = try await Self.people(), ben = p.ben.engine, server = p.server, queue = "/v1/queue"
        _ = try await Self.countdown(p)
        await server.release(Self.ask)
        await server.holdAnswers(queue, of: "ben", true)
        let behind = Task { await ben.drainQueue() }
        try await eventually("its answer begins") { await server.answersWaiting(queue) == 1 }
        await ben.setActiveForTest()
        let front = Task { await ben.drainQueue() }
        try await eventually("the read in front waits for it") { await ben.queueReadsForPageBehind.count == 1 }
        front.cancel()
        #expect(await !front.value)
        await server.releaseAnswers(queue)
        #expect(await behind.value)
        await p.stop()
    }

    // MARK: The read in front ends early

    /// The stream connects again after a failed read. What the other asks for now is small as well, so
    /// it is waited for and not asked for twice.
    @Test func aReadThatWentOnInFrontIsNotGivenUp() async throws {
        let p = try await Self.people(), ben = p.ben.engine, server = p.server
        let id = try await Self.countdown(p)
        let behind = Task { await ben.drainQueue() }
        try await Self.meet(p) {
            await ben.setActiveForTest()
            Task { _ = await ben.drainQueue() }
        }
        await server.timeOut("/v1/queue", times: 1)
        await server.releaseNext(Self.ask)
        try await eventually("the other asks again") { await server.waitingCount(Self.ask) == 1 }
        let again = Task { await ben.drainQueue() }
        try await eventually("a new read in front waits for it") { await ben.queueReadsForPageBehind.count == 1 }
        #expect(await server.waitingCount(Self.ask) == 1)
        await server.release(Self.ask)
        #expect(await again.value)
        #expect(await behind.value)
        #expect(await Self.item(p.ben, id, in: p.chat) != nil)
        await p.stop()
    }

    @Test(arguments: [false, true]) func theWaitingReadGoesOn(plainLeaves: Bool) async throws {
        let p = try await Self.people(), ben = p.ben.engine, server = p.server
        let id = try await Self.countdown(p)
        let behind = Task { await ben.drainQueue() }
        let front = Task {
            try? await eventually("Plain is in front") { await ben.active }
            return await ben.drainQueue()
        }
        try await Self.meet(p) { await ben.setActiveForTest() }
        if plainLeaves {
            await ben.setActive(false)
            front.cancel()
        } else {
            await server.timeOut("/v1/queue", times: 1)
        }
        await server.releaseNext(Self.ask)
        #expect(await !front.value)
        try await eventually("the other asks again") { await server.waitingCount(Self.ask) == 1 }
        await server.release(Self.ask)
        #expect(await behind.value)
        #expect(await Self.item(p.ben, id, in: p.chat) != nil)
        #expect(await ben.queueReadsBehind.isEmpty)
        // Whole again behind the front, small in it.
        #expect((await server.pageBytes("/v1/queue", of: "ben").last ?? nil == nil) == plainLeaves)
        await p.stop()
    }
}

extension AnswerStart {
    /// 226,000 bytes at 2,500 a second, of which 60 s are allowed.
    func cannotComeForTest() {
        let sent = ContinuousClock.now
        begin(length: 226_000, end: sent + .seconds(60))
        came(10_000, at: sent + .seconds(4))
        came(12_500, at: sent + .seconds(5))
    }
}

extension MessagesEngine {
    func pageBehindForTest() -> AnswerStart? { scope?.queueAsksBehind.values.first?.start }
    func givePagesBehindUpForTest() {
        for ask in scope?.queueAsksBehind.values.map(\.self) ?? [] { ask.start.cannotComeForTest() }
    }
    fileprivate func hasGivenUpPageForTest() -> Bool { scope?.queueAsksBehind.values.contains { $0.page.isCancelled } ?? false }
}
