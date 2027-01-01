import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import SQLite3
import Synchronization
import Testing

extension MessagesEngine {
    fileprivate func forgetChainForTest(_ conversation: ID16) { chains[conversation] = nil }
}

/// Rows that do not read, or that the store or the server refuses for good (messages-api.md §6
/// "Rows that fail"): never passed over in silence, and never in the way of the rows behind them.
@Suite(.serialized, .timeLimit(.minutes(2))) struct QueueRowFailureTests {
    private func seeded() async throws -> Pair {
        let pair = try await Pair.make()
        _ = await pair.ana.send("seed", in: pair.conversation)
        try await eventually("ben has seed") { await pair.ben.texts(in: pair.conversation) == ["seed"] }
        try await eventually("seed acknowledged") { await pair.server.queuedEnvelopes("ben") == 0 }
        return pair
    }

    private func send(_ texts: [String], _ pair: Pair) async throws {
        for text in texts {
            _ = await pair.ana.send(text, in: pair.conversation)
            try await eventually("\(text) is sent") { await pair.ana.item(text, in: pair.conversation)?.delivery ?? .sending >= .sent }
        }
    }

    /// Ben's store refuses a message with these words, as a value a constraint does not allow.
    private func refuse(_ words: String, _ pair: Pair) async throws {
        let store = try #require(await pair.ben.engine.store)
        try await store.write { db in
            try db.execute(sql: """
                CREATE TRIGGER refuse_words BEFORE INSERT ON message WHEN new.body = '\(words)'
                BEGIN SELECT RAISE(ABORT, 'refused'); END
                """)
        }
    }

    private func block(_ id: String, _ pair: Pair) async {
        await pair.server.inject(["kind": "block", "at": await pair.ben.engine.nowMs, "account_id": id, "blocked": true], to: "ben")
    }

    private func blocks(_ pair: Pair) async throws -> [String] {
        let store = try #require(await pair.ben.engine.store)
        return try await store.read { db in try String.fetchAll(db, sql: "SELECT account_id FROM block") }
    }

    // MARK: Rows that do not read

    @Test func aRowCutOffOnTheStreamIsReadFromTheQueue() async throws {
        let pair = try await seeded()
        await pair.server.cutNextMessage(to: "ben")
        let connects = await pair.server.streamConnects
        try await send(["cut", "after"], pair)
        try await eventually("ben has both", seconds: 10) { await pair.ben.texts(in: pair.conversation) == ["seed", "cut", "after"] }
        try await eventually("acknowledged") { await pair.server.queuedEnvelopes("ben") == 0 }
        try await eventually("connected again") { await pair.ben.probe.connection == .connected }
        // Ana's stream stays; Ben's opens once more.
        #expect(await pair.server.streamConnects == connects + 1)
        await pair.stop()
    }

    /// Its place is kept, and its sender's phone sends it again.
    @Test func anEnvelopeThatNeverReadsDoesNotEndTheStream() async throws {
        let pair = try await seeded()
        await pair.server.damageNextMessage(to: "ben", ["ct": "!!"])
        let connects = await pair.server.streamConnects
        try await send(["lost", "after"], pair)
        try await eventually("ben has both", seconds: 10) { await pair.ben.texts(in: pair.conversation) == ["seed", "lost", "after"] }
        try await eventually("acknowledged") { await pair.server.queuedEnvelopes("ben") == 0 }
        #expect(await pair.server.streamConnects == connects, "a row that never reads must not end the stream")
        await pair.stop()
    }

    @Test func anEnvelopeThatNeverReadsDoesNotFailItsPage() async throws {
        let pair = try await seeded()
        try await pair.ben.engine.closeForTest()
        try await send(["one"], pair)
        // A value of a newer format.
        await pair.server.damageNextMessage(to: "ben", ["notify": "later"])
        try await send(["lost", "two"], pair)
        #expect(await pair.ben.engine.drainQueue())
        #expect(await pair.ben.texts(in: pair.conversation) == ["seed", "one", "<unreadable>", "two"])
        #expect(await pair.server.queuedEnvelopes("ben") == 0)
        await pair.stop()
    }

    @Test func anotherKindThatNeverReadsDoesNotFailItsPage() async throws {
        let pair = try await seeded()
        try await pair.ben.engine.closeForTest()
        let blocked = ID16.random().uuidString
        await block("no account", pair)
        await block(blocked, pair)
        #expect(await pair.ben.engine.drainQueue())
        #expect(try await blocks(pair) == [blocked])
        await pair.stop()
    }

    // MARK: Rows that are refused

    @Test func aRowTheStoreRefusesDoesNotHoldBackItsPage() async throws {
        let pair = try await seeded()
        try await pair.ben.engine.closeForTest()
        try await send(["one", "bad", "two"], pair)
        try await refuse("bad", pair)
        #expect(await pair.ben.engine.drainQueue())
        #expect(await pair.ben.texts(in: pair.conversation) == ["seed", "one", "<unreadable>", "two"])
        #expect(await pair.server.queuedEnvelopes("ben") == 0)
        await pair.stop()
    }

    /// Only a new row is refused: sent again, it fills the place it has.
    @Test func aRowTheStoreRefusesDoesNotHoldBackTheStream() async throws {
        let pair = try await seeded()
        try await refuse("bad", pair)
        try await send(["bad", "after"], pair)
        try await eventually("ben has the next one", seconds: 10) { await pair.ben.texts(in: pair.conversation) == ["seed", "bad", "after"] }
        try await eventually("acknowledged") { await pair.server.queuedEnvelopes("ben") == 0 }
        await pair.stop()
    }

    @Test func anotherKindTheStoreRefusesDoesNotHoldBackItsPage() async throws {
        let pair = try await seeded()
        try await pair.ben.engine.closeForTest()
        let refused = ID16.random().uuidString, taken = ID16.random().uuidString
        let store = try #require(await pair.ben.engine.store)
        try await store.write { db in
            try db.execute(sql: """
                CREATE TRIGGER refuse_block BEFORE INSERT ON block WHEN new.account_id = '\(refused)'
                BEGIN SELECT RAISE(ABORT, 'refused'); END
                """)
        }
        await block(refused, pair)
        await block(taken, pair)
        #expect(await pair.ben.engine.drainQueue())
        #expect(try await blocks(pair) == [taken])
        await pair.stop()
    }

    /// A full disk or a locked file says nothing about the row: it stays the server's.
    @Test(arguments: [SQLITE_FULL, SQLITE_BUSY, SQLITE_LOCKED, SQLITE_IOERR, SQLITE_ERROR])
    func aStoreThatFailsForNowKeepsEveryRow(code: Int32) async throws {
        let pair = try await seeded()
        try await pair.ben.engine.closeForTest()
        try await send(["one", "two"], pair)
        let queued = await pair.server.queuedEnvelopes("ben")
        let fails = Mutex(true)
        await pair.ben.engine.setQueueBatchBeforeCommitForTest {
            if fails.withLock({ $0 }) { throw DatabaseError(resultCode: code) }
        }
        #expect(await pair.ben.engine.drainQueue() == false)
        #expect(await pair.ben.texts(in: pair.conversation) == ["seed"])
        #expect(await pair.server.queuedEnvelopes("ben") == queued)
        fails.withLock { $0 = false }
        #expect(await pair.ben.engine.drainQueue())
        #expect(await pair.ben.texts(in: pair.conversation) == ["seed", "one", "two"])
        #expect(await pair.server.queuedEnvelopes("ben") == 0)
        await pair.ben.engine.setQueueBatchBeforeCommitForTest(nil)
        await pair.stop()
    }

    /// A chain that cannot be read for a moment is not a chat this phone does not hold.
    @Test(arguments: ["membership_change", "held_commit"])
    func aReadThatFailsForNowKeepsTheRow(table: String) async throws {
        let pair = try await seeded()
        try await pair.ben.engine.closeForTest()
        let id = try #require(ID16(uuidString: pair.conversation))
        try await send(["one"], pair)
        let queued = await pair.server.queuedEnvelopes("ben")
        let store = try #require(await pair.ben.engine.store)
        try await store.write { db in try db.execute(sql: "ALTER TABLE \(table) RENAME TO away") }
        await pair.ben.engine.forgetChainForTest(id)
        #expect(await pair.ben.engine.drainQueue() == false)
        #expect(await pair.server.queuedEnvelopes("ben") == queued)
        try await store.write { db in try db.execute(sql: "ALTER TABLE away RENAME TO \(table)") }
        #expect(await pair.ben.engine.drainQueue())
        #expect(await pair.ben.texts(in: pair.conversation) == ["seed", "one"])
        await pair.stop()
    }

    /// Only the server's own word that a thing is not there is final. A refusal that may pass, or
    /// one from something in front of the server, keeps the row.
    @Test func onlyErrorsAboutTheRowAreFinal() {
        func http(_ status: Int, _ code: String) -> APIError { .http(status: status, code: code, body: Data(), retryAfter: nil) }
        #expect(MessagesEngine.isFinalForRow(http(404, "not_found")))
        for error in [http(404, "http_404"), http(401, "session_invalid"), http(403, "account_banned"), http(426, "upgrade_required"),
                      http(429, "rate_limited"), http(503, "unavailable"), http(0, "decode"), .transport, .notStored, .noLocalToken] {
            #expect(!MessagesEngine.isFinalForRow(error))
        }
        for code in [SQLITE_CONSTRAINT, SQLITE_CONSTRAINT | (8 << 8), SQLITE_MISMATCH, SQLITE_TOOBIG] {
            #expect(MessagesEngine.isFinalForRow(DatabaseError(resultCode: code)))
        }
        #expect(!MessagesEngine.isFinalForRow(StoreRetired()))
        #expect(!MessagesEngine.isFinalForRow(CancellationError()))
    }

    /// The server answers 404 for a group this account is no longer in.
    @Test func aGroupLeftBeforeItsRowIsReadDoesNotHoldBackTheQueue() async throws {
        let pair = try await seeded()
        try await pair.ben.engine.closeForTest()
        let ben = await pair.ben.accountID
        let group = try await pair.ana.engine.createGroup(name: "Trip", memberAccountIDs: [ben])
        try await pair.ana.engine.changeGroup(conversationID: group, change: .remove([ben]))
        try await send(["after"], pair)
        #expect(await pair.ben.engine.drainQueue())
        #expect(await pair.ben.texts(in: pair.conversation) == ["seed", "after"])
        #expect(await pair.server.queuedEnvelopes("ben") == 0)
        await pair.stop()
    }

    // MARK: The drain's end

    @Test func aPageWithNothingNewEndsTheDrain() async throws {
        let pair = try await seeded()
        try await pair.ben.engine.closeForTest()
        let committed = await pair.ben.engine.committedQueue()
        #expect(committed > 0)
        let page = #"{"rows":[{"kind":"void","q":1,"at":1}],"head":\#(committed + 5),"expired_through":0,"retired_prekeys":[]}"#
        await pair.server.answerRaw("/v1/queue", Data(page.utf8))
        let asked = await pair.server.exact("GET /v1/queue")
        let ben = pair.ben
        let drain = Task { await ben.engine.drainQueue() }
        let ended = try? await within("the drain ends", seconds: 5) { await drain.value }
        drain.cancel()
        #expect(ended == false)
        #expect(await pair.server.exact("GET /v1/queue") <= asked + 2)
        #expect(await pair.ben.engine.committedQueue() == committed)
        await pair.stop()
    }

    // MARK: A queue behind this phone's place

    /// The server's database came back from a copy: its queue numbers start again below this phone's
    /// place, and the rows it numbers from there on are read, never acknowledged unread.
    @Test func rowsNumberedBelowThisPhonesPlaceAreRead() async throws {
        let pair = try await seeded()
        try await send(["one", "two"], pair)
        try await eventually("ben has them") { await pair.ben.texts(in: pair.conversation) == ["seed", "one", "two"] }
        try await eventually("acknowledged") { await pair.server.queuedEnvelopes("ben") == 0 }
        try await pair.ben.engine.closeForTest()
        let device = try #require(await pair.ben.engine.own?.device)
        let place = await pair.ben.engine.committedQueue()
        await pair.server.takeBackQueue(of: device, by: 2)
        try await send(["three"], pair)
        #expect(await pair.ben.engine.drainQueue() == false, "a head below this place is not the end of the queue")
        #expect(await pair.ben.engine.committedQueue() == 0)
        // The numbers pass the old place before the phone asks again.
        try await send(["four", "five"], pair)
        #expect(await pair.ben.engine.drainQueue())
        #expect(await pair.ben.engine.committedQueue() > place)
        #expect(await pair.ben.texts(in: pair.conversation) == ["seed", "one", "two", "three", "four", "five"])
        #expect(await pair.server.queuedRows(of: device) == 0)
        await pair.stop()
    }

    /// The store does not take the reset at first, and the numbers pass the old place meanwhile.
    @Test func aResetTheStoreDidNotTakeIsDoneBeforeTheNextPage() async throws {
        let pair = try await seeded()
        try await pair.ben.engine.closeForTest()
        let device = try #require(await pair.ben.engine.own?.device), store = try #require(await pair.ben.engine.store)
        let place = await pair.ben.engine.committedQueue()
        await pair.server.takeBackQueue(of: device, by: 2)
        try await send(["one"], pair)
        try await store.write { db in
            try db.execute(sql: """
                CREATE TRIGGER refuse_reset BEFORE UPDATE OF queue_committed ON account WHEN new.queue_committed = 0
                BEGIN SELECT RAISE(ABORT, 'refused'); END
                """)
        }
        #expect(await pair.ben.engine.drainQueue() == false)
        #expect(await pair.ben.engine.committedQueue() == place)
        try await send(["two", "three"], pair)
        #expect(await pair.ben.engine.drainQueue() == false)
        try await store.write { db in try db.execute(sql: "DROP TRIGGER refuse_reset") }
        #expect(await pair.ben.engine.drainQueue())
        #expect(await pair.ben.texts(in: pair.conversation) == ["seed", "one", "two", "three"])
        await pair.stop()
    }

    /// Two reads of the queue at once: the first finds it behind this phone's place, the second was
    /// answered when the numbers had passed it.
    @Test func aPageAskedForBeforeAResetIsNotTaken() async throws {
        let pair = try await seeded()
        try await pair.ben.engine.closeForTest()
        let ben = pair.ben, path = "/v1/queue"
        let device = try #require(await ben.engine.own?.device)
        await pair.server.takeBackQueue(of: device, by: 2)
        try await send(["one"], pair)
        await pair.server.holdAnswers(path, of: "ben", true)
        let first = Task { await ben.engine.drainQueue() }
        try await eventually("the first answer waits") { await pair.server.answersWaiting(path) == 1 }
        try await send(["two", "three"], pair)
        let second = Task { await ben.engine.drainQueue() }
        try await eventually("the second answer waits") { await pair.server.answersWaiting(path) == 2 }
        await pair.server.releaseFirstAnswer(path)
        #expect(await first.value == false)
        await pair.server.releaseAnswers(path)
        #expect(await second.value == false)
        #expect(await ben.engine.drainQueue())
        #expect(await ben.texts(in: pair.conversation) == ["seed", "one", "two", "three"])
        await pair.stop()
    }

    /// An acknowledgement and its rows belong to the same queue position.
    @Test(arguments: [true, false]) func anAcknowledgementBelongsToTheQueuePositionOfItsRows(isRefused: Bool) async throws {
        let pair = try await seeded()
        try await pair.ben.engine.closeForTest()
        let ben = pair.ben, server = pair.server, lists = WriteRetryGate(), entered = Mutex(false)
        let device = try #require(await ben.engine.own?.device), store = try #require(await ben.engine.store)
        try await send(["one", "two"], pair)
        await lists.close()
        await ben.engine.setPublishHook { stage in
            if stage == .beforeRead {
                entered.withLock { $0 = true }
                await lists.wait()
            }
            return true
        }
        let first = Task { await ben.engine.drainQueue() }
        try await eventually("the batch is stored and being shown") { entered.withLock { $0 } }
        let place = await ben.engine.committedQueue()
        await server.takeBackQueue(of: device, by: 2)
        try await send(["three"], pair)
        if isRefused {
            try await store.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER refuse_reset BEFORE UPDATE OF queue_committed ON account WHEN new.queue_committed = 0
                    BEGIN SELECT RAISE(ABORT, 'refused'); END
                    """)
            }
        }
        #expect(await ben.engine.drainQueue() == false)
        #expect(await ben.engine.committedQueue() == (isRefused ? place : 0))
        try await send(["four", "five"], pair)
        await lists.open()
        _ = await first.value
        #expect(await server.queuedRows(of: device) == 3)
        if isRefused { try await store.write { db in try db.execute(sql: "DROP TRIGGER refuse_reset") } }
        try await eventually("the queue is read again") { await ben.engine.drainQueue() }
        #expect(await ben.texts(in: pair.conversation) == ["seed", "one", "two", "three", "four", "five"])
        #expect(await server.queuedRows(of: device) == 0)
        await ben.engine.setPublishHook(nil)
        await pair.stop()
    }

    /// A batch that waits its turn is taken at the queue position it was asked at.
    @Test(arguments: [true, false]) func aWaitingBatchBelongsToItsQueuePosition(isRefused: Bool) async throws {
        let pair = try await seeded()
        try await pair.ben.engine.closeForTest()
        let ben = pair.ben, server = pair.server, lists = WriteRetryGate(), entered = Mutex(false)
        let device = try #require(await ben.engine.own?.device), store = try #require(await ben.engine.store)
        try await send(["one"], pair)
        await lists.close()
        await ben.engine.setPublishHook { stage in
            if stage == .beforeRead {
                entered.withLock { $0 = true }
                await lists.wait()
            }
            return true
        }
        let first = Task { await ben.engine.drainQueue() }
        try await eventually("the first batch is being shown") { entered.withLock { $0 } }
        let place = await ben.engine.committedQueue(), gate = await ben.engine.processGate
        try await send(["old"], pair)
        let second = Task { await ben.engine.drainQueue() }
        try await eventually("the second batch waits behind it") { await ben.engine.processGate != gate }
        await server.takeBackQueue(of: device, by: 2)
        if isRefused {
            try await store.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER refuse_reset BEFORE UPDATE OF queue_committed ON account WHEN new.queue_committed = 0
                    BEGIN SELECT RAISE(ABORT, 'refused'); END
                    """)
            }
        }
        #expect(await ben.engine.drainQueue() == false)
        try await send(["two", "three"], pair)
        await lists.open()
        _ = await first.value
        #expect(await second.value == false)
        #expect(await ben.engine.committedQueue() == (isRefused ? place : 0))
        if isRefused { try await store.write { db in try db.execute(sql: "DROP TRIGGER refuse_reset") } }
        try await eventually("the queue is read again") { await ben.engine.drainQueue() }
        #expect(await ben.texts(in: pair.conversation) == ["seed", "one", "two", "three"])
        #expect(await server.queuedRows(of: device) == 0)
        await ben.engine.setPublishHook(nil)
        await pair.stop()
    }

    /// A row whose sender's devices are still being fetched is stored at the queue position it was
    /// read at.
    @Test func aRowIsStoredAtTheQueuePositionItWasReadAt() async throws {
        let pair = try await seeded()
        let ben = pair.ben, server = pair.server
        let cal = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x")
        try await cal.signUp(name: "cal", handle: "cal")
        await cal.engine.setActive(true)
        try await ben.engine.closeForTest()
        let device = try #require(await ben.engine.own?.device), place = await ben.engine.committedQueue()
        _ = try await cal.engine.createGroup(name: "Trip", memberAccountIDs: [await ben.accountID])
        try await eventually("its row waits") { await server.queuedRows(of: device) > 0 }
        let devices = "/v1/accounts/\(await cal.accountID)/devices"
        await server.hold(devices, of: "ben")
        let first = Task { await ben.engine.drainQueue() }
        try await eventually("the row waits for the devices") { await server.waitingCount(devices) > 0 }
        await server.takeBackQueue(of: device, by: UInt64(await server.queuedRows(of: device)) + 1)
        #expect(await ben.engine.drainQueue() == false)
        #expect(await ben.engine.committedQueue() == 0)
        await server.release(devices)
        #expect(await first.value == false)
        #expect(await ben.engine.committedQueue() == 0)
        try await send(["one", "two", "three"], pair)
        try await eventually("the queue is read") { await ben.engine.drainQueue() }
        #expect(await ben.engine.committedQueue() > place)
        #expect(await ben.texts(in: pair.conversation) == ["seed", "one", "two", "three"])
        #expect(await server.queuedRows(of: device) == 0)
        await cal.engine.setActive(false)
        await cal.probe.stop()
        await pair.stop()
    }

    /// An acknowledgement's answer is recorded at the queue position it was asked at.
    @Test func anAnswerIsRecordedAtItsQueuePosition() async throws {
        let pair = try await seeded()
        try await pair.ben.engine.closeForTest()
        let ben = pair.ben, server = pair.server, ack = "/v1/queue/ack"
        let device = try #require(await ben.engine.own?.device)
        try await send(["one", "two"], pair)
        await server.holdAnswers(ack, of: "ben", true)
        let first = Task { await ben.engine.drainQueue() }
        try await eventually("the answer waits") { await server.answersWaiting(ack) == 1 }
        await server.takeBackQueue(of: device, by: 2)
        try await send(["three"], pair)
        #expect(await ben.engine.drainQueue() == false)
        await server.stopHoldingAnswers(ack)
        await server.releaseAnswers(ack)
        _ = await first.value
        try await eventually("the queue is read again") { await ben.engine.drainQueue() }
        #expect(await ben.texts(in: pair.conversation) == ["seed", "one", "two", "three"])
        #expect(await server.queuedRows(of: device) == 0)
        await pair.stop()
    }

    /// One reset, then the phone is connected: with rows waiting, and with an empty queue.
    @Test(arguments: [true, false]) func aQueueBehindThisPhonesPlaceIsReadFromItsStartOnce(isEmpty: Bool) async throws {
        let pair = try await seeded()
        try await pair.ben.engine.closeForTest()
        let device = try #require(await pair.ben.engine.own?.device)
        await pair.server.takeBackQueue(of: device, by: isEmpty ? .max : 2)
        if !isEmpty { try await send(["after"], pair) }
        let asked = await pair.server.exact("GET /v1/queue")
        await pair.ben.engine.setActive(true)
        try await eventually("connected") { await pair.ben.probe.connection == .connected }
        #expect(await pair.ben.texts(in: pair.conversation) == (isEmpty ? ["seed"] : ["seed", "after"]))
        #expect(await pair.server.exact("GET /v1/queue") - asked <= 3)
        try await send(["live"], pair)
        try await eventually("live") { await pair.ben.texts(in: pair.conversation).last == "live" }
        await pair.stop()
    }
}
