import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Synchronization
import Testing

/// A small queue page can end between a message and its edit or unsend. Unless the link is slow, it
/// shows together with the page after it (api §6 "What shows together").
@Suite(.serialized) struct HeldPageTests {
    private static let queue = "/v1/queue", ask = "GET /v1/queue"
    private static let small = FixedChoices.messagesFirstPageBytes
    private static let weak = 580.0, good = 5_000_000.0
    /// What waits for Ben: three texts fill the small page, their unsend and edit come behind it.
    private static let firstWords = ["hi", "gone", "old", "third"], outcome = ["hi", "<unsent>", "new", "third"]

    private struct Open {
        let pair: Pair, service: MessagesService, thread: MessagesThread
        var chat: String { pair.conversation }
        var ben: MessagesEngine { pair.ben.engine }

        @MainActor var shown: [String] { thread.messages.filter { !$0.isKeyChangeRow }.map { $0.content == .unsent ? "<unsent>" : $0.text ?? "" } }
        @MainActor var row: ConversationSummary? { service.conversations.first { $0.id == chat } }
        @MainActor var noticed: Noticed { Noticed(shown: shown, unread: row?.unreadCount ?? 0, line: row?.preview ?? "") }
    }

    /// What a person can see of the chat: its bubbles, its row's count and its line.
    private struct Noticed: Equatable {
        var shown: [String], unread: Int, line: String
    }

    private static func open(hold: Duration = .seconds(60), link: Double = good, folder: URL? = nil) async throws -> Open {
        let pair = try await Pair.make(folder: folder, configureBen: { $0.queuePageHold = hold })
        let o = try await Self.look(pair)
        _ = await pair.ana.send("hi", in: o.chat)
        try await eventually("hi shows") { await o.shown == ["hi"] }
        try await eventually("Ben's queue is empty") { await pair.server.queuedEnvelopes("ben") == 0 }
        try await o.ben.closeForTest()
        await pair.server.setLink("ben", perSecond: link)
        return o
    }

    private static func look(_ pair: Pair) async throws -> Open {
        let service = await MainActor.run { MessagesService(backend: pair.ben.engine) }
        try await eventually("Ben's service is ready") { await service.account.isReady }
        return Open(pair: pair, service: service, thread: await MainActor.run { service.thread(for: pair.conversation) })
    }

    private static func sendWithOutcomeBehind(_ o: Open) async throws {
        let ana = o.pair.ana, server = o.pair.server
        let gone = await ana.send("gone", in: o.chat), old = await ana.send("old", in: o.chat)
        _ = await ana.send("third", in: o.chat)
        try await eventually("three wait") { await server.queuedEnvelopes("ben") == 3 }
        try await ana.engine.unsend(messageID: gone, conversationID: o.chat)
        try await ana.engine.edit(messageID: old, conversationID: o.chat, text: "new")
        try await eventually("five wait") { await server.queuedEnvelopes("ben") == 5 }
        // In front, with the drain a test starts and no other.
        o.ben.pagePace.forget()
        await o.ben.setActiveForTest()
    }

    /// The first page came and the second is asked for.
    private static func secondAsked(_ o: Open) async throws -> Task<Bool, Never> {
        let server = o.pair.server, ben = o.ben
        await server.hold(ask, of: "ben")
        let drain = Task { await ben.drainQueue() }
        try await eventually("the first page is asked") { await server.waitingCount(ask) == 1 }
        await server.releaseNext(ask)
        try await eventually("the second is asked") { await server.waitingCount(ask) == 1 }
        return drain
    }

    private static func watch(_ o: Open) -> Task<[Noticed], Never> {
        Task { @MainActor in
            var seen: [Noticed] = []
            while !Task.isCancelled {
                if seen.last != o.noticed { seen.append(o.noticed) }
                await Task.yield()
            }
            return seen
        }
    }

    private static func asked(_ o: Open, since before: Int) async -> [Int?] {
        await Array(o.pair.server.pageBytes(queue, of: "ben").dropFirst(before))
    }

    private static func count(_ o: Open) async -> Int { await o.pair.server.pageBytes(queue, of: "ben").count }

    // MARK: What shows

    @Test func onAGoodLinkTheFirstWordsNeverShow() async throws {
        let o = try await Self.open(), server = o.pair.server
        try await Self.sendWithOutcomeBehind(o)
        let before = await Self.count(o), acks = await server.ackPlaces["ben"]
        let watch = Self.watch(o)
        let drain = try await Self.secondAsked(o)
        // Not stored, so not acknowledged, counted or read either.
        #expect(await o.pair.ben.texts(in: o.chat) == ["hi"])
        #expect(await server.queuedEnvelopes("ben") == 5)
        #expect(await server.ackPlaces["ben"] == acks)
        await server.release(Self.ask)
        #expect(await drain.value)
        try await eventually("the outcome shows") { await o.shown == Self.outcome }
        try await eventually("the row counts") { await o.row?.unreadCount ?? 0 > 0 }
        watch.cancel()
        for seen in await watch.value {
            #expect(seen.shown == ["hi"] || seen.shown == Self.outcome, "shown: \(seen)")
            #expect(!["gone", "old"].contains(seen.line), "the row: \(seen)")
        }
        #expect(await Self.asked(o, since: before) == [Self.small, nil])
        try await eventually("acknowledged") { await server.queuedEnvelopes("ben") == 0 }
        await o.pair.stop()
    }

    @Test func onASlowLinkEachPageShowsAtOnce() async throws {
        let o = try await Self.open(link: Self.weak), server = o.pair.server
        try await Self.sendWithOutcomeBehind(o)
        let drain = try await Self.secondAsked(o)
        try await eventually("the first page shows") { await o.shown == Self.firstWords }
        #expect(await server.waitingCount(Self.ask) == 1)
        await server.release(Self.ask)
        #expect(await drain.value)
        try await eventually("then the outcome") { await o.shown == Self.outcome }
        await o.pair.stop()
    }

    /// Nothing is behind it: no wait, and no second request.
    @Test func aPageThatReachesTheHeadShowsAtOnce() async throws {
        let o = try await Self.open(), ben = o.ben
        _ = await o.pair.ana.send("alone", in: o.chat)
        try await eventually("it waits") { await o.pair.server.queuedEnvelopes("ben") == 1 }
        ben.pagePace.forget()
        await ben.setActiveForTest()
        let before = await Self.count(o)
        // With a hold of 60 s this would run into the limit.
        #expect(try await within("the read", seconds: 20) { await ben.drainQueue() })
        #expect(await o.pair.ben.texts(in: o.chat) == ["hi", "alone"])
        #expect(await Self.asked(o, since: before) == [Self.small])
        await o.pair.stop()
    }

    /// The person's own text does not wait for the page that does.
    @Test func ownWordsGoOutMeanwhile() async throws {
        let o = try await Self.open(), server = o.pair.server
        try await Self.sendWithOutcomeBehind(o)
        let drain = try await Self.secondAsked(o)
        _ = await o.pair.ben.send("mine", in: o.chat)
        Task { await o.ben.sendDueNow(within: 20) }
        try await eventually("it shows and is sent") {
            let isSent = await o.pair.ben.item("mine", in: o.chat)?.delivery == .sent
            return await o.shown == ["hi", "mine"] && isSent
        }
        #expect(await server.waitingCount(Self.ask) == 1, "the page still waits")
        await server.release(Self.ask)
        #expect(await drain.value)
        try await eventually("all of it") { await Set(o.shown) == Set(Self.outcome + ["mine"]) }
        await o.pair.stop()
    }

    // MARK: How the wait ends

    /// The next answer is late: the page shows without it, and that same request brings the rest.
    @Test func theWaitHasABound() async throws {
        let o = try await Self.open(hold: .milliseconds(300)), server = o.pair.server
        try await Self.sendWithOutcomeBehind(o)
        let before = await Self.count(o)
        let drain = try await Self.secondAsked(o)
        try await eventually("the first page shows") { await o.shown == Self.firstWords }
        #expect(await server.waitingCount(Self.ask) == 1)
        await server.release(Self.ask)
        #expect(await drain.value)
        try await eventually("then the outcome") { await o.shown == Self.outcome }
        #expect(await Self.asked(o, since: before) == [Self.small, nil], "asked once")
        await o.pair.stop()
    }

    /// A read in front waits for one that began in the background. What that one asks for meanwhile is
    /// given up as well when it cannot come whole.
    @Test func aNextPageAskedWhileAReadInFrontWaitsCanBeGivenUp() async throws {
        let o = try await Self.open(), server = o.pair.server, ben = o.ben
        try await Self.sendWithOutcomeBehind(o)
        await ben.setActive(false)
        await server.dropCancelledRequests()
        await server.hold(Self.ask, of: "ben")
        let behind = Task { await ben.drainQueue() }
        try await eventually("the read in the background asks") { await server.waitingCount(Self.ask) == 1 }
        await ben.setActiveForTest()
        let first = Task { await ben.drainQueue() }
        try await eventually("one in front waits for it") { await ben.queueReadsForPageBehind.count == 1 }
        await ben.givePagesBehindUpForTest()
        await server.releaseNext(Self.ask)
        try await eventually("the one behind waits") { await ben.queueReadsBehind.count == 1 }
        try await eventually("the one in front asks") { await server.waitingCount(Self.ask) == 1 }
        first.cancel()
        await server.releaseNext(Self.ask)
        #expect(await !first.value)
        try await eventually("the one behind asks, now for a small page") { await server.waitingCount(Self.ask) == 1 }
        let second = Task { await ben.drainQueue() }
        try await eventually("a new one in front waits for it") { await ben.queueReadsForPageBehind.count == 1 }
        await server.releaseNext(Self.ask)
        try await eventually("its page is held for the next") { await ben.heldQueuePages == 1 }
        try await eventually("which is asked for") { await server.waitingCount(Self.ask) == 1 }
        await ben.givePagesBehindUpForTest()
        await server.releaseNext(Self.ask)
        try await eventually("the one behind waits again") { await ben.queueReadsBehind.count == 1 }
        await server.release(Self.ask)
        #expect(await second.value)
        #expect(await behind.value)
        try await eventually("the outcome shows") { await o.shown == Self.outcome }
        await o.pair.stop()
    }

    /// Rows expire while the page after the first is asked for. A loss is noted only when one of them
    /// was not in the first page, whether both are one batch or not.
    @Test(arguments: [good, weak], [true, false]) func anExpiryInTheNextPageIsALossOnlyPastTheFirst(link: Double, isLoss: Bool) async throws {
        let o = try await Self.open(link: link), server = o.pair.server, ben = o.ben
        let device = try #require(await ben.own?.device), place = await ben.committedQueue()
        try await Self.sendWithOutcomeBehind(o)
        let drain = try await Self.secondAsked(o)
        if link == Self.weak { try await eventually("the first page is stored") { await ben.committedQueue() == place + 3 } }
        #expect(await ben.heldQueuePages == (link == Self.good ? 1 : 0))
        await server.expireQueue(of: device, through: isLoss ? nil : place + 3)
        await server.release(Self.ask)
        #expect(await drain.value)
        #expect(await ben.notedLoss == isLoss)
        #expect(await ben.committedQueue() == place + 5)
        try await eventually("what came shows") { await o.shown == (isLoss ? Self.firstWords : Self.outcome) }
        await o.pair.stop()
    }

    @Test func aNextPageThatIsCutOffLeavesTheFirst() async throws {
        let o = try await Self.open(), server = o.pair.server
        try await Self.sendWithOutcomeBehind(o)
        let drain = try await Self.secondAsked(o)
        await server.timeOut(Self.ask, times: 1)
        await server.release(Self.ask)
        #expect(await !drain.value)
        #expect(await o.pair.ben.texts(in: o.chat) == Self.firstWords)
        #expect(await o.ben.drainQueue())
        #expect(await o.pair.ben.texts(in: o.chat) == Self.outcome)
        try await eventually("all acknowledged") { await server.queuedEnvelopes("ben") == 0 }
        await o.pair.stop()
    }

    @Test(arguments: [false, true]) func aQueueThatBeganAgainLosesNothing(isRefused: Bool) async throws {
        let o = try await Self.open(), server = o.pair.server
        let device = try #require(await o.ben.own?.device)
        try await Self.sendWithOutcomeBehind(o)
        let acks = await server.ackPlaces["ben"]
        let drain = try await Self.secondAsked(o)
        await server.takeBackQueue(of: device, by: 5)
        if isRefused { await server.refuse(Self.ask, times: 1, status: 400, code: "ack_ahead") }
        // While the held page is applied, new rows take its numbers.
        let after = (0..<5).map { "after \($0)" }, ana = o.pair.ana, chat = o.chat
        let isFirst = Mutex(true)
        await o.ben.setQueueBatchAfterStageForTest { _ in
            guard isFirst.withLock({ first in defer { first = false }; return first }) else { return }
            // Detached: this runs inside Ben's session.
            await Task.detached { for text in after { _ = await ana.send(text, in: chat) } }.value
            try? await eventually("they wait") { await server.queuedRows(of: device) == after.count }
        }
        // An acknowledgement that may go has gone before the drain resets its place.
        let ben = o.ben
        await ben.setQueuePageAppliedForTest { [weak ben] in await ben?.toldForTest() }
        await server.release(Self.ask)
        #expect(await !drain.value)
        await ben.setQueuePageAppliedForTest(nil)
        await o.ben.setQueueBatchAfterStageForTest(nil)
        #expect(await o.pair.ben.texts(in: o.chat) == Self.firstWords, "the held page came before")
        #expect(await server.ackPlaces["ben"] == acks)
        #expect(await server.queuedRows(of: device) == after.count)
        #expect(await o.ben.drainQueue())
        #expect(await o.pair.ben.texts(in: o.chat) == Self.firstWords + after)
        try await eventually("all acknowledged") { await server.queuedRows(of: device) == 0 }
        await o.pair.stop()
    }

    /// The same where nothing is held: the next page tells it while this one is being stored.
    @Test(arguments: [false, true]) func aQueueThatBeganAgainLosesNothingOnASlowLink(isRefused: Bool) async throws {
        let o = try await Self.open(link: Self.weak), server = o.pair.server, ben = o.ben
        let device = try #require(await ben.own?.device)
        try await Self.sendWithOutcomeBehind(o)
        let acks = await server.ackPlaces["ben"]
        let after = (0..<5).map { "after \($0)" }, ana = o.pair.ana, chat = o.chat
        let isFirst = Mutex(true)
        await ben.setQueueBatchAfterStageForTest { _ in
            guard isFirst.withLock({ first in defer { first = false }; return first }) else { return }
            try? await eventually("the next is asked") { await server.waitingCount(Self.ask) == 1 }
            await server.takeBackQueue(of: device, by: 5)
            if isRefused { await server.refuse(Self.ask, times: 1, status: 400, code: "ack_ahead") }
            await server.release(Self.ask)
            try? await eventually("it tells") { await ben.hasStoppedAcksForTest() }
            // Detached: this runs inside Ben's session.
            await Task.detached { for text in after { _ = await ana.send(text, in: chat) } }.value
            try? await eventually("they wait") { await server.queuedRows(of: device) == after.count }
        }
        await ben.setQueuePageAppliedForTest { [weak ben] in await ben?.toldForTest() }
        await server.hold(Self.ask, of: "ben")
        let drain = Task { await ben.drainQueue() }
        try await eventually("the first page is asked") { await server.waitingCount(Self.ask) == 1 }
        await server.releaseNext(Self.ask)
        #expect(await !drain.value)
        await ben.setQueuePageAppliedForTest(nil)
        await ben.setQueueBatchAfterStageForTest(nil)
        #expect(await o.pair.ben.texts(in: chat) == Self.firstWords)
        #expect(await server.ackPlaces["ben"] == acks)
        #expect(await server.queuedRows(of: device) == after.count)
        #expect(await ben.drainQueue())
        #expect(await o.pair.ben.texts(in: chat) == Self.firstWords + after)
        try await eventually("all acknowledged") { await server.queuedRows(of: device) == 0 }
        await o.pair.stop()
    }

    /// The early answer comes when its read has ended: the next read starts anew. By then new rows have
    /// passed the old place, and nothing else would tell.
    @Test(arguments: [false, true]) func anEarlyAnswerAfterItsReadLosesNothing(isRefused: Bool) async throws {
        let o = try await Self.open(link: Self.weak), server = o.pair.server, ben = o.ben
        let device = try #require(await ben.own?.device)
        try await Self.sendWithOutcomeBehind(o)
        let place = await ben.committedQueue()
        let isFirst = Mutex(true), lent = Mutex<SessionStore?>(nil)
        await ben.setQueueBatchAfterStageForTest { _ in
            guard isFirst.withLock({ first in defer { first = false }; return first }) else { return }
            try? await eventually("the next is asked") { await server.waitingCount(Self.ask) == 1 }
            // The page is not stored, which ends the read.
            let store = await ben.lendStoreForTest()
            lent.withLock { $0 = store }
        }
        await server.hold(Self.ask, of: "ben")
        let drain = Task { await ben.drainQueue() }
        try await eventually("the first page is asked") { await server.waitingCount(Self.ask) == 1 }
        await server.releaseNext(Self.ask)
        #expect(await !drain.value)
        await ben.setQueueBatchAfterStageForTest(nil)
        await ben.returnStoreForTest(try #require(lent.withLock { $0 }))
        #expect(await ben.committedQueue() == place)

        await server.takeBackQueue(of: device, by: place + 5)
        if isRefused { await server.refuse(Self.ask, times: 1, status: 400, code: "ack_ahead") }
        await server.release(Self.ask)
        try await eventually("a reset is owed") { await ben.owesQueueResetForTest() }
        try await Self.newRowsPass(place, device, o)
    }

    /// The held page tells that the queue began again while the store is lent out: it comes back with
    /// the old place.
    @Test func aResetWithTheStoreLentOutLosesNothing() async throws {
        let o = try await Self.open(), server = o.pair.server, ben = o.ben
        let device = try #require(await ben.own?.device)
        try await Self.sendWithOutcomeBehind(o)
        let drain = try await Self.secondAsked(o)
        await server.takeBackQueue(of: device, by: 1000)
        let lent = Mutex<SessionStore?>(nil)
        await ben.setQueuePageAppliedForTest { [weak ben] in
            await ben?.toldForTest()
            let store = await ben?.lendStoreForTest()
            lent.withLock { $0 = store }
        }
        await server.release(Self.ask)
        #expect(await !drain.value)
        await ben.setQueuePageAppliedForTest(nil)
        await ben.returnStoreForTest(try #require(lent.withLock { $0 }))
        let place = await ben.committedQueue()
        #expect(place > 0, "the held page is stored")
        try await Self.newRowsPass(place, device, o)
    }

    private static func newRowsPass(_ place: UInt64, _ device: ID16, _ o: Open) async throws {
        let server = o.pair.server, before = await o.pair.ben.texts(in: o.chat)
        let new = (0..<Int(place) + 3).map { "new \($0)" }
        for text in new { _ = await o.pair.ana.send(text, in: o.chat) }
        try await eventually("they wait") { await server.queuedRows(of: device) == new.count }
        #expect(await o.ben.drainQueue())
        #expect(await o.pair.ben.texts(in: o.chat) == before + new)
        try await eventually("all acknowledged") { await server.queuedRows(of: device) == 0 }
        await o.pair.stop()
    }

    private static func stream(_ o: Open, behind rows: UInt64 = 0) async throws -> Task<Void, Never> {
        let ben = o.ben, place = await ben.committedQueue() + rows
        let request = try await ben.api.request("GET", "/v1/events?after=\(place)", token: #require(ben.token))
        let (_, chunks) = try await o.pair.server.stream(for: request)
        return Task { _ = await ben.readStream(chunks, resets: 0) }
    }

    /// The open stream brings rows meanwhile, those of the held page or only those behind it: all of
    /// them wait.
    @Test(arguments: [0, 3]) func rowsOfTheStreamWaitForTheHeldPage(behind: UInt64) async throws {
        let o = try await Self.open(), server = o.pair.server, ben = o.ben
        try await Self.sendWithOutcomeBehind(o)
        let watch = Self.watch(o)
        let drain = try await Self.secondAsked(o)
        let stream = try await Self.stream(o, behind: behind)
        try await eventually("a row waits") { await ben.heldQueuePageWaiters.count == 1 }
        #expect(await o.pair.ben.texts(in: o.chat) == ["hi"])
        await server.release(Self.ask)
        #expect(await drain.value)
        try await eventually("the outcome shows") { await o.shown == Self.outcome }
        watch.cancel()
        for seen in await watch.value { #expect(seen.shown == ["hi"] || seen.shown == Self.outcome, "shown: \(seen)") }
        stream.cancel()
        await stream.value
        await o.pair.stop()
    }

    /// The bound ends the wait: the held page comes first, then what the stream brought, in order.
    @Test func afterTheBoundTheStreamsRowsFollow() async throws {
        let o = try await Self.open(hold: .seconds(2)), server = o.pair.server, ben = o.ben
        try await Self.sendWithOutcomeBehind(o)
        for text in ["later 1", "later 2"] { _ = await o.pair.ana.send(text, in: o.chat) }
        try await eventually("seven wait") { await server.queuedEnvelopes("ben") == 7 }
        let watch = Self.watch(o), all = Self.outcome + ["later 1", "later 2"]
        let drain = try await Self.secondAsked(o)
        let stream = try await Self.stream(o, behind: 3)
        try await eventually("a row waits") { await ben.heldQueuePageWaiters.count == 1 }
        try await eventually("all show, the next page still on its way") { await o.shown == all }
        #expect(await server.waitingCount(Self.ask) == 1)
        await server.release(Self.ask)
        #expect(await drain.value)
        #expect(await o.pair.ben.texts(in: o.chat) == all)
        watch.cancel()
        // Nothing of the stream's before the held page, and nothing twice.
        for seen in await watch.value where seen.shown != ["hi"] {
            #expect(seen.shown.count >= Self.outcome.count && Set(seen.shown).count == seen.shown.count, "shown: \(seen)")
            #expect(!seen.shown.contains("later 2") || seen.shown == all, "shown: \(seen)")
        }
        try await eventually("all acknowledged") { await server.queuedEnvelopes("ben") == 0 }
        stream.cancel()
        await stream.value
        await o.pair.stop()
    }

    /// The next page came while the first was still being applied: its own wait counts from then.
    @Test func theBoundCountsFromTheArrival() async throws {
        let hold = Duration.milliseconds(300)
        let o = try await Self.open(hold: hold), server = o.pair.server, ben = o.ben
        // One short row fills no small page beside a long one, and is too short to tell the speed.
        let texts = ["short", String(repeating: "b", count: 2_500), "third", "fourth"]
        for text in texts { _ = await o.pair.ana.send(text, in: o.chat) }
        try await eventually("all wait") { await server.queuedEnvelopes("ben") == texts.count }
        ben.pagePace.forget()
        await ben.setActiveForTest()
        let before = await Self.count(o), isFirst = Mutex(true)
        await ben.setQueueRowBeforeHandle {
            guard isFirst.withLock({ first in defer { first = false }; return first }) else { return }
            await server.releaseNext(Self.ask)
            let isOver = ContinuousClock.now + hold * 5
            try? await eventually("its time is over") { ContinuousClock.now > isOver }
        }
        let drain = try await Self.secondAsked(o)
        try await eventually("the second page shows") { await o.shown.contains(texts[1]) }
        try await eventually("the third is asked") { await server.waitingCount(Self.ask) == 1 }
        #expect(await ben.queueHoldsBegunForTest == 1)
        await server.release(Self.ask)
        #expect(await drain.value)
        #expect(await Self.asked(o, since: before) == [Self.small, Self.small, nil])
        #expect(await o.pair.ben.texts(in: o.chat) == ["hi"] + texts)
        await o.pair.stop()
    }

    /// A second read has its place and has not asked when Plain leaves the front: it waits too.
    @Test func aSecondReadWaitsWhenPlainLeavesTheFront() async throws {
        let o = try await Self.open(), server = o.pair.server, ben = o.ben
        try await Self.sendWithOutcomeBehind(o)
        let drain = try await Self.secondAsked(o)
        let place = Gate(), stage = Gate()
        await ben.setQueuePlaceReadForTest { await place.pass() }
        let second = Task { await ben.drainQueue() }
        try await eventually("the second read has its place") { await place.waiting == 1 }
        await ben.setQueueBatchAfterStageForTest { _ in await stage.pass() }
        let leaving = Task { await ben.setActive(false) }
        try await eventually("the held page is being applied") { await stage.waiting == 1 }
        let before = await Self.count(o)
        await place.open()
        try await eventually("the second read waits") { await ben.heldQueuePageWaiters.count == 1 }
        #expect(await Self.count(o) == before)
        await stage.open()
        await server.release(Self.ask)
        _ = await drain.value
        #expect(await second.value)
        await leaving.value
        #expect(await Self.asked(o, since: before).allSatisfy { $0 == nil })
        #expect(await o.pair.ben.texts(in: o.chat) == Self.outcome)
        await o.pair.stop()
    }

    /// Nothing of a held page is stored or acknowledged, so the next start gets it again.
    @Test func aKillDuringTheWaitLosesNothing() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-held-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let o = try await Self.open(folder: folder), server = o.pair.server, ben = o.ben, pair = o.pair
        try await Self.sendWithOutcomeBehind(o)
        let acks = await server.ackPlaces["ben"]
        let drain = try await Self.secondAsked(o)
        // The process is gone: its session writes and asks nothing more.
        let base = await ben.killForTest()
        await server.release(Self.ask)
        #expect(await !drain.value)
        base?.close()
        await pair.ben.probe.stop()
        #expect(await server.ackPlaces["ben"] == acks)
        #expect(await server.queuedEnvelopes("ben") == 5)
        let clock = pair.clock
        let back = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: pair.ben.secrets, directory: folder.appending(path: "ben"),
            sleep: pair.sleep, now: { clock.now }, configure: { $0.queuePageHold = .seconds(60) }
        )
        let next = try await Self.look(Pair(
            server: server, ana: pair.ana, ben: back, conversation: o.chat, sleeps: pair.sleeps, clock: clock, sleep: pair.sleep, pictureWait: pair.pictureWait
        ))
        #expect(await back.texts(in: o.chat) == ["hi"])
        let watch = Self.watch(next)
        await back.engine.setActive(true)
        try await eventually("the outcome shows") { await next.shown == Self.outcome }
        watch.cancel()
        for seen in await watch.value { #expect(!seen.shown.contains("gone") && !seen.shown.contains("old"), "shown: \(seen)") }
        try await eventually("acknowledged") { await server.queuedEnvelopes("ben") == 0 }
        await next.pair.stop()
    }

    /// The store is closed and opened again while a page is held: what was read for the old one is not
    /// written into the new one.
    @Test func aHeldPageIsNotWrittenIntoAnotherStore() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-held-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let o = try await Self.open(folder: folder), server = o.pair.server, ben = o.ben
        try await Self.sendWithOutcomeBehind(o)
        let acks = await server.ackPlaces["ben"]
        let drain = try await Self.secondAsked(o)
        try await eventually("the page is held") { await ben.queueHoldsBegunForTest == 1 }
        try #require(await ben.reopenStoreForTest())
        await server.release(Self.ask)
        #expect(await !drain.value)
        #expect(await o.pair.ben.texts(in: o.chat) == ["hi"])
        #expect(await server.ackPlaces["ben"] == acks)
        #expect(await server.queuedEnvelopes("ben") == 5)
        #expect(await ben.heldQueuePages == 0)
        #expect(await ben.drainQueue())
        #expect(await o.pair.ben.texts(in: o.chat) == Self.outcome)
        try await eventually("acknowledged") { await server.queuedEnvelopes("ben") == 0 }
        await o.pair.stop()
    }

    /// A history page finds the link slow: the held page shows, though the next is still on its way.
    @Test func aLinkFoundSlowEndsTheWait() async throws {
        let o = try await Self.open(), server = o.pair.server, ben = o.ben
        try await Self.sendWithOutcomeBehind(o)
        let drain = try await Self.secondAsked(o)
        await server.timeOut("/v1/history/records", times: 1)
        let history = Task { await ben.readHistory() }
        try await eventually("the first page shows") { await o.shown == Self.firstWords }
        #expect(await server.waitingCount(Self.ask) == 1)
        await server.release(Self.ask)
        #expect(await drain.value)
        _ = await history.value
        #expect(await o.pair.ben.texts(in: o.chat) == Self.outcome)
        await o.pair.stop()
    }

    /// Stored first, and the read in the background begins behind it.
    @Test func leavingTheFrontStoresIt() async throws {
        let o = try await Self.open(), server = o.pair.server, ben = o.ben
        try await Self.sendWithOutcomeBehind(o)
        let before = await Self.count(o)
        let drain = try await Self.secondAsked(o)
        await ben.setActive(false)
        let background = Task { await ben.drainQueue() }
        try await eventually("the held page is stored") { await o.pair.ben.texts(in: o.chat) == Self.firstWords }
        await server.release(Self.ask)
        _ = await drain.value
        #expect(await background.value)
        #expect(await o.pair.ben.texts(in: o.chat) == Self.outcome)
        #expect(await Self.asked(o, since: before).dropFirst().allSatisfy { $0 == nil })
        await o.pair.stop()
    }

    @Test func aSignOutTakesItAway() async throws {
        let o = try await Self.open(), server = o.pair.server, ben = o.ben
        try await Self.sendWithOutcomeBehind(o)
        let acks = await server.ackPlaces["ben"]
        let drain = try await Self.secondAsked(o)
        try await ben.signOut()
        await server.release(Self.ask)
        #expect(await !drain.value)
        #expect(await ben.heldQueuePages == 0)
        #expect(await server.ackPlaces["ben"] == acks)
        await o.pair.stop()
    }

    // MARK: Sizes

    @Test func noWriteIsLargerThanForOnePage() async throws {
        let o = try await Self.open(), ben = o.ben, server = o.pair.server
        let texts = (0..<FixedChoices.messagesQueuePage + 6).map { "text \($0)" }
        for text in texts { _ = await o.pair.ana.send(text, in: o.chat) }
        try await eventually("all wait", seconds: 60) { await server.queuedEnvelopes("ben") == texts.count }
        ben.pagePace.forget()
        await ben.setActiveForTest()
        let largest = Mutex(0)
        await ben.setQueueBatchAfterStageForTest { count in largest.withLock { $0 = max($0, count) } }
        #expect(await ben.drainQueue())
        #expect(largest.withLock { $0 } <= FixedChoices.messagesQueuePage + 1)
        #expect(await Set(o.pair.ben.texts(in: o.chat)).isSuperset(of: texts.suffix(100)))
        try await eventually("all acknowledged") { await server.queuedEnvelopes("ben") == 0 }
        await o.pair.stop()
    }

    @Test func aBackgroundReadAsksForWholePages() async throws {
        let o = try await Self.open()
        try await Self.sendWithOutcomeBehind(o)
        await o.ben.setActive(false)
        let before = await Self.count(o)
        #expect(await o.ben.drainQueue())
        #expect(await Self.asked(o, since: before) == [nil])
        #expect(await o.pair.ben.texts(in: o.chat) == Self.outcome)
        await o.pair.stop()
    }

    /// A background read that is stopped while it waits ends at once.
    @Test func aStoppedReadDoesNotWaitForTheOneInFront() async throws {
        let o = try await Self.open(link: Self.weak), server = o.pair.server, ben = o.ben
        try await Self.sendWithOutcomeBehind(o)
        await ben.setActive(false)
        await server.dropCancelledRequests()
        await server.hold(Self.ask, of: "ben")
        let background = Task { await ben.drainQueue() }
        try await eventually("the whole page is asked") { await server.waitingCount(Self.ask) == 1 }
        await ben.setActiveForTest()
        let front = Task { await ben.drainQueue() }
        try await eventually("it is waited for") { await ben.queueReadsForPageBehind.count == 1 }
        try #require(await ben.pageBehindForTest()).cannotComeForTest()
        await server.releaseNext(Self.ask)
        try await eventually("the read waits") { await ben.queueReadsBehind.count == 1 }
        try await eventually("the small one is asked") { await server.waitingCount(Self.ask) == 1 }
        background.cancel()
        #expect(await !background.value)
        #expect(await server.waitingCount(Self.ask) == 1)
        await server.release(Self.ask)
        #expect(await front.value)
        await o.pair.stop()
    }

    @Test func onlyANextPageThatComesInTimeIsWaitedFor() {
        func pace(_ transfer: Double, wait: Double, bytes: Int = 3_500) -> PagePace {
            let pace = PagePace()
            pace.arrived(bytes, rows: 3, to: pace.queuePage, in: AnswerTime(wait: .seconds(wait), transfer: .seconds(transfer)))
            return pace
        }
        let bound = FixedChoices.messagesQueuePageHold
        #expect(pace(0.01, wait: 0.05).nextComes(within: bound, rowsLeft: 200), "a good link")
        #expect(pace(0.01, wait: 0.6).nextComes(within: bound, rowsLeft: 5), "a satellite with a few rows left")
        #expect(!pace(0.01, wait: 0.6).nextComes(within: bound, rowsLeft: 200))
        #expect(!pace(6, wait: 1).nextComes(within: bound, rowsLeft: 1), "5 kbit/s")
        // Too short to size a page by, but quick.
        #expect(pace(0.01, wait: 0.05, bytes: 1_200).nextComes(within: bound, rowsLeft: 9))
        #expect(!PagePace().nextComes(within: bound, rowsLeft: 1), "nothing is known")
    }
}

private actor Gate {
    private var isOpen = false, waiters: [CheckedContinuation<Void, Never>] = []
    var waiting: Int { waiters.count }
    func pass() async {
        if !isOpen { await withCheckedContinuation { waiters.append($0) } }
    }
    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}

extension MessagesEngine {
    fileprivate var queueRowsAskedForTest: Int? { scope?.queuePage.rows }

    /// Returns once what the last batch owes the server was tried.
    fileprivate func hasStoppedAcksForTest() -> Bool { scope?.acksStopped == true }
    fileprivate func toldForTest() async { await scope?.telling?.value }
    fileprivate func owesQueueResetForTest() -> Bool { scope?.queueResetOwed == true }

    /// As while the ledger is made again: the session has another lease for a while, then its own.
    fileprivate func lendStoreForTest() -> SessionStore? {
        guard let s = scope, let store = s.store else { return nil }
        s.store = SessionStore(base: store.base)
        return store
    }
    fileprivate func returnStoreForTest(_ store: SessionStore) { scope?.store = store }

    /// The store it had, still to be closed.
    /// True when another store is open now.
    fileprivate func reopenStoreForTest() async -> Bool {
        let old = current.store
        current.store = nil
        old?.base.close()
        forgetStoreCaches()
        await openEnrolledStore()
        return current.store != nil && old?.sameLease(current.store) == false
    }

    fileprivate func killForTest() -> MessagesStore? {
        let base = current.store?.base
        active = false
        current.retire()
        endQueueHolds()
        return base
    }
}
