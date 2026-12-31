import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import SQLite3
import Synchronization
import Testing

/// The acknowledgement and the read position go beside the line of batches (storage S6.8).
@Suite(.serialized) struct AckBesideTests {
    private static let ack = "POST /v1/queue/ack"

    /// Ben has Ana's "hi", read on screen, and nothing of it waits.
    private func open() async throws -> Pair {
        let pair = try await Pair.make()
        await pair.ben.engine.setVisible(true, conversationID: pair.conversation)
        _ = await pair.ana.send("hi", in: pair.conversation)
        try await settled(pair, "hi")
        return pair
    }

    /// Read, told to its sender and to the account's server copy, and acknowledged.
    private func settled(_ pair: Pair, _ text: String) async throws {
        let conversation = try #require(ID16(uuidString: pair.conversation))
        try await eventually("\(text) is settled") {
            let told = await pair.ana.item(text, in: pair.conversation)?.delivery == .read
            let marks = await marks(pair.ben), queued = await pair.server.queuedEnvelopes("ben")
            let read = await readSeq(pair), onServer = await pair.server.accountRead("ben", conversation)
            return told && queued == 0 && marks.acked == marks.committed && read > 0 && onServer == read
        }
    }

    private func readSeq(_ pair: Pair) async -> UInt64 {
        let store = await pair.ben.engine.store, conversation = pair.conversation
        let seq = (try? await store?.read { db in
            try Row.fetchOne(db, sql: "SELECT read_seq FROM conversation WHERE server_id = ?", arguments: [conversation]).map { $0["read_seq"] as Int64 }
        }) ?? nil
        return UInt64(seq ?? 0)
    }

    private func startDrain(_ engine: MessagesEngine) -> (Task<Bool, Never>, Flag) {
        let isDone = Flag()
        return (Task {
            let result = await engine.drainQueue()
            isDone.set()
            return result
        }, isDone)
    }

    private func pages(_ pair: Pair) async -> Int {
        await pair.server.requests(forAccount: "ben").filter { $0.hasPrefix("GET /v1/queue") }.count
    }

    private func isListed(_ pair: Pair, _ text: String) async -> Bool {
        let stored = await pair.ben.texts(in: pair.conversation).last == text
        let row = await pair.ben.probe.conversations.first { $0.id == pair.conversation }?.preview
        return stored && row?.contains(text) == true
    }

    private func marks(_ device: TestDevice) async -> (committed: UInt64, acked: UInt64) {
        let store = await device.engine.store
        let row = (try? await store?.read { db in
            try Row.fetchOne(db, sql: "SELECT queue_committed, queue_acked FROM account WHERE id = 1")
                .map { (committed: UInt64($0["queue_committed"] as Int64), acked: UInt64($0["queue_acked"] as Int64)) }
        }) ?? nil
        return row ?? (0, 0)
    }

    private func acks(_ pair: Pair) async -> Int {
        await pair.server.requests(forAccount: "ben").filter { $0 == Self.ack }.count
    }

    @Test(arguments: [true, false]) func aSecondTextShowsWhileARequestOfTheFirstHangs(isAck: Bool) async throws {
        let pair = try await open(), server = pair.server
        let held = isAck ? Self.ack : "\(pair.conversation)/read"
        await server.hold(held, of: "ben")
        _ = await pair.ana.send("one", in: pair.conversation)
        try await eventually("the first shows and its request hangs") {
            let listed = await isListed(pair, "one"), waits = await server.waitingCount(held)
            return listed && waits == 1
        }
        let start = ContinuousClock.now
        _ = await pair.ana.send("two", in: pair.conversation)
        try await eventually("the second shows", seconds: 10) { await isListed(pair, "two") }
        print("ack-beside: \(held.suffix(4)) held, second text after \(ContinuousClock.now - start)")
        #expect(await server.waitingCount(held) == 1, "one at a time")
        await server.release(held)
        try await settled(pair, "two")
        #expect(await pair.ben.texts(in: pair.conversation) == ["hi", "one", "two"])
        await pair.stop()
    }

    /// A held message's read position: what waits in line for it is only the store's work.
    @Test func aReadPositionFromOutsideABatchHoldsNoText() async throws {
        let pair = try await open(), server = pair.server, ben = pair.ben.engine, read = "\(pair.conversation)/read"
        await server.fail(read, times: 1, of: "ben")
        _ = await pair.ana.send("one", in: pair.conversation)
        try await eventually("its read position is lost") { await pair.ana.item("one", in: pair.conversation)?.delivery == .read }
        await server.hold(read, of: "ben")
        await ben.oweReadPosition(try #require(ID16(uuidString: pair.conversation)))
        try await within("the line goes on", seconds: 10) { await ben.recheckHeldInLine(.all) }
        try await eventually("it is asked") { await server.waitingCount(read) == 1 }
        _ = await pair.ana.send("two", in: pair.conversation)
        try await eventually("the text shows", seconds: 10) { await isListed(pair, "two") }
        await server.release(read)
        try await settled(pair, "two")
        await pair.stop()
    }

    @Test func manyBatchesShareTheNextAcknowledgement() async throws {
        let pair = try await open(), server = pair.server, before = await acks(pair)
        await server.hold(Self.ack, of: "ben")
        let texts = (1...5).map { "text \($0)" }
        for text in texts { _ = await pair.ana.send(text, in: pair.conversation) }
        try await eventually("all show", seconds: 10) { await isListed(pair, "text 5") }
        #expect(await pair.ben.texts(in: pair.conversation) == ["hi"] + texts)
        #expect(await acks(pair) == before + 1)
        await server.release(Self.ack)
        try await settled(pair, "text 5")
        #expect(await acks(pair) == before + 2)
        #expect(await server.ackPlaces["ben"]?.last == marks(pair.ben).committed)
        await pair.stop()
    }

    /// Rows that reached the phone and did not commit stay the server's, whatever is acknowledged
    /// beside them.
    @Test func onlyWhatTheStoreHasCommittedIsAcknowledged() async throws {
        let pair = try await open(), server = pair.server, ben = pair.ben.engine
        try await ben.closeForTest()
        _ = await pair.ana.send("one", in: pair.conversation)
        try await eventually("it waits") { await server.queuedEnvelopes("ben") == 1 }
        await server.hold(Self.ack, of: "ben")
        let first = Task { await ben.drainQueue() }
        try await eventually("its acknowledgement hangs") { await server.waitingCount(Self.ack) == 1 }
        let place = await ben.committedQueue()
        for text in ["two", "three"] { _ = await pair.ana.send(text, in: pair.conversation) }
        try await eventually("both wait") { await server.queuedEnvelopes("ben") == 3 }
        let refused = Mutex(0)
        await ben.setQueueBatchBeforeCommitForTest {
            refused.withLock { $0 += 1 }
            throw DatabaseError(resultCode: SQLITE_FULL)
        }
        let second = Task { await ben.drainQueue() }
        try await eventually("the store refused them") { refused.withLock { $0 } == 1 }
        await server.release(Self.ack)
        #expect(await first.value)
        #expect(await second.value == false)
        #expect(await ben.committedQueue() == place)
        #expect(await server.ackPlaces["ben"]?.last == place)
        #expect(await server.queuedEnvelopes("ben") == 2, "the refused rows are still the server's")
        await ben.setQueueBatchBeforeCommitForTest(nil)
        #expect(await ben.drainQueue())
        #expect(await pair.ben.texts(in: pair.conversation) == ["hi", "one", "two", "three"])
        #expect(await server.queuedEnvelopes("ben") == 0)
        await pair.stop()
    }

    /// The queue starts again at a lower number while an acknowledgement is on its way. `arrived`:
    /// the server has taken it and its answer is late; else it had not left the phone.
    @Test(arguments: [true, false]) func aResetNeverCrossesAnAcknowledgementOnItsWay(arrived: Bool) async throws {
        let pair = try await open(), server = pair.server, ben = pair.ben.engine, path = "/v1/queue/ack"
        try await ben.closeForTest()
        await server.dropCancelledRequests()
        let device = try #require(await ben.own?.device)
        for text in ["one", "two"] { _ = await pair.ana.send(text, in: pair.conversation) }
        try await eventually("both wait") { await server.queuedEnvelopes("ben") == 2 }
        if arrived { await server.holdAnswers(path, of: "ben", true) } else { await server.hold(Self.ack, of: "ben") }
        let first = Task { await ben.drainQueue() }
        try await eventually("the acknowledgement is on its way") {
            let answers = await server.answersWaiting(path), requests = await server.waitingCount(Self.ack)
            return answers + requests == 1
        }
        let old = await ben.committedQueue()
        await server.takeBackQueue(of: device, by: 2)
        _ = await pair.ana.send("three", in: pair.conversation)
        try await eventually("three waits") { await server.queuedRows(of: device) == 1 }
        #expect(await ben.drainQueue() == false, "a head below this place")
        #expect(await marks(pair.ben) == (0, 0))
        // The new numbers pass the old place.
        for text in ["four", "five"] { _ = await pair.ana.send(text, in: pair.conversation) }
        try await eventually("all wait") { await server.queuedRows(of: device) == 3 }
        if arrived {
            // Read at the new place, with the old answer still out: it is recorded nowhere.
            let second = Task { await ben.drainQueue() }
            try await eventually("the new place is acknowledged") { await server.answersWaiting(path) == 2 }
            #expect(await ben.committedQueue() > old)
            await server.releaseFirstAnswer(path)
            _ = await first.value
            #expect(await marks(pair.ben).acked == 0)
            await server.releaseAnswers(path)
            #expect(await second.value)
        } else {
            await server.release(Self.ack)
            _ = await first.value
            #expect(await server.queuedRows(of: device) == 3, "no unread row of the new numbers is acknowledged")
            #expect(await ben.drainQueue())
        }
        let end = await marks(pair.ben)
        #expect(end.committed > old && end.acked == end.committed)
        #expect(await pair.ben.texts(in: pair.conversation) == ["hi", "one", "two", "three", "four", "five"])
        #expect(await server.queuedRows(of: device) == 0)
        await pair.stop()
    }

    /// In the background Plain may stop as soon as the drain says it is done.
    @Test func aBackgroundDrainEndsAfterItsAcknowledgement() async throws {
        let pair = try await open(), server = pair.server, ben = pair.ben.engine
        try await ben.closeForTest()
        _ = await pair.ana.send("one", in: pair.conversation)
        try await eventually("it waits") { await server.queuedEnvelopes("ben") == 1 }
        await server.hold(Self.ack, of: "ben")
        let (drain, isDone) = startDrain(ben)
        try await eventually("shown, not acknowledged") {
            let listed = await isListed(pair, "one"), waits = await server.waitingCount(Self.ack)
            return listed && waits == 1
        }
        // Nothing may happen meanwhile: room for a drain that ends too early to show it.
        try await Task.sleep(for: .milliseconds(300))
        #expect(!isDone.isSet)
        await server.release(Self.ack)
        #expect(await drain.value)
        #expect(await server.queuedEnvelopes("ben") == 0)
        await pair.stop()
    }

    /// Nothing new comes, and the last batch's acknowledgement waits behind a read position.
    @Test func aBackgroundDrainOfAnEmptyPageEndsAfterTheRoundsBefore() async throws {
        let pair = try await open(), server = pair.server, ben = pair.ben.engine, read = "\(pair.conversation)/read"
        await server.hold(read, of: "ben")
        _ = await pair.ana.send("one", in: pair.conversation)
        try await eventually("its read position hangs") { await server.waitingCount(read) == 1 }
        _ = await pair.ana.send("two", in: pair.conversation)
        try await eventually("the second shows") { await isListed(pair, "two") }
        await server.hold(Self.ack, of: "ben")
        await ben.setActive(false)
        let asked = await pages(pair)
        let (drain, isDone) = startDrain(ben)
        try await eventually("the page is asked") { await pages(pair) == asked + 1 }
        // Nothing may happen meanwhile: room for a drain that ends too early to show it.
        try await Task.sleep(for: .milliseconds(300))
        #expect(!isDone.isSet, "the read position hangs")
        await server.release(read)
        try await eventually("the acknowledgement is tried") { await server.waitingCount(Self.ack) == 1 }
        #expect(!isDone.isSet, "the acknowledgement hangs")
        await server.release(Self.ack)
        #expect(await drain.value)
        try await settled(pair, "two")
        await pair.stop()
    }

    /// No round runs, and the store still owes one.
    @Test(arguments: [true, false]) func aBackgroundDrainTriesAnOwedAcknowledgementOnce(failsAgain: Bool) async throws {
        let pair = try await open(), server = pair.server, ben = pair.ben.engine
        await server.fail(Self.ack, times: failsAgain ? 1_000 : 1, of: "ben")
        let before = await acks(pair)
        _ = await pair.ana.send("one", in: pair.conversation)
        try await eventually("its acknowledgement failed") {
            let asked = await acks(pair), rests = await ben.roundsEnded
            return asked == before + 1 && rests
        }
        await ben.setActive(false)
        #expect(await ben.drainQueue())
        #expect(await acks(pair) == before + 2)
        let marks = await marks(pair.ben)
        #expect((marks.acked == marks.committed) == !failsAgain)
        await pair.stop()
    }

    /// Lost or refused, it stays owed in the store and goes at the first connect of the next launch.
    @Test(arguments: [true, false]) func anAcknowledgementOwedSurvivesARelaunch(isLost: Bool) async throws {
        let server = FakeServer(), secrets = InMemorySecretStore()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-ack-beside-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let ana = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x")
        let ben = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory)
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        if isLost {
            await server.fail(Self.ack, times: 1_000, of: "ben")
        } else {
            await server.refuse(Self.ack, times: 1_000, status: 429, code: "rate_limited", forAccount: "ben")
        }
        let chat = try await ana.engine.openConversation(withAccount: await ben.accountID)
        _ = await ana.send("one", in: chat)
        try await eventually("Ben has it") { await ben.texts(in: chat) == ["one"] }
        try await ben.engine.closeForTest()
        #expect(await server.queuedEnvelopes("ben") == 1)
        let left = await marks(ben)
        #expect(left.acked < left.committed)
        await ben.probe.stop()
        await server.fail(Self.ack, times: 0, of: "ben")
        await server.refuse(Self.ack, times: 0, status: 429, code: "rate_limited")
        let back = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory)
        try await eventually("Ben is back") { await back.probe.account.isReady }
        await back.engine.setActive(true)
        try await eventually("acknowledged") {
            let marks = await marks(back), queued = await server.queuedEnvelopes("ben")
            return queued == 0 && marks.acked == marks.committed
        }
        for d in [ana, back] {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    /// A page with no row in it: the place moves, is acknowledged, and the blocks are read again.
    @Test func aPageOfOnlyAnExpiryMovesThePlace() async throws {
        let pair = try await open(), server = pair.server, ben = pair.ben.engine, blocks = "GET /v1/blocks"
        let device = try #require(await ben.own?.device)
        try await ben.closeForTest()
        for text in ["one", "two"] { _ = await pair.ana.send(text, in: pair.conversation) }
        try await eventually("both wait") { await server.queuedRows(of: device) == 2 }
        await server.expireQueue(of: device)
        let old = await ben.committedQueue(), read = await server.requests(forAccount: "ben").filter { $0 == blocks }.count
        #expect(await ben.drainQueue())
        let end = await marks(pair.ben)
        #expect(end == (old + 2, old + 2))
        #expect(await server.ackPlaces["ben"]?.last == old + 2)
        try await eventually("the blocks are read again") { await server.requests(forAccount: "ben").filter { $0 == blocks }.count == read + 1 }
        #expect(await pair.ben.texts(in: pair.conversation) == ["hi"])
        await pair.stop()
    }

    /// The open stream still tells what expired in the old numbers.
    @Test func anExpiryOfTheOldNumbersMovesNoNewPlace() async throws {
        let pair = try await open(), server = pair.server, ben = pair.ben.engine
        let device = try #require(await ben.own?.device), old = await ben.committedQueue()
        await server.takeBackQueue(of: device, by: 2)
        #expect(await ben.drainQueue() == false)
        #expect(await ben.committedQueue() == 0)
        await server.hold("GET /v1/queue", of: "ben")
        await server.tellExpired(through: old)
        await server.dropStreams()
        // Asked for from the place left by what that stream told.
        try await eventually("the queue is asked again") { await server.waitingCount("GET /v1/queue") == 1 }
        for text in ["one", "two", "three"] { _ = await pair.ana.send(text, in: pair.conversation) }
        try await eventually("all wait") { await server.queuedRows(of: device) == 3 }
        await server.release("GET /v1/queue")
        try await settled(pair, "three")
        #expect(await pair.ben.texts(in: pair.conversation) == ["hi", "one", "two", "three"])
        await pair.stop()
    }
}

private extension MessagesEngine {
    var roundsEnded: Bool { scope?.telling == nil }
    func oweReadPosition(_ conversation: ID16) { scope?.readPositionsDue.insert(conversation) }
}
