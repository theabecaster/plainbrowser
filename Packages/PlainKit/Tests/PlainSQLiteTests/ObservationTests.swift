import Foundation
@testable import PlainSQLite
import PlainTestSupport
import Synchronization
import Testing

/// Table-level observation (design section 4), on both writers.
@Suite struct ObservationTests {
    /// The schema spells the observed table `syncOutbox`; the tests track it as `SYNCOUTBOX` and
    /// `syncoutbox`, so names must compare case-insensitively.
    func make(_ kind: WriterKind) throws -> TestDatabase {
        let database = try TestDatabase(kind)
        try database.writer.bootstrapWrite { db in
            try db.execute(sql: """
                CREATE TABLE syncOutbox (entity TEXT PRIMARY KEY, op TEXT);
                CREATE TABLE source (id INTEGER PRIMARY KEY, name TEXT);
                CREATE TABLE other (x);
                CREATE TRIGGER source_out AFTER INSERT ON source BEGIN
                    INSERT OR REPLACE INTO syncOutbox (entity, op) VALUES ('source/' || NEW.id, 'upsert');
                END;
                """)
        }
        return database
    }

    func countStream(_ database: TestDatabase, tracking: Set<String>, removeDuplicates: Bool) -> Collector<Int> {
        Collector(database.writer.observe(tracking: tracking, removeDuplicates: removeDuplicates) { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM syncOutbox")!
        })
    }

    @Test(arguments: WriterKind.allCases)
    func firstValueThenOneValuePerChange(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let values = countStream(database, tracking: ["syncOutbox"], removeDuplicates: false)
        #expect(try await values.wait { $0 == [0] } == [0])
        try await database.writer.write { db in try db.execute(sql: "INSERT INTO syncOutbox VALUES ('a', 'x')") }
        #expect(try await values.wait { $0.last == 1 }.last == 1)
        try await database.writer.write { db in try db.execute(sql: "INSERT INTO syncOutbox VALUES ('b', 'x')") }
        #expect(try await values.wait { $0.last == 2 }.last == 2)
    }

    @Test(arguments: WriterKind.allCases)
    func untrackedTablesDoNotNotify(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let values = countStream(database, tracking: ["syncOutbox"], removeDuplicates: false)
        try await values.wait { $0 == [0] }
        try await database.writer.write { db in try db.execute(sql: "INSERT INTO other VALUES (1)") }
        try await database.writer.write { db in try db.execute(sql: "INSERT INTO syncOutbox VALUES ('a', 'x')") }
        #expect(try await values.wait { $0.last == 1 } == [0, 1])
    }

    /// A trigger write, `DELETE` without `WHERE` (no truncate shortcut) and a count-preserving
    /// `INSERT OR REPLACE` each notify, with the table tracked in another case.
    @Test(arguments: WriterKind.allCases)
    func camelCaseTablesTrackTriggersTruncatesAndReplaces(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let values = countStream(database, tracking: ["SYNCOUTBOX"], removeDuplicates: false)
        try await values.wait { $0 == [0] }

        try await database.writer.write { db in try db.execute(sql: "INSERT INTO source (name) VALUES ('a')") }
        #expect(try await values.wait { $0 == [0, 1] } == [0, 1])

        try await database.writer.write { db in try db.execute(sql: "INSERT OR REPLACE INTO syncoutbox VALUES ('source/1', 'delete')") }
        #expect(try await values.wait { $0 == [0, 1, 1] } == [0, 1, 1])

        try await database.writer.write { db in try db.execute(sql: "DELETE FROM syncOutbox") }
        #expect(try await values.wait { $0 == [0, 1, 1, 0] } == [0, 1, 1, 0])
    }

    @Test(arguments: WriterKind.allCases)
    func removeDuplicatesSkipsEqualValues(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let values = countStream(database, tracking: ["syncoutbox"], removeDuplicates: true)
        try await values.wait { $0 == [0] }
        try await database.writer.write { db in try db.execute(sql: "INSERT INTO syncOutbox VALUES ('a', 'x')") }
        try await database.writer.write { db in try db.execute(sql: "UPDATE syncOutbox SET op = 'y'") }
        try await database.writer.write { db in try db.execute(sql: "INSERT INTO syncOutbox VALUES ('b', 'x')") }
        // Bursts coalesce, so a loaded machine may skip the 1. The update never yields a repeat.
        let seen = try await values.wait { $0.last == 2 }
        #expect(seen == [0, 1, 2] || seen == [0, 2])
    }

    /// Commits that leave the value as it was make a deduplicating observation fetch again but
    /// yield nothing, so a consumer waits for the next real change, and gets it. This is why the
    /// fuzz test's consumers stop at the final value: a no-op commit never wakes them.
    @Test(arguments: WriterKind.allCases)
    func removeDuplicatesStaysQuietThroughNoOpCommits(_ kind: WriterKind) async throws {
        let database = try make(kind)
        // One row, so the no-op update below touches a row and SQLite reports the change.
        try database.writer.bootstrapWrite { db in try db.execute(sql: "INSERT INTO syncOutbox VALUES ('a', 'x')") }
        let fetches = Mutex(0)
        let values = Collector(database.writer.observe(tracking: ["syncOutbox"], removeDuplicates: true) { db in
            fetches.withLock { $0 += 1 }
            return try Int.fetchOne(db, sql: "SELECT count(*) FROM syncOutbox")!
        })
        try await values.wait { $0 == [1] }
        for _ in 0..<3 {
            try await database.writer.write { db in try db.execute(sql: "UPDATE syncOutbox SET op = op") }
        }
        // Each no-op commit still notifies: the observation fetches again (bursts may coalesce).
        let deadline = ContinuousClock.now + .seconds(10)
        while fetches.withLock({ $0 }) < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(fetches.withLock { $0 } >= 2, "a no-op commit did not notify")
        try await database.writer.write { db in try db.execute(sql: "INSERT INTO syncOutbox VALUES ('b', 'x')") }
        // Nothing between the first value and the real change.
        #expect(try await values.wait(timeout: 10) { $0.count >= 2 } == [1, 2])
    }

    /// In memory, a commit queued between the loop's wake-up and its fetch is in that fetch's
    /// value and wakes no second fetch: the generation is read in the fetch's own turn of the
    /// queue. Before, the loop read it before queuing the read, and the same count came twice
    /// (`syncOutboxChangesSendsEveryChangeButNeverAnEmptyOutbox` failed under load). A pool may
    /// still repeat a value, so this holds for one connection only.
    @Test func inMemoryACommitQueuedBeforeTheFetchGivesNoSecondValue() async throws {
        let database = try make(.memory)
        let hops = ((database.writer as? InMemoryDatabase)!.base as! NativeInMemoryDatabase).hops
        let values = countStream(database, tracking: ["syncOutbox"], removeDuplicates: false)
        try await values.wait { $0 == [0] }
        // One operation: a commit wakes the loop; the second commit waits until the loop's fetch
        // is queued (one more hop), so that fetch runs after both.
        let queued = try await database.writer.writeWithoutTransaction { db -> Bool in
            let before = hops.value.load(ordering: .relaxed)
            try db.execute(sql: "INSERT INTO syncOutbox VALUES ('a', 'x')")
            let deadline = ContinuousClock.now + .seconds(10)
            while hops.value.load(ordering: .relaxed) == before, ContinuousClock.now < deadline { usleep(100) }
            let queued = hops.value.load(ordering: .relaxed) != before
            try db.execute(sql: "INSERT INTO syncOutbox VALUES ('b', 'x')")
            return queued
        }
        #expect(queued, "the loop's fetch was never queued")
        try await values.wait { $0.last == 2 }
        try await database.writer.write { db in try db.execute(sql: "INSERT INTO syncOutbox VALUES ('c', 'x')") }
        #expect(try await values.wait { $0.last == 3 } == [0, 2, 3])
    }

    // MARK: Changes a failed statement committed

    /// The writer connection of either kind.
    func nativeWriter(_ database: TestDatabase) -> SerialConnection {
        if let pool = (database.writer as? DatabasePool)?.base as? NativeDatabasePool { return pool.writer }
        return ((database.writer as? InMemoryDatabase)!.base as! NativeInMemoryDatabase).writer
    }

    /// Outside a transaction, `INSERT OR FAIL` keeps (and commits) the rows before the failing
    /// one. As on GRDB, that failed statement notifies no one: its changes wait for the next
    /// commit. Here they must not be lost on the way.
    func commitTwoRowsThenFail(_ database: TestDatabase) async {
        await #expect(throws: DatabaseError.self) {
            try await database.writer.writeWithoutTransaction { db in
                try db.execute(sql: "INSERT OR FAIL INTO syncOutbox VALUES ('a', 'x'), ('b', 'x'), ('a', 'y')")
            }
        }
    }

    /// Another observer stopping used to clear every pending change.
    @Test(arguments: WriterKind.allCases)
    func pendingChangesSurviveAnotherObserverStopping(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let values = countStream(database, tracking: ["syncOutbox"], removeDuplicates: false)
        try await values.wait { $0 == [0] }
        let other = Collector(database.writer.observe(tracking: ["other"], removeDuplicates: false) { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM other")!
        })
        try await other.wait { $0 == [0] }
        await commitTwoRowsThenFail(database)
        other.cancel()
        let writer = nativeWriter(database)
        let deadline = ContinuousClock.now + .seconds(10)
        while await writer.onQueue({ $0.registry!.tables.count }) != 1, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await writer.onQueue { $0.registry!.tables.count } == 1, "the stopped observer is still registered")
        // A commit to a table no one observes now delivers what was pending.
        try await database.writer.write { db in try db.execute(sql: "INSERT INTO other VALUES (1)") }
        #expect(try await values.wait(timeout: 10) { $0.last == 2 }.last == 2)
    }

    /// An in-memory read's end used to drop every pending change.
    @Test(arguments: WriterKind.allCases)
    func pendingChangesSurviveARead(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let values = countStream(database, tracking: ["syncOutbox"], removeDuplicates: false)
        try await values.wait { $0 == [0] }
        await commitTwoRowsThenFail(database)
        #expect(try await database.writer.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM syncOutbox") } == 2)
        try await database.writer.write { db in try db.execute(sql: "INSERT INTO other VALUES (1)") }
        #expect(try await values.wait(timeout: 10) { $0.last == 2 }.last == 2)
    }

    /// An autocommit `INSERT … RETURNING` read only to its first row commits when the operation
    /// resets it. That commit used to wait for some later statement to be delivered.
    @Test(arguments: WriterKind.allCases)
    func aCommitAtTheOperationsEndIsDelivered(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let values = countStream(database, tracking: ["syncOutbox"], removeDuplicates: false)
        try await values.wait { $0 == [0] }
        let entity = try await database.writer.writeWithoutTransaction { db in
            try String.fetchOne(db, sql: "INSERT INTO syncOutbox VALUES ('a', 'x') RETURNING entity")
        }
        #expect(entity == "a")
        // No other statement runs: the operation's own end must deliver the commit.
        #expect(try await values.wait(timeout: 10) { $0.last == 1 }.last == 1)
    }

    /// The same, one level down: the callback that commit runs does its own `INSERT … RETURNING`
    /// read only to its first row, which commits when the fetch resets it, while callbacks run.
    /// That commit used to wait for some later statement too.
    @Test(arguments: WriterKind.allCases)
    func aCommitACallbackLeavesAtTheOperationsEndIsDelivered(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let values = countStream(database, tracking: ["syncOutbox"], removeDuplicates: false)
        try await values.wait { $0 == [0] }
        let inserted = Mutex<Result<String?, any Error>?>(nil)
        try await database.writer.writeWithoutTransaction { db in
            db.afterNextTransaction(onCommit: { db in
                let result = Result { try String.fetchOne(db, sql: "INSERT INTO syncOutbox VALUES ('a', 'x') RETURNING entity") }
                inserted.withLock { $0 = result }
            }, onRollback: { _ in })
            _ = try Int.fetchOne(db, sql: "INSERT INTO other VALUES (1) RETURNING x")
        }
        #expect(try inserted.withLock { $0 }?.get() == "a")
        #expect(try await values.wait(timeout: 10) { $0.last == 1 }.last == 1)
    }

    @Test(arguments: WriterKind.allCases)
    func aFetchErrorEndsTheStream(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let values = Collector(database.writer.observe(tracking: ["other"], removeDuplicates: false) { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM missing")!
        })
        let deadline = Date().addingTimeInterval(5)
        while values.error == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(values.error is DatabaseError)
        #expect(values.snapshot.isEmpty)
    }

    /// An iterator dropped early, or a loop that breaks, stops the observation: later writes to
    /// the tracked table run no fetch.
    @Test(arguments: WriterKind.allCases)
    func earlyExitStopsFetching(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let fetches = Mutex(0)
        let observation = database.writer.observe(tracking: ["syncOutbox"], removeDuplicates: false) { db in
            fetches.withLock { $0 += 1 }
            return try Int.fetchOne(db, sql: "SELECT count(*) FROM syncOutbox")!
        }

        // A dropped iterator.
        do {
            var iterator = observation.makeAsyncIterator()
            #expect(try await iterator.next() == 0)
        }
        // A loop that breaks after one change.
        for try await count in observation where count == 0 {
            try await database.writer.write { db in try db.execute(sql: "INSERT INTO syncOutbox VALUES ('a', 'x')") }
            break
        }
        // A cancelled consumer.
        let consumer = Task { for try await _ in observation {} }
        try await Task.sleep(for: .milliseconds(100))
        consumer.cancel()
        _ = try? await consumer.value

        try await Task.sleep(for: .milliseconds(200)) // let the producers wind down
        let before = fetches.withLock { $0 }
        for index in 0..<5 {
            try await database.writer.write { db in try db.execute(sql: "INSERT INTO syncOutbox VALUES ('b\(index)', 'x')") }
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(fetches.withLock { $0 } == before)
    }

    /// One fetch held on purpose, every wait bounded: the fetch waits at most 30 s for `release`
    /// (and records it if it had to stop waiting), the test at most 30 s for the fetch to arrive.
    /// Hang guards only: a pass goes on as soon as the event comes (5 s gave up on a slow CI
    /// runner, 2026-12-08).
    /// `release` is idempotent, so the test calls it on every exit path.
    final class FetchHold: Sendable {
        private let reached = Mutex(false)
        private let released = Mutex(false)
        private let stoppedWaiting = Mutex(false)
        private let gate = DispatchSemaphore(value: 0)

        /// Fetch side, on the connection's queue.
        func hold() {
            reached.withLock { $0 = true }
            if gate.wait(timeout: .now() + 30) == .timedOut { stoppedWaiting.withLock { $0 = true } }
        }

        func release() {
            let first = released.withLock { released in
                defer { released = true }
                return !released
            }
            if first { gate.signal() }
        }

        /// True once the fetch is held, false after `timeout`.
        func waitUntilHeld(timeout: Duration = .seconds(30)) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while !reached.withLock({ $0 }) {
                if ContinuousClock.now >= deadline || Task.isCancelled { return false }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return true
        }

        /// Whether the held fetch gave up waiting for `release`.
        var timedOut: Bool { stoppedWaiting.withLock { $0 } }
    }

    /// An observation of the outbox's count whose fetch number `blocking` reads the count, then
    /// is held: a commit made meanwhile lands after the read.
    func blockedCountStream(
        _ database: TestDatabase, blocking: Int, removeDuplicates: Bool
    ) -> (values: Collector<Int>, hold: FetchHold) {
        let fetches = Mutex(0)
        let hold = FetchHold()
        let values = Collector(database.writer.observe(tracking: ["syncOutbox"], removeDuplicates: removeDuplicates) { db in
            let number = fetches.withLock { $0 += 1; return $0 }
            let count = try Int.fetchOne(db, sql: "SELECT count(*) FROM syncOutbox")!
            if number == blocking { hold.hold() }
            return count
        })
        return (values, hold)
    }

    /// Commits `sql` while a fetch is held, then releases it (the caller releases too, on every
    /// exit path). The native pool fetches on a reader, so the commit lands during the fetch
    /// (checked). In memory the fetch holds the one connection, so there the write runs right after.
    func commit(_ sql: String, whileHeld hold: FetchHold, _ database: TestDatabase, _ kind: WriterKind) async throws {
        defer { hold.release() }
        let writer = database.writer
        let done = Mutex(false)
        let writing = Task {
            try await writer.write { db in try db.execute(sql: sql) }
            done.withLock { $0 = true }
        }
        let deadline = ContinuousClock.now + .seconds(kind == .pool ? 30 : 0.05)
        while !done.withLock({ $0 }), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        if kind == .pool { #expect(done.withLock { $0 }, "the commit lands during the fetch") }
        hold.release()
        try await writing.value
    }

    /// Both shapes Storage uses (`favoritesChanges` removes duplicates, `syncOutboxChanges` does
    /// not): a commit during the first fetch is never lost.
    @Test(arguments: WriterKind.allCases, [false, true])
    func aCommitDuringTheInitialFetchIsDelivered(_ kind: WriterKind, removeDuplicates: Bool) async throws {
        let database = try make(kind)
        let (values, hold) = blockedCountStream(database, blocking: 1, removeDuplicates: removeDuplicates)
        defer { hold.release() }
        try #require(await hold.waitUntilHeld(), "the initial fetch never ran: \(String(describing: values.error))")
        try await commit("INSERT INTO syncOutbox VALUES ('a', 'x')", whileHeld: hold, database, kind)
        let seen = try await values.wait { $0.last == 1 }
        #expect(seen.last == 1)
        // Bursts may coalesce; an equal value never repeats when duplicates are removed.
        if removeDuplicates { #expect(zip(seen, seen.dropFirst()).allSatisfy { $0 < $1 }) }
        #expect(!hold.timedOut)
        #expect(values.error == nil)
    }

    /// The same for a fetch that a change started: the commit that lands while it runs gets a
    /// fetch of its own.
    @Test(arguments: WriterKind.allCases, [false, true])
    func aCommitDuringAnInFlightFetchIsDelivered(_ kind: WriterKind, removeDuplicates: Bool) async throws {
        let database = try make(kind)
        let (values, hold) = blockedCountStream(database, blocking: 2, removeDuplicates: removeDuplicates)
        defer { hold.release() }
        try #require(try await values.wait { $0 == [0] } == [0], "no initial value: \(String(describing: values.error))")
        // Not awaited before the fetch is held: the fetch may run inside the write's call.
        let writer = database.writer
        let first = Task { try await writer.write { db in try db.execute(sql: "INSERT INTO syncOutbox VALUES ('a', 'x')") } }
        try #require(await hold.waitUntilHeld(), "the change's fetch never ran: \(String(describing: values.error))")
        try await commit("INSERT INTO syncOutbox VALUES ('b', 'x')", whileHeld: hold, database, kind)
        try await first.value
        let seen = try await values.wait { $0.last == 2 }
        #expect(seen.last == 2)
        if removeDuplicates { #expect(zip(seen, seen.dropFirst()).allSatisfy { $0 < $1 }) }
        #expect(!hold.timedOut)
        #expect(values.error == nil)
    }

    @Test func eachIteratorObservesOnItsOwn() async throws {
        let database = try make(.memory)
        let observation = database.writer.observe(tracking: ["syncOutbox"], removeDuplicates: false) { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM syncOutbox")!
        }
        let first = Collector(observation)
        let second = Collector(observation)
        try await first.wait { $0 == [0] }
        try await second.wait { $0 == [0] }
        try await database.writer.write { db in try db.execute(sql: "INSERT INTO syncOutbox VALUES ('a', 'x')") }
        #expect(try await first.wait { $0.last == 1 } == [0, 1])
        #expect(try await second.wait { $0.last == 1 } == [0, 1])
    }
}
