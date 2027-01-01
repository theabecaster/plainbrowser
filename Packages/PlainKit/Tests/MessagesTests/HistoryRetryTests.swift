import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import SQLite3
import Synchronization
import Testing

@Suite(.serialized) struct HistoryRetryTests {
    /// Otherwise the retries would wake the phone for ever.
    @Test func aDeletedStoreStopsHistoryRetries() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "plain-history-retry-\(UUID().uuidString)")
        let server = FakeServer()
        let sleeps = Sleeps()
        let clock = TestClock()
        let sleep: @Sendable (TimeInterval) async -> Void = { seconds in
            sleeps.record(seconds)
            clock.advance(seconds)
            try? await Task.sleep(for: .milliseconds(5))
        }
        let base = URL(string: "https://fake.invalid")!
        let ana = await TestDevice.make(
            transport: server, baseURL: base, secret: "x",
            directory: root, sleep: sleep, now: { clock.now }
        )
        let ben = await TestDevice.make(
            transport: server, baseURL: base, secret: "x",
            sleep: sleep, now: { clock.now }
        )
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        try await eventually("connected", seconds: 30) {
            let a = await ana.probe.connection, b = await ben.probe.connection
            return a == .connected && b == .connected
        }

        let friend = try await ana.engine.lookUp(handle: "ben")
        let chat = try await ana.engine.openConversation(withAccount: friend.id)
        _ = await ana.send("one", in: chat)
        try await eventually("one arrives", seconds: 30) { await ben.texts(in: chat) == ["one"] }
        try await eventually("ana's history cursor is stored", seconds: 30) {
            await ana.engine.readHistory()
            guard let store = await ana.engine.store else { return false }
            return ((try? await store.read { db in try db.engineValue("history.cursor") }) ?? nil) != nil
        }
        // Nothing but the test starts a history pass from here. In the foreground the stream's
        // `history` event (ana's own upload announced back) starts one whenever it comes; one that
        // ran between the rewind and the removal would store the cursor on the live file, and
        // nothing would fail after it. In the background no stream runs; a pass still running is
        // waited for.
        await ana.engine.setActive(false)
        _ = await ana.engine.readHistory()
        // So the next pass reads those records again and must store the cursor.
        let store = try #require(await ana.engine.store)
        try await store.write { db in try db.setEngineValue("history.cursor", nil) }
        let passesAtRewind = await ana.engine.historyReadPassesForTest()

        let before = await ana.engine.historyRetryDelaysRecorded().count
        try FileManager.default.removeItem(at: root.appending(path: "messages.sqlite"))
        for name in ["messages.sqlite-wal", "messages.sqlite-shm"] {
            try? FileManager.default.removeItem(at: root.appending(path: name))
        }
        let passesAtRemoval = await ana.engine.historyReadPassesForTest()
        try #require(passesAtRemoval == passesAtRewind, "a history pass ran between the rewind and the removal")
        let firstRead = await ana.engine.readHistory()
        let secondRead = await ana.engine.readHistory()

        // Nothing should happen; a slow Mac only makes this pass.
        try await Task.sleep(for: .seconds(1))
        let settled = await ana.engine.historyRetryDelaysRecorded().count
        // Nothing should happen; a slow Mac only makes this pass.
        try await Task.sleep(for: .milliseconds(500))
        let later = await ana.engine.historyRetryDelaysRecorded().count

        if await !ana.engine.historyRetryStoppedForTest() {
            // For the failure message.
            let passes = await ana.engine.historyReadPassesForTest()
            let delays = await ana.engine.historyRetryDelaysRecorded()
            print("DUMP history after removal: reads \(firstRead) \(secondRead), passes \(passes - passesAtRemoval), retries \(delays.count - before) \(delays.suffix(5)), files \(((try? FileManager.default.contentsOfDirectory(atPath: root.path(percentEncoded: false))) ?? []).sorted())")
        }
        #expect(later == settled, "history retries kept going after the store's file was removed")
        #expect(settled - before <= 1, "a removed store file is retried as if it could heal")
        #expect(await ana.engine.historyRetryStoppedForTest(), "history never failed and stopped after the file was removed")
        #expect(await ana.engine.historyRetryTerminalForTest())

        await ana.engine.setActive(true)
        #expect(await ana.engine.historyRetryStoppedForTest(), "a terminal stop resumed in the foreground")
        #expect(await ana.engine.historyRetryDelaysRecorded().count == later)

        await ana.engine.setActive(false)
        await ben.engine.setActive(false)
        await ana.probe.stop()
        await ben.probe.stop()
        try? FileManager.default.removeItem(at: root)
    }

    @Test func aBusyHistoryWriteBacksOffThenSucceeds() async throws {
        let pair = try await Pair.make()
        let store = try #require(await pair.ben.engine.store)
        let sleeps = pair.sleeps, waits = Array(FixedChoices.messagesHistoryRetryBackoff.prefix(3))
        try await store.write { db in
            // Busy until the three waits are over, not for three writes: a second read during a wait
            // fails too, and starts no wait of its own.
            db.add(function: DatabaseFunction("plain_test_busy", argumentCount: 0) { _ in
                if !sleptInOrder(waits, in: sleeps.all) { throw DatabaseError(resultCode: SQLITE_BUSY) }
                return nil
            })
            // So only a write after the busy ones can bring it back.
            try db.setEngineValue("history.cursor", nil)
            try db.execute(
                sql: "CREATE TEMP TRIGGER busy_history_cursor BEFORE INSERT ON main.engine_value WHEN NEW.key = 'history.cursor' BEGIN SELECT plain_test_busy(); END"
            )
        }

        _ = await pair.ana.send("one", in: pair.conversation)
        try await eventually("one arrives") { await pair.ben.texts(in: pair.conversation) == ["one"] }
        try await eventually("ben's log holds a record") { await pair.server.historyCount("ben") >= 1 }
        _ = await pair.ben.engine.readHistory()
        try await eventually("ben's history cursor is stored", seconds: 30) {
            ((try? await store.read { db in try db.engineValue("history.cursor") }) ?? nil) != nil
        }

        let delays = await pair.ben.engine.historyRetryDelaysRecorded()
        #expect(delays.count >= 3)
        #expect(
            Array(delays.prefix(3)) == Array(FixedChoices.messagesHistoryRetryBackoff.prefix(3)),
            "a busy store was retried without backing off"
        )
        #expect(
            sleptInOrder(Array(FixedChoices.messagesHistoryRetryBackoff.prefix(3)), in: pair.sleeps.all),
            "the engine never slept the backoff waits"
        )

        try await store.write { db in try db.execute(sql: "DROP TRIGGER temp.busy_history_cursor") }
        await pair.stop()
    }

    /// Otherwise a phone would miss history for hours after a 16-minute lock.
    @Test func historyResumesInTheForegroundAfterTheLadderRunsOut() async throws {
        let pair = try await Pair.make()
        let store = try #require(await pair.ben.engine.store)
        let busy = Mutex(true)
        try await store.write { db in
            db.add(function: DatabaseFunction("plain_test_busy_always", argumentCount: 0) { _ in
                if busy.withLock({ $0 }) { throw DatabaseError(resultCode: SQLITE_BUSY) }
                return nil
            })
            // So only a later write can bring it back.
            try db.setEngineValue("history.cursor", nil)
            try db.execute(
                sql: "CREATE TEMP TRIGGER busy_always_history_cursor BEFORE INSERT ON main.engine_value WHEN NEW.key = 'history.cursor' BEGIN SELECT plain_test_busy_always(); END"
            )
        }

        _ = await pair.ana.send("one", in: pair.conversation)
        try await eventually("one arrives") { await pair.ben.texts(in: pair.conversation) == ["one"] }
        try await eventually("ben's log holds a record") { await pair.server.historyCount("ben") >= 1 }
        _ = await pair.ben.engine.readHistory()
        try await eventually("the ladder runs out", seconds: 30) {
            await pair.ben.engine.historyRetryStoppedForTest()
        }

        let delays = await pair.ben.engine.historyRetryDelaysRecorded()
        #expect(Array(delays.prefix(FixedChoices.messagesHistoryRetryBackoff.count)) == FixedChoices.messagesHistoryRetryBackoff)
        #expect(
            sleptInOrder(FixedChoices.messagesHistoryRetryBackoff, in: pair.sleeps.all),
            "the engine never slept the backoff waits"
        )

        busy.withLock { $0 = false }

        _ = await pair.ben.engine.readHistory()
        #expect(await pair.ben.engine.historyRetryStoppedForTest())
        let cursor = try await store.read { db in try db.engineValue("history.cursor") }
        #expect(cursor == nil, "history ran again before the app came back")

        await pair.ben.engine.setActive(false)
        await pair.ben.engine.setActive(true)
        try await eventually("history resumes in the foreground", seconds: 30) {
            ((try? await store.read { db in try db.engineValue("history.cursor") }) ?? nil) != nil
        }
        #expect(!(await pair.ben.engine.historyRetryStoppedForTest()))

        try await store.write { db in try db.execute(sql: "DROP TRIGGER temp.busy_always_history_cursor") }
        await pair.stop()
    }

    /// After at least the server's wait, along the read-limit ladder.
    @Test func aRateLimitedHistoryReadIsRetriedByItself() async throws {
        let pair = try await Pair.make()
        let store = try #require(await pair.ben.engine.store)
        _ = await pair.ana.send("one", in: pair.conversation)
        try await eventually("one arrives") { await pair.ben.texts(in: pair.conversation) == ["one"] }
        try await eventually("ben's log holds a record") { await pair.server.historyCount("ben") >= 1 }
        // Refused first, then the cursor cleared: only a read after the refusals can store it.
        await pair.server.refuse("GET /v1/history/records", times: 2, status: 429, code: "rate_limited", retryAfter: 45, forAccount: "ben")
        try await store.write { db in try db.setEngineValue("history.cursor", nil) }
        _ = await pair.ben.engine.readHistory()
        try await eventually("ben's history cursor is stored again") {
            ((try? await store.read { db in try db.engineValue("history.cursor") }) ?? nil) != nil
        }
        let ladder = FixedChoices.messagesHistoryReadLimitBackoff
        #expect(await pair.ben.engine.historyReadLimitDelaysRecorded() == [max(45, ladder[0]), max(45, ladder[1])])
        #expect(!(await pair.ben.engine.historyRetryStoppedForTest()))
        await pair.stop()
    }

    /// The read budget is not spent on refusals.
    @Test func aRateLimitedHistoryReadDoesNotAskAgainWhileItWaits() async throws {
        let held: TimeInterval = 777
        let gate = RetryGate()
        await gate.close()
        defer { Task { await gate.open() } }
        let pair = try await Pair.make(beforeSleep: { seconds in
            if seconds == held { await gate.wait() }
        })
        let server = pair.server, ben = pair.ben
        let reads: @Sendable () async -> Int = {
            await server.requests(forAccount: "ben").filter { $0.contains("GET /v1/history/records") }.count
        }

        await server.refuse("GET /v1/history/records", times: 1, status: 429, code: "rate_limited", retryAfter: held, forAccount: "ben")
        _ = await ben.engine.readHistory()
        try await eventually("a retry waits") { await ben.engine.historyReadLimitDelaysRecorded() == [held] }
        let asked = await reads()
        for _ in 0..<3 { _ = await ben.engine.readHistory() }
        #expect(await reads() == asked, "reads asked the server while the retry waited")

        await gate.open()
        try await eventually("the retry reads") { await reads() > asked }
        await pair.stop()
    }

    /// Unlike a failed write.
    @Test func aRateLimitedReadNeverStopsHistoryUploads() async throws {
        let pair = try await Pair.make()
        let ladder = FixedChoices.messagesHistoryReadLimitBackoff
        // The first read and one retry per step.
        await pair.server.refuse("GET /v1/history/records", times: ladder.count + 1, status: 429, code: "rate_limited", retryAfter: 1, forAccount: "ben")
        _ = await pair.ben.engine.readHistory()
        try await eventually("the ladder runs out") {
            let left = await pair.server.refusalsLeft("GET /v1/history/records")
            let waits = await pair.ben.engine.historyReadLimitDelaysRecorded().count
            return left == 0 && waits == ladder.count
        }
        _ = await pair.ben.engine.readHistory()
        #expect(await pair.ben.engine.historyReadLimitDelaysRecorded() == ladder)
        #expect(!(await pair.ben.engine.historyRetryStoppedForTest()))

        let before = await pair.server.historyCount("ben")
        _ = await pair.ana.send("still", in: pair.conversation)
        try await eventually("still arrives") { await pair.ben.texts(in: pair.conversation).contains("still") }
        try await eventually("ben still uploads history") { await pair.server.historyCount("ben") > before }
        await pair.stop()
    }

    /// Ben has a deletion record in his history log, has read to its head, and looks like an
    /// upgraded phone waiting to rescan for deletions.
    private func makeUpgradedRescanPair() async throws -> (pair: Pair, store: SessionStore) {
        let pair = try await Pair.make()
        let store = try #require(await pair.ben.engine.store)

        _ = await pair.ana.send("gone", in: pair.conversation)
        try await eventually("ben has gone", seconds: 30) {
            await pair.ben.texts(in: pair.conversation) == ["gone"]
        }
        let messageID = try #require(await pair.ben.item("gone", in: pair.conversation)?.id)
        await pair.ben.engine.deleteLocally(messageID: messageID, conversationID: pair.conversation)

        let keys = try #require(await pair.ben.engine.accountDataKeys())
        try await eventually("ben's log holds the deletion record", seconds: 30) {
            (await pair.server.history["ben"] ?? []).contains { record in
                if case .record(.deleted) = keys.openRecord(id: record.id, blob: record.blob) { return true }
                return false
            }
        }
        try await eventually("ben's history cursor is stored", seconds: 30) {
            guard await pair.ben.engine.readHistory() else { return false }
            return ((try? await store.read { db in try db.engineValue("history.cursor") }) ?? nil) != nil
        }

        try await store.write { db in
            try db.execute(sql: "DELETE FROM message_deleted")
            try db.setEngineValue("history.rescan-deletions", Data([1]))
            try db.setEngineValue("history.rescan-cursor", nil)
        }
        return (pair, store)
    }

    /// Counted as done, messages deleted on another device would stay on screen until an unrelated
    /// sync.
    @Test func aFailedDeletionWriteInTheRescanIsRetriedNotCountedAsDone() async throws {
        let (pair, store) = try await makeUpgradedRescanPair()
        let calls = Mutex(0)
        try await store.write { db in
            db.add(function: DatabaseFunction("plain_test_busy_deleted", argumentCount: 0) { _ in
                let attempt = calls.withLock { count in
                    count += 1
                    return count
                }
                if attempt == 1 { throw DatabaseError(resultCode: SQLITE_BUSY) }
                return nil
            })
            try db.execute(
                sql: "CREATE TEMP TRIGGER busy_message_deleted BEFORE INSERT ON main.message_deleted BEGIN SELECT plain_test_busy_deleted(); END"
            )
        }
        let before = await pair.ben.engine.historyRetryDelaysRecorded().count

        let read = await pair.ben.engine.readHistory()
        #expect(read == false, "a pass whose rescan failed reported the log as read")

        let delays = await pair.ben.engine.historyRetryDelaysRecorded()
        #expect(
            delays.dropFirst(before).first == FixedChoices.messagesHistoryRetryBackoff[0],
            "a failed deletion write in the rescan was counted as done and never retried"
        )

        try await eventually("the retry applies the deletion and clears the rescan flag", seconds: 30) {
            (try? await store.read { db in
                let count = try db.int("SELECT count(*) FROM message_deleted") ?? 0
                let flag = try db.engineValue("history.rescan-deletions")
                return count > 0 && flag == nil
            }) == true
        }
        #expect(calls.withLock { $0 } >= 2)

        try await store.write { db in try db.execute(sql: "DROP TRIGGER temp.busy_message_deleted") }
        await pair.stop()
    }

    @Test func aFailedRescanFlagReadIsRetriedNotCountedAsDone() async throws {
        let (pair, store) = try await makeUpgradedRescanPair()
        await pair.ben.engine.setHistoryRescanFlagReadFailuresRemaining(1)
        let before = await pair.ben.engine.historyRetryDelaysRecorded().count

        let read = await pair.ben.engine.readHistory()
        #expect(read == false, "a pass whose rescan flag read failed reported the log as read")

        let delays = await pair.ben.engine.historyRetryDelaysRecorded()
        #expect(
            delays.dropFirst(before).first == FixedChoices.messagesHistoryRetryBackoff[0],
            "a failed rescan flag read was counted as done and never retried"
        )

        try await eventually("the retry applies the deletion and clears the rescan flag", seconds: 30) {
            (try? await store.read { db in
                let count = try db.int("SELECT count(*) FROM message_deleted") ?? 0
                let flag = try db.engineValue("history.rescan-deletions")
                return count > 0 && flag == nil
            }) == true
        }

        await pair.stop()
    }

    /// Counted as done, a message the user unsent or deleted would stay on the server's copy until
    /// an unrelated flush.
    @Test func aFailedForgetReadIsRetriedNotCountedAsDone() async throws {
        let server = FakeServer()
        let sleeps = Sleeps()
        let clock = TestClock()
        let gate = RetryGate()
        defer { Task { await gate.open() } }
        let sleep: @Sendable (TimeInterval) async -> Void = { seconds in
            sleeps.record(seconds)
            clock.advance(seconds)
            if FixedChoices.messagesHistoryRetryBackoff.contains(seconds) {
                await gate.wait()
            }
            // A short yield so the engine's waits pass in milliseconds; no check follows it.
            try? await Task.sleep(for: .milliseconds(5))
        }
        let base = URL(string: "https://fake.invalid")!
        let ana = await TestDevice.make(
            transport: server, baseURL: base, secret: "x",
            sleep: sleep, now: { clock.now }
        )
        let ben = await TestDevice.make(
            transport: server, baseURL: base, secret: "x",
            sleep: sleep, now: { clock.now }
        )
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        try await eventually("connected", seconds: 30) {
            let a = await ana.probe.connection, b = await ben.probe.connection
            return a == .connected && b == .connected
        }

        let friend = try await ana.engine.lookUp(handle: "ben")
        let chat = try await ana.engine.openConversation(withAccount: friend.id)
        let store = try #require(await ben.engine.store)

        _ = await ana.send("one", in: chat)
        try await eventually("ben settled", seconds: 30) {
            let arrived = await ben.texts(in: chat) == ["one"]
            let uploaded = await server.historyCount("ben") >= 1
            let empty = (try? await store.read { db in try db.int("SELECT count(*) FROM history_out") == 0 }) == true
            let flushing = await ben.engine.historyFlushing
            let scheduled = await ben.engine.historyFlushScheduled
            return arrived && uploaded && empty && !flushing && !scheduled
        }

        await gate.close()
        let before = await ben.engine.historyRetryDelaysRecorded().count
        let forgetsBefore = await server.count("POST /v1/history/forget")
        let forgetID = Crypto.random32()
        try await store.write { db in
            try db.execute(sql: "INSERT INTO history_forget (record_id) VALUES (?)", arguments: [forgetID])
            try db.execute(sql: "ALTER TABLE history_forget RENAME TO history_forget_held")
        }

        await ben.engine.flushHistory()

        try await eventually("a failed read of the forgets was counted as done and never retried", seconds: 30) {
            await ben.engine.historyRetryDelaysRecorded().count > before
        }
        let delays = await ben.engine.historyRetryDelaysRecorded()
        #expect(
            Array(delays.dropFirst(before)) == [FixedChoices.messagesHistoryRetryBackoff[0]],
            "a failed read of the forgets was counted as done and never retried"
        )
        #expect(!(await ben.engine.historyRetryTerminalForTest()), "a missing table must be retried, not a terminal stop")

        try await store.write { db in
            try db.execute(sql: "ALTER TABLE history_forget_held RENAME TO history_forget")
        }
        await gate.open()
        try await eventually("history_forget is emptied and posted to the server", seconds: 30) {
            let empty = (try? await store.read { db in try db.int("SELECT count(*) FROM history_forget") == 0 }) == true
            let posted = await server.count("POST /v1/history/forget")
            return empty && posted > forgetsBefore
        }

        await ana.engine.setActive(false)
        await ben.engine.setActive(false)
        await ana.probe.stop()
        await ben.probe.stop()
    }

    /// Otherwise a busy database keeps retrying at the shortest wait while the forget waits.
    @Test func aForgetTheServerDidNotTakeNeverResetsTheFlushLadder() async throws {
        let pair = try await Pair.make()
        let store = try #require(await pair.ben.engine.store)

        _ = await pair.ana.send("one", in: pair.conversation)
        try await eventually("ben settled", seconds: 30) {
            let arrived = await pair.ben.texts(in: pair.conversation) == ["one"]
            let uploaded = await pair.server.historyCount("ben") >= 1
            let empty = (try? await store.read { db in try db.int("SELECT count(*) FROM history_out") == 0 }) == true
            let flushing = await pair.ben.engine.historyFlushing
            let scheduled = await pair.ben.engine.historyFlushScheduled
            return arrived && uploaded && empty && !flushing && !scheduled
        }

        let keys = try #require(await pair.ben.engine.accountDataKeys())
        let conversation = try #require(ID16(uuidString: pair.conversation))
        let firstRecord = HistoryRecord.unsent(.init(
            conversation: conversation,
            seq: 1,
            at: pair.clock.now,
            author: .random(),
            client: .random()
        ))
        let firstID = keys.recordID(of: firstRecord)
        let firstPlain = try firstRecord.plaintext()
        let firstAt = Int64(pair.clock.now)
        let forgetID = Crypto.random32()
        let calls = Mutex(0)

        await pair.server.refuse("POST /v1/history/forget", times: 1000, status: 503, code: "unavailable")
        try await store.write { db in
            db.add(function: DatabaseFunction("plain_test_busy_sent", argumentCount: 0) { _ in
                let attempt = calls.withLock { count in
                    count += 1
                    return count
                }
                if attempt == 1 || attempt == 3 { throw DatabaseError(resultCode: SQLITE_BUSY) }
                return nil
            })
            try db.execute(
                sql: "CREATE TEMP TRIGGER busy_history_sent BEFORE DELETE ON main.history_out BEGIN SELECT plain_test_busy_sent(); END"
            )
            try db.execute(sql: "INSERT INTO history_forget (record_id) VALUES (?)", arguments: [forgetID])
            try db.execute(
                sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, ?)",
                arguments: [firstID, firstPlain, firstAt]
            )
        }

        // Pass 1 uploads history_out, fails its delete (call 1), and schedules a retry at
        // backoff[0]. Pass 2 (the engine's retry) deletes history_out (call 2) while the forget is
        // refused (503).
        await pair.ben.engine.flushHistory()
        try await eventually("pass 2 deletes history_out and finishes", seconds: 30) {
            let count = calls.withLock { $0 }
            let empty = (try? await store.read { db in try db.int("SELECT count(*) FROM history_out") == 0 }) == true
            let flushing = await pair.ben.engine.historyFlushing
            return count >= 2 && empty && !flushing
        }

        // Pass 3 uploads another history_out row whose delete fails (call 3): the ladder must climb
        // to backoff[1], not restart at backoff[0].
        let secondRecord = HistoryRecord.unsent(.init(
            conversation: conversation,
            seq: 2,
            at: pair.clock.now,
            author: .random(),
            client: .random()
        ))
        let secondID = keys.recordID(of: secondRecord)
        let secondPlain = try secondRecord.plaintext()
        let secondAt = Int64(pair.clock.now)
        try await store.write { db in
            try db.execute(
                sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, ?)",
                arguments: [secondID, secondPlain, secondAt]
            )
        }
        await pair.ben.engine.flushHistory()

        let delays = await pair.ben.engine.historyRetryDelaysRecorded()
        #expect(
            delays == [FixedChoices.messagesHistoryRetryBackoff[0], FixedChoices.messagesHistoryRetryBackoff[1]],
            "a forget the server did not take reset the flush ladder"
        )

        await pair.server.refuse("POST /v1/history/forget", times: 0, status: 503, code: "unavailable")
        try await store.write { db in try db.execute(sql: "DROP TRIGGER temp.busy_history_sent") }
        await pair.stop()
    }
}

struct HistoryRetryLadderTests {
    /// One retry waits at a time, never sooner than the server asked, and none past the ladder
    /// until a read gets through.
    @Test func aRateLimitedReadWaitsAlongItsLadder() {
        var limit = HistoryReadLimit()
        let ladder = FixedChoices.messagesHistoryReadLimitBackoff
        #expect(limit.refused(retryAfter: nil) == ladder[0])
        #expect(limit.pending)
        #expect(limit.refused(retryAfter: nil) == nil, "a second timer while one waits")
        limit.timerFired()
        #expect(!limit.pending)
        #expect(limit.refused(retryAfter: 1_000) == 1_000, "sooner than the server asked")
        limit.timerFired()
        for step in ladder.dropFirst(2) {
            #expect(limit.refused(retryAfter: 1) == step)
            limit.timerFired()
        }
        #expect(limit.refused(retryAfter: 1) == nil, "a retry past the ladder")
        limit.reset()
        #expect(limit.refused(retryAfter: nil) == ladder[0])
    }

    /// Or reads would retry for ever.
    @Test func aFlushSuccessDoesNotResetTheReadLadder() {
        var r = HistoryRetry()
        let ladder = FixedChoices.messagesHistoryRetryBackoff
        let busy = DatabaseError(resultCode: SQLITE_BUSY)
        for i in ladder.indices {
            #expect(r.failed(busy, fileGone: false, pass: .read) == .retry(after: ladder[i]))
            r.timerFired(.read)
            r.succeeded(.flush)
        }
        #expect(r.failed(busy, fileGone: false, pass: .read) == .stop)
        #expect(r.stopped)
    }

    @Test func aFailureWhileATimerWaitsCountsNothing() {
        var r = HistoryRetry()
        let ladder = FixedChoices.messagesHistoryRetryBackoff
        let busy = DatabaseError(resultCode: SQLITE_BUSY)
        #expect(r.failed(busy, fileGone: false, pass: .read) == .retry(after: ladder[0]))
        #expect(r.failed(busy, fileGone: false, pass: .read) == .waiting)
        r.timerFired(.read)
        #expect(r.failed(busy, fileGone: false, pass: .read) == .retry(after: ladder[1]))
    }

    @Test func aTerminalErrorAfterTheLadderStaysStoppedInTheForeground() {
        var r = HistoryRetry()
        let ladder = FixedChoices.messagesHistoryRetryBackoff
        let busy = DatabaseError(resultCode: SQLITE_BUSY)
        for i in ladder.indices {
            #expect(r.failed(busy, fileGone: false, pass: .read) == .retry(after: ladder[i]))
            r.timerFired(.read)
        }
        #expect(r.failed(busy, fileGone: false, pass: .read) == .stop)
        #expect(r.stopped)
        #expect(!r.terminal)

        #expect(r.failed(DatabaseError(resultCode: SQLITE_CORRUPT), fileGone: false, pass: .flush) == .stop)
        #expect(r.terminal)

        r.resumeInForeground()
        #expect(r.stopped)
    }

    @Test func busyAndLockedMayPassAndTheBrokenFileKindsDoNot() {
        #expect(!HistoryRetry.isTerminal(DatabaseError(resultCode: SQLITE_BUSY), fileGone: false))
        #expect(!HistoryRetry.isTerminal(DatabaseError(resultCode: SQLITE_LOCKED), fileGone: false))
        #expect(!HistoryRetry.isTerminal(DatabaseError(resultCode: SQLITE_FULL), fileGone: false))

        #expect(HistoryRetry.isTerminal(DatabaseError(resultCode: 6922), fileGone: false))
        #expect(HistoryRetry.isTerminal(DatabaseError(resultCode: SQLITE_CANTOPEN), fileGone: false))
        #expect(HistoryRetry.isTerminal(DatabaseError(resultCode: SQLITE_READONLY), fileGone: false))
        #expect(HistoryRetry.isTerminal(DatabaseError(resultCode: SQLITE_CORRUPT), fileGone: false))
        #expect(HistoryRetry.isTerminal(DatabaseError(resultCode: SQLITE_NOTADB), fileGone: false))
        #expect(HistoryRetry.isTerminal(StoreRetired(), fileGone: false))
        #expect(HistoryRetry.isTerminal(DatabaseError(resultCode: SQLITE_BUSY), fileGone: true))
        #expect(HistoryRetry.isTerminal(nil, fileGone: true))
    }
}

private func sleptInOrder(_ expected: [TimeInterval], in all: [TimeInterval]) -> Bool {
    var next = 0
    for value in all {
        if next == expected.count { return true }
        if value == expected[next] { next += 1 }
    }
    return next == expected.count
}

private actor RetryGate {
    private var isOpen = true
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func close() {
        isOpen = false
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}
