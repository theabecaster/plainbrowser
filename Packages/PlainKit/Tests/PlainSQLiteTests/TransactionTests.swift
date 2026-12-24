import Foundation
import PlainSQLite
import Synchronization
import Testing

/// Transactions, cancellation and transaction callbacks (design section 3), on both writers.
@Suite struct TransactionTests {
    func make(_ kind: WriterKind) throws -> TestDatabase {
        let database = try TestDatabase(kind)
        try database.writer.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE t (x)") }
        return database
    }

    func count(_ database: TestDatabase) async throws -> Int {
        try await database.writer.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM t")! }
    }

    // MARK: Transactions

    @Test(arguments: WriterKind.allCases)
    func writeCommitsAndAnErrorRollsBack(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let inside = try await database.writer.write { db in
            try db.execute(sql: "INSERT INTO t VALUES (1)")
            return db.isInsideTransaction
        }
        #expect(inside)
        await #expect(throws: DatabaseError.self) {
            try await database.writer.write { db in
                try db.execute(sql: "INSERT INTO t VALUES (2)")
                throw DatabaseError(message: "abort")
            }
        }
        #expect(try await count(database) == 1)
    }

    @Test(arguments: WriterKind.allCases)
    func writeWithoutTransactionRunsInAutocommit(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let inside = try await database.writer.writeWithoutTransaction { db in
            try db.execute(sql: "INSERT INTO t VALUES (1)")
            return db.isInsideTransaction
        }
        #expect(inside == false)
        #expect(try await count(database) == 1)
    }

    @Test(arguments: WriterKind.allCases)
    func readsCannotWrite(_ kind: WriterKind) async throws {
        let database = try make(kind)
        await #expect(throws: DatabaseError.self) {
            try await database.writer.read { db in try db.execute(sql: "INSERT INTO t VALUES (1)") }
        }
        // The in-memory read's query_only ends with the read.
        try await database.writer.write { db in try db.execute(sql: "INSERT INTO t VALUES (1)") }
        #expect(try await count(database) == 1)
    }

    @Test func poolReadsRunDuringAWriteAndSeeTheLastCommit() async throws {
        let database = try make(.pool)
        try await database.writer.write { db in try db.execute(sql: "INSERT INTO t VALUES (1)") }
        let started = Signal()
        let release = DispatchSemaphore(value: 0)
        let writing = Task {
            try await database.writer.write { db in
                try db.execute(sql: "INSERT INTO t VALUES (2)")
                started.fire()
                release.wait()
            }
        }
        await started.wait()
        #expect(try await count(database) == 1)
        release.signal()
        try await writing.value
        #expect(try await count(database) == 2)
    }

    // MARK: Cancellation

    @Test(arguments: WriterKind.allCases)
    func cancelledBeforeItsTurnNeverTouchesTheDatabase(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let started = Signal()
        let release = DispatchSemaphore(value: 0)
        let blocker = Task {
            try await database.writer.write { _ in
                started.fire()
                release.wait()
            }
        }
        await started.wait()
        let ran = Mutex(false)
        let queued = Task {
            try await database.writer.write { db in
                ran.withLock { $0 = true }
                try db.execute(sql: "INSERT INTO t VALUES (1)")
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        queued.cancel()
        release.signal()
        try await blocker.value
        await #expect(throws: CancellationError.self) { try await queued.value }
        #expect(ran.withLock { $0 } == false)
        #expect(try await count(database) == 0)
    }

    @Test(arguments: WriterKind.allCases)
    func cancelledDuringAStatementReadThrows(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let started = Signal()
        let reading = Task {
            try await database.writer.read { db in
                started.fire()
                return try Int.fetchOne(db, sql: endlessCountSQL)
            }
        }
        await started.wait()
        try await Task.sleep(for: .milliseconds(50))
        reading.cancel()
        await #expect(throws: CancellationError.self) { try await reading.value }
        #expect(try await count(database) == 0) // the connection still works
    }

    @Test(arguments: WriterKind.allCases)
    func cancelledDuringAStatementWriteRollsBack(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let started = Signal()
        let writing = Task {
            try await database.writer.write { db in
                try db.execute(sql: "INSERT INTO t VALUES (0)")
                started.fire()
                try db.execute(sql: "INSERT INTO t \(endlessCountSQL)")
            }
        }
        await started.wait()
        try await Task.sleep(for: .milliseconds(50))
        writing.cancel()
        await #expect(throws: CancellationError.self) { try await writing.value }
        #expect(try await count(database) == 0)
    }

    @Test(arguments: WriterKind.allCases)
    func cancelledBetweenStatementsThrowsAtTheNextOne(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let started = Signal()
        let proceed = DispatchSemaphore(value: 0)
        let reachedSecond = Mutex(false)
        let writing = Task {
            try await database.writer.write { db in
                try db.execute(sql: "INSERT INTO t VALUES (1)")
                started.fire()
                proceed.wait()
                reachedSecond.withLock { $0 = true }
                try db.execute(sql: "INSERT INTO t VALUES (2)")
            }
        }
        await started.wait()
        writing.cancel()
        try await Task.sleep(for: .milliseconds(20))
        proceed.signal()
        await #expect(throws: CancellationError.self) { try await writing.value }
        #expect(reachedSecond.withLock { $0 })
        #expect(try await count(database) == 0)
    }

    /// A write's COMMIT is not exempt: cancelled after its last statement, it throws and rolls back.
    @Test(arguments: WriterKind.allCases)
    func cancelledAtCommitWriteRollsBack(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let started = Signal()
        let proceed = DispatchSemaphore(value: 0)
        let writing = Task {
            try await database.writer.write { db in
                try db.execute(sql: "INSERT INTO t VALUES (1)")
                started.fire()
                proceed.wait()
            }
        }
        await started.wait()
        writing.cancel()
        try await Task.sleep(for: .milliseconds(20))
        proceed.signal()
        await #expect(throws: CancellationError.self) { try await writing.value }
        #expect(try await count(database) == 0)
    }

    /// A read's COMMIT is exempt: cancelled after its last statement, it returns its value.
    @Test(arguments: WriterKind.allCases)
    func cancelledAtCommitReadReturns(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let started = Signal()
        let proceed = DispatchSemaphore(value: 0)
        let reading = Task {
            try await database.writer.read { db in
                let value = try Int.fetchOne(db, sql: "SELECT 7")
                started.fire()
                proceed.wait()
                return value
            }
        }
        await started.wait()
        reading.cancel()
        try await Task.sleep(for: .milliseconds(20))
        proceed.signal()
        #expect(try await reading.value == 7)
    }

    /// A COMMIT that fails (a deferred foreign key still broken) throws SQLite's error, rolls the
    /// write back, reports the rollback to its callbacks, and leaves the connection usable.
    @Test(arguments: WriterKind.allCases)
    func aFailedCommitRollsBackAndReportsTheRollback(_ kind: WriterKind) async throws {
        let database = try make(kind)
        try database.writer.bootstrapWrite { db in
            try db.execute(sql: """
                CREATE TABLE parent (id INTEGER PRIMARY KEY);
                CREATE TABLE child (parentID INTEGER REFERENCES parent(id) DEFERRABLE INITIALLY DEFERRED)
                """)
        }
        let events = Mutex<[String]>([])
        let failure = await #expect(throws: DatabaseError.self) {
            try await database.writer.write { db in
                db.afterNextTransaction(onCommit: { _ in events.withLock { $0.append("commit") } },
                                        onRollback: { _ in events.withLock { $0.append("rollback") } })
                try db.execute(sql: "INSERT INTO t VALUES (1)")
                try db.execute(sql: "INSERT INTO child VALUES (42)") // no parent: fails only at COMMIT
            }
        }
        #expect(failure?.resultCode == 19) // SQLITE_CONSTRAINT
        #expect(failure?.extendedResultCode == 787) // SQLITE_CONSTRAINT_FOREIGNKEY
        #expect(events.withLock { $0 } == ["rollback"])
        #expect(try await count(database) == 0)
        let inside = try await database.writer.write { db in
            try db.execute(sql: "INSERT INTO t VALUES (2)")
            return db.isInsideTransaction
        }
        #expect(inside)
        #expect(try await count(database) == 1)
    }

    // MARK: afterNextTransaction

    @Test(arguments: WriterKind.allCases)
    func callbacksRunOnCommitOrRollback(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let events = Mutex<[String]>([])
        try await database.writer.write { db in
            db.afterNextTransaction(onCommit: { _ in events.withLock { $0.append("commit") } },
                                    onRollback: { _ in events.withLock { $0.append("rollback") } })
            try db.execute(sql: "INSERT INTO t VALUES (1)")
        }
        _ = try? await database.writer.write { db in
            db.afterNextTransaction(onCommit: { _ in events.withLock { $0.append("commit 2") } },
                                    onRollback: { _ in events.withLock { $0.append("rollback 2") } })
            try db.execute(sql: "INSERT INTO t VALUES (2)")
            throw DatabaseError(message: "abort")
        }
        #expect(events.withLock { $0 } == ["commit", "rollback 2"])
    }

    /// Callbacks run in the order they were registered, once the transaction ended and before
    /// the writer's next operation starts (`clearSiteSettings` counts a clear this way, so every
    /// permission write after it sees the new count).
    @Test(arguments: WriterKind.allCases)
    func callbacksRunInOrderBeforeTheNextOperation(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let events = Mutex<[String]>([])
        try await database.writer.write { db in
            for name in ["first", "second", "third"] {
                db.afterNextTransaction(onCommit: { _ in events.withLock { $0.append(name) } })
            }
            try db.execute(sql: "INSERT INTO t VALUES (1)")
            events.withLock { $0.append("body") }
        }
        let seenByNextWrite = try await database.writer.write { _ in events.withLock { $0 } }
        #expect(seenByNextWrite == ["body", "first", "second", "third"])
    }

    /// An empty explicit COMMIT still delivers onCommit.
    @Test(arguments: WriterKind.allCases)
    func emptyCommitsDeliverOnCommit(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let events = Mutex<[String]>([])
        try await database.writer.write { db in
            db.afterNextTransaction(onCommit: { _ in events.withLock { $0.append("empty write") } })
        }
        try await database.writer.writeWithoutTransaction { db in
            db.afterNextTransaction(onCommit: { _ in events.withLock { $0.append("BEGIN; COMMIT") } })
            try db.execute(sql: "BEGIN DEFERRED TRANSACTION")
            try db.execute(sql: "COMMIT TRANSACTION")
        }
        #expect(events.withLock { $0 } == ["empty write", "BEGIN; COMMIT"])
    }

    /// The callback receives a working `Database`; its writes are committed in autocommit.
    @Test(arguments: WriterKind.allCases)
    func callbacksCanRunSQL(_ kind: WriterKind) async throws {
        let database = try make(kind)
        try await database.writer.write { db in
            db.afterNextTransaction(onCommit: { db in try? db.execute(sql: "INSERT INTO t VALUES ('from callback')") })
            try db.execute(sql: "INSERT INTO t VALUES (1)")
        }
        #expect(try await count(database) == 2)
    }

    /// A cancel during callback SQL neither interrupts nor fails it; the committed data stays.
    @Test(arguments: WriterKind.allCases)
    func cancelInsideACallbackIsSuppressed(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let handle = Mutex<Task<Void, any Error>?>(nil)
        let callbackError = Mutex<String?>("not run")
        let ready = Signal()
        let task = Task {
            await ready.wait()
            try await database.writer.write { db in
                db.afterNextTransaction(onCommit: { db in
                    handle.withLock { $0?.cancel() }
                    do {
                        try db.execute(sql: "INSERT INTO t VALUES ('callback')")
                        callbackError.withLock { $0 = nil }
                    } catch {
                        callbackError.withLock { $0 = "\(error)" }
                    }
                })
                try db.execute(sql: "INSERT INTO t VALUES (1)")
            }
        }
        handle.withLock { $0 = task }
        ready.fire()
        _ = try? await task.value
        #expect(callbackError.withLock { $0 } == nil)
        #expect(try await count(database) == 2)
    }
}
