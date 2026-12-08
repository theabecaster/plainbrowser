import Foundation
@testable import PlainSQLite
import SQLite3
import Synchronization
import Testing

/// Lane K's backend tests (design sections 2, 3 and 8). The SQL tests at the end pin what SQLite
/// sees to the statement sequences GRDB 7.12 ran for the same work (recorded on GRDB before its
/// removal), so the backend keeps GRDB's transaction, schema and error behavior.
@Suite struct NativeBackendTests {
    // MARK: Cancellation across a handoff (risk R2)

    /// A cancel that lands at the very end of an operation must never interrupt the next one on
    /// the same connection: `uninstall` runs under the lock before the queue takes the next block.
    @Test(arguments: WriterKind.allCases)
    func lateCancelsNeverReachTheNextOperation(_ kind: WriterKind) async throws {
        let database = try TestDatabase(kind)
        try database.writer.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE t (x); INSERT INTO t VALUES (1)") }
        let writer = database.writer
        for iteration in 0..<2_000 {
            let victim = Task { try await writer.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM t") } }
            if iteration % 2 == 0 { await Task.yield() }
            victim.cancel()
            _ = try? await victim.value
            // Not cancelled: must never see a CancellationError or SQLITE_INTERRUPT.
            let count = try await writer.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM t") }
            #expect(count == 1)
            if count != 1 { break }
        }
    }

    /// A write cancelled at random points either commits whole or not at all, and the next write
    /// is never interrupted.
    @Test(arguments: WriterKind.allCases)
    func cancelledWritesAreAtomic(_ kind: WriterKind) async throws {
        let database = try TestDatabase(kind)
        try database.writer.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE t (a, b)") }
        let writer = database.writer
        var committed = 0
        for index in 0..<300 {
            let task = Task {
                try await writer.write { db in
                    try db.execute(sql: "INSERT INTO t VALUES (?, 'a')", arguments: [index])
                    try db.execute(sql: "INSERT INTO t VALUES (?, 'b')", arguments: [index])
                }
            }
            if index % 3 == 0 { await Task.yield() }
            task.cancel()
            if (try? await task.value) != nil { committed += 1 }
            try await writer.write { db in try db.execute(sql: "INSERT INTO t VALUES (-1, 'probe'); DELETE FROM t WHERE a = -1") }
        }
        let (pairs, halves) = try await writer.read { db in
            (try Int.fetchOne(db, sql: "SELECT count(DISTINCT a) FROM t")!,
             try Int.fetchOne(db, sql: "SELECT count(*) FROM (SELECT a FROM t GROUP BY a HAVING count(*) != 2)")!)
        }
        #expect(pairs == committed)
        #expect(halves == 0)
    }

    /// An in-memory read cancelled while its `PRAGMA query_only = 1` steps. SQLite applies the
    /// flag when it compiles the pragma, so an interrupt there used to leave `query_only` on, and
    /// every later write failed with SQLITE_READONLY (seen under load in the fuzz suite). The
    /// trace callback runs inside the pragma's step, so the cancel lands there every time.
    @Test func aReadCancelledInItsQueryOnlyPragmaLeavesTheDatabaseWritable() async throws {
        let database = try TestDatabase(.memory)
        let writer = database.writer
        try writer.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE t (x)") }
        let victim = Mutex<Task<Int?, any Error>?>(nil)
        let go = Signal()
        let task = Task {
            await go.wait()
            return try await writer.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM t") }
        }
        victim.withLock { $0 = task }
        let hits = Mutex(0)
        try writer.bootstrapWrite { db in
            db.trace { event in
                guard event.sql == "PRAGMA query_only = 1" else { return }
                hits.withLock { $0 += 1 }
                victim.withLock { $0 }?.cancel()
            }
        }
        go.fire()
        let result = await task.result
        #expect(throws: CancellationError.self, "the read ended some other way") { try result.get() }
        try writer.bootstrapWrite { db in db.trace(nil) }
        #expect(hits.withLock { $0 } == 1, "the cancel did not land in the pragma")
        try await writer.write { db in try db.execute(sql: "INSERT INTO t VALUES (1)") }
        #expect(try await writer.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM t") } == 1)
    }

    // MARK: Readers

    /// Design section 8, "Reader open": a WAL database checkpointed with TRUNCATE, closed, with
    /// `-wal` and `-shm` deleted, opens READONLY readers without SQLITE_CANTOPEN or READONLY_*.
    @Test func readersOpenAfterTheWALIsGone() async throws {
        let directory = try TestFolders.make("PlainSQLiteTests")
        defer { TestFolders.remove(directory) }
        let path = directory.appending(path: "db.sqlite").path
        do {
            let pool = try DatabasePool(path: path, label: "PlainSQLiteTests") { _ in }
            try await pool.write { db in
                try db.execute(sql: "CREATE TABLE t (x)")
                for value in 0..<100 { try db.execute(sql: "INSERT INTO t VALUES (?)", arguments: [value]) }
            }
            try await pool.writeWithoutTransaction { db in try db.checkpoint(.truncate) }
            try pool.close()
        }
        for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
        #expect(!FileManager.default.fileExists(atPath: path + "-wal"))

        let pool = try DatabasePool(path: path, label: "PlainSQLiteTests") { _ in }
        defer { try? pool.close() }
        func readConcurrently() async throws -> [Int] {
            try await withThrowingTaskGroup(of: Int.self) { group in
                for _ in 0..<5 {
                    group.addTask {
                        try await pool.read { db in
                            Thread.sleep(forTimeInterval: 0.01)
                            return try Int.fetchOne(db, sql: "SELECT count(*) FROM t")!
                        }
                    }
                }
                return try await group.reduce(into: []) { $0.append($1) }
            }
        }
        #expect(try await readConcurrently() == Array(repeating: 100, count: 5))
        let writing = Task {
            try await pool.write { db in
                try db.execute(sql: "INSERT INTO t VALUES (100)")
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        #expect(try await readConcurrently().allSatisfy { $0 == 100 || $0 == 101 })
        try await writing.value
    }

    /// A warm reader sees a table the writer dropped (`HistorySearchIndex.finishIfDone`): reads
    /// compare `PRAGMA schema_version` and clear the schema cache.
    @Test func schemaChangesReachAWarmReader() async throws {
        let database = try TestDatabase(.pool)
        try await database.writer.write { db in try db.execute(sql: "CREATE TABLE moving (x); CREATE TABLE kept (y)") }
        for _ in 0..<3 {
            #expect(try await database.writer.read { db in try db.tableExists("moving") })
        }
        try await database.writer.write { db in try db.execute(sql: "DROP TABLE moving") }
        for _ in 0..<3 {
            #expect(try await database.writer.read { db in try db.tableExists("moving") } == false)
            #expect(try await database.writer.read { db in try db.tableExists("KEPT") })
        }
        try await database.writer.write { db in try db.execute(sql: "CREATE TABLE moving (x)") }
        #expect(try await database.writer.read { db in try db.tableExists("moving") })
    }

    /// The writer's own schema cache follows its DDL, and a rollback clears it.
    @Test(arguments: WriterKind.allCases)
    func theWritersSchemaCacheFollowsDDLAndRollbacks(_ kind: WriterKind) async throws {
        let database = try TestDatabase(kind)
        let results = try await database.writer.writeWithoutTransaction { db in
            var results: [Bool] = []
            results.append(try db.tableExists("t"))
            try db.execute(sql: "CREATE TABLE t (x)")
            results.append(try db.tableExists("t"))
            try db.execute(sql: "BEGIN; DROP TABLE t")
            results.append(try db.tableExists("t"))
            try db.execute(sql: "ROLLBACK")
            results.append(try db.tableExists("t"))
            return results
        }
        // Design section 5: any rollback clears the schema cache. GRDB 7.12 kept the cache it
        // filled inside the rolled-back transaction, so it still reported the table as dropped
        // (recorded difference K3).
        #expect(results == [false, true, false, true])
    }

    /// Design section 8, checkpoint TRUNCATE with readers open: the WAL is emptied once the
    /// readers are idle, and they keep reading the checkpointed data.
    @Test func checkpointTruncateWithIdleReaders() async throws {
        let database = try TestDatabase(.pool)
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TABLE t (x)")
            try db.execute(sql: "INSERT INTO t VALUES (randomblob(200000))")
        }
        _ = try await database.writer.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM t") }
        try await database.writer.writeWithoutTransaction { db in try db.checkpoint(.truncate) }
        let wal = database.path! + "-wal"
        #expect(try FileManager.default.attributesOfItem(atPath: wal)[.size] as? Int == 0)
        #expect(try await database.writer.read { db in try Int.fetchOne(db, sql: "SELECT length(x) FROM t") } == 200_000)
    }

    // MARK: Main thread (P1)

    // An exit test: macOS only, Swift Testing has none on iOS.
    #if os(macOS)
    /// Debug builds trap when a file database's bootstrap runs on the main thread.
    @Test func bootstrapOnTheMainThreadTrapsForAPool() async {
        await #expect(processExitsWith: .failure) {
            let directory = FileManager.default.temporaryDirectory
                .appending(path: "PlainSQLiteTests-\(UUID().uuidString)", directoryHint: .isDirectory)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let pool = try? DatabasePool(path: directory.appending(path: "db.sqlite").path, label: "PlainSQLiteTests") { _ in }
            try? FileManager.default.removeItem(at: directory)
            await MainActor.run {
                _ = try? pool?.bootstrapRead { db in try Int.fetchOne(db, sql: "SELECT 1") }
            }
        }
    }
    #endif

    /// In-memory databases are exempt: previews and the in-memory mode build them on main.
    @MainActor @Test func inMemoryBootstrapRunsOnTheMainThread() throws {
        let database = try InMemoryDatabase(label: "PlainSQLiteTests") { _ in }
        let value = try database.bootstrapWrite { db in try Int.fetchOne(db, sql: "SELECT 1") }
        #expect(value == 1)
        try database.close()
    }

    // MARK: Failed open and close

    @Test func aFileThatIsNotADatabaseFailsToOpen() throws {
        let directory = try TestFolders.make("PlainSQLiteTests")
        defer { TestFolders.remove(directory) }
        let path = directory.appending(path: "db.sqlite").path
        try Data(repeating: 0x42, count: 4096).write(to: URL(fileURLWithPath: path))
        #expect {
            _ = try DatabasePool(path: path, label: "PlainSQLiteTests") { _ in }
        } throws: { error in
            (error as? DatabaseError)?.resultCode == SQLITE_NOTADB
        }
        #expect(throws: DatabaseError.self) {
            _ = try DatabasePool(path: directory.appending(path: "missing/db.sqlite").path, label: "PlainSQLiteTests") { _ in }
        }
    }

    @Test(arguments: WriterKind.allCases)
    func closeIsIdempotentAndEveryEntryPointThrowsAfterIt(_ kind: WriterKind) async throws {
        let database = try TestDatabase(kind)
        _ = try await database.writer.read { db in try Int.fetchOne(db, sql: "SELECT 1") }
        try database.writer.close()
        try database.writer.close()
        await #expect(throws: DatabaseError.self) { try await database.writer.write { db in try db.execute(sql: "SELECT 1") } }
        await #expect(throws: DatabaseError.self) {
            try await database.writer.writeWithoutTransaction { db in try db.execute(sql: "SELECT 1") }
        }
        #expect(throws: DatabaseError.self) { try database.writer.bootstrapWrite { db in try db.execute(sql: "SELECT 1") } }
        await database.writer.releaseMemory()
    }

    /// `releaseMemory` after `close` must not touch the freed connection (review K-r1).
    @Test(arguments: WriterKind.allCases)
    func releaseMemoryAfterCloseIsANoOp(_ kind: WriterKind) async throws {
        for _ in 0..<20 {
            let database = try TestDatabase(kind)
            try database.writer.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE IF NOT EXISTS t (x)") }
            _ = try await database.writer.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM t") }
            try database.writer.close()
            await database.writer.releaseMemory()
            await database.writer.releaseMemory()
        }
    }

    /// The same, racing: close and memory release from separate tasks, in both orders.
    @Test(arguments: WriterKind.allCases)
    func releaseMemoryRacingCloseIsSafe(_ kind: WriterKind) async throws {
        for iteration in 0..<200 {
            let database = try TestDatabase(kind)
            let writer = database.writer
            _ = try await writer.read { db in try Int.fetchOne(db, sql: "SELECT 1") }
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await writer.releaseMemory() }
                group.addTask { try? writer.close() }
                if iteration % 2 == 0 { group.addTask { await writer.releaseMemory() } }
            }
            try writer.close()
            await writer.releaseMemory()
        }
    }

    /// A row whose cursor was a temporary: the row keeps the cursor alive through every borrowed
    /// access (`withExtendedLifetime(owner)`). Meaningful in an optimized build, where the
    /// cursor's last use is inside `firstRow`.
    @Test(arguments: WriterKind.allCases)
    func aRowOutlivesItsTemporaryCursor(_ kind: WriterKind) async throws {
        let database = try TestDatabase(kind)
        try database.writer.bootstrapWrite { db in
            try db.execute(sql: "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)")
            try db.execute(sql: "INSERT INTO t (name) VALUES ('first'), ('second')")
        }
        let checks = try await database.writer.read { db in
            var checks: [Bool] = []
            for _ in 0..<500 {
                let row = try Self.firstRow(db)
                _ = [UInt8](repeating: 0, count: 256) // churn the allocator between the steps
                checks.append(row[1] as String == "first")
                checks.append(row.index(forColumn: "NAME") == 1)
                checks.append(row.columnNames == ["id", "name"])
                checks.append(row.databaseValue(at: 0) == .integer(1))
                let copy = row.copy()
                checks.append(copy["name"] as String == "first")
            }
            return checks
        }
        #expect(checks.allSatisfy { $0 })
    }

    /// `tableExists` runs GRDB 7.12's statements in GRDB's order on main, temp and attached
    /// schemas: the schema list, temp first, each schema read lazily, stopping at a match.
    @Test(arguments: WriterKind.allCases)
    func tableExistsTracesLikeGRDB(_ kind: WriterKind) async throws {
        let directory = try TestFolders.make("PlainSQLiteTests-attach")
        defer { TestFolders.remove(directory) }
        let other = directory.appending(path: "other.sqlite").path
        let database = try TestDatabase(kind)
        try database.writer.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE t (x)") }
        let events = Mutex<[String]>([])
        let found = try await database.writer.writeWithoutTransaction { db in
            db.trace { event in events.withLock { $0.append(event.expandedSQL) } }
            defer { db.trace(nil) }
            var found: [Bool] = []
            found.append(try db.tableExists("t"))
            found.append(try db.tableExists("missing"))
            found.append(try db.tableExists("T"))
            try db.execute(sql: "CREATE TEMP TABLE scratch (x)")
            found.append(try db.tableExists("t"))
            found.append(try db.tableExists("scratch"))
            try db.execute(sql: "ATTACH DATABASE ? AS other", arguments: [other])
            try db.execute(sql: "CREATE TABLE other.elsewhere (x)")
            found.append(try db.tableExists("elsewhere"))
            found.append(try db.tableExists("nowhere"))
            try db.execute(sql: "DETACH DATABASE other")
            found.append(try db.tableExists("elsewhere"))
            return found
        }
        #expect(found == [true, false, true, true, true, true, false, false])
        let schemaList = "PRAGMA database_list"
        let main = "SELECT type, name, tbl_name, sql FROM sqlite_master"
        let temp = "SELECT type, name, tbl_name, sql FROM sqlite_temp_master"
        #expect(events.withLock { $0 }.map { $0.replacingOccurrences(of: other, with: "<other>") } == [
            schemaList, main,
            "CREATE TEMP TABLE scratch (x)",
            schemaList, temp, main,
            "ATTACH DATABASE '<other>' AS other",
            "CREATE TABLE other.elsewhere (x)",
            schemaList, temp, main, "SELECT type, name, tbl_name, sql FROM other.sqlite_master",
            "DETACH DATABASE other",
            schemaList, temp, main,
        ])
    }

    @inline(never) static func firstRow(_ db: Database) throws -> Row {
        try Row.fetchCursor(db, sql: "SELECT id, name FROM t ORDER BY id").next()!
    }

    /// `tableExists` sees tables in every schema: main, temp and attached (C2).
    @Test(arguments: WriterKind.allCases)
    func tableExistsSeesAttachedSchemas(_ kind: WriterKind) async throws {
        let directory = try TestFolders.make("PlainSQLiteTests-attach")
        defer { TestFolders.remove(directory) }
        let other = directory.appending(path: "other.sqlite").path
        let database = try TestDatabase(kind)
        let results = try await database.writer.writeWithoutTransaction { db in
            let before = try db.tableExists("elsewhere")
            try db.execute(sql: "ATTACH DATABASE ? AS other", arguments: [other])
            try db.execute(sql: "CREATE TABLE other.elsewhere (x)")
            try db.execute(sql: "CREATE TEMP TABLE scratch (x)")
            let attached = try db.tableExists("elsewhere")
            let temp = try db.tableExists("scratch")
            try db.execute(sql: "DETACH DATABASE other")
            let detached = try db.tableExists("elsewhere")
            return [before, attached, temp, detached]
        }
        #expect(results == [false, true, true, false])
    }

    // MARK: SQL as GRDB ran it

    /// Runs `work` on a fresh database of `kind` and returns the traced SQL.
    func traced(_ kind: WriterKind, _ work: @escaping @Sendable (Database) throws -> Void) async throws -> [String] {
        let database = try TestDatabase(kind)
        try database.writer.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE t (id INTEGER PRIMARY KEY, x)") }
        let events = Mutex<[String]>([])
        try await database.writer.writeWithoutTransaction { db in
            db.trace { event in events.withLock { $0.append(event.expandedSQL) } }
        }
        try await database.writer.write { db in try work(db) }
        _ = try? await database.writer.write { db in
            try db.execute(sql: "INSERT INTO t (x) VALUES ('rolled back')")
            throw DatabaseError(message: "abort")
        }
        try await database.writer.writeWithoutTransaction { db in db.trace(nil) }
        return events.withLock { $0 }
    }

    /// Transactions, multi-statement execute, records' cached statements and errors run GRDB's
    /// statement sequence.
    @Test(arguments: WriterKind.allCases)
    func writesRunGRDBsSQL(_ kind: WriterKind) async throws {
        let work: @Sendable (Database) throws -> Void = { db in
            var arguments: StatementArguments = [1]
            arguments += ["y": "two"]
            try db.execute(sql: "INSERT INTO t (x) VALUES (?); INSERT INTO t (x) VALUES (:y)", arguments: arguments)
            try db.cachedStatement(sql: "UPDATE t SET x = ? WHERE id = ?").execute(arguments: [3.5, 1])
            _ = try Row.fetchAll(db, sql: "SELECT * FROM t WHERE x = ?", arguments: ["two"])
            _ = try? db.execute(sql: "INSERT INTO t (id) VALUES (1)") // constraint failure inside the transaction
        }
        #expect(try await traced(kind, work) == [
            "BEGIN IMMEDIATE TRANSACTION",
            "INSERT INTO t (x) VALUES (1)",
            "INSERT INTO t (x) VALUES ('two')",
            "UPDATE t SET x = 3.5 WHERE id = 1",
            "SELECT * FROM t WHERE x = 'two'",
            "INSERT INTO t (id) VALUES (1)",
            "COMMIT TRANSACTION",
            "BEGIN IMMEDIATE TRANSACTION",
            "INSERT INTO t (x) VALUES ('rolled back')",
            "ROLLBACK TRANSACTION",
        ])
    }

    /// Reads: the transaction and schema statements around the body are GRDB's (a pool reader's
    /// deferred transaction and schema check; the in-memory connection's `query_only` switch).
    @Test(arguments: WriterKind.allCases)
    func readsRunGRDBsSQL(_ kind: WriterKind) async throws {
        let database = try TestDatabase(kind)
        try database.writer.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE t (x)") }
        let events = Mutex<[String]>([])
        _ = try await database.writer.read { db in
            db.trace { event in events.withLock { $0.append(event.sql) } }
            return try Int.fetchOne(db, sql: "SELECT count(*) FROM t")
        }
        _ = try await database.writer.read { db in
            defer { db.trace(nil) }
            return try Int.fetchOne(db, sql: "SELECT 1")
        }
        let expected = switch kind {
        case .memory:
            ["SELECT count(*) FROM t", "COMMIT TRANSACTION", "PRAGMA query_only = 0",
             "PRAGMA query_only = 1", "BEGIN DEFERRED TRANSACTION", "SELECT 1"]
        case .pool:
            ["SELECT count(*) FROM t", "COMMIT TRANSACTION", "BEGIN DEFERRED TRANSACTION", "PRAGMA schema_version", "SELECT 1"]
        }
        #expect(events.withLock { $0 } == expected)
    }

    /// Errors carry their result code and the statement's SQL. SQLite's own message text is not
    /// pinned (an OS SQLite update may reword it; nothing in Plain reads it).
    @Test func errorsCarryTheirCodeAndSQL() async throws {
        let cases: [(work: @Sendable (Database) throws -> Void, code: Int32, sql: String?)] = [
            ({ db in try db.execute(sql: "SELEC 1") }, 1, "SELEC 1"),
            ({ db in _ = try db.makeStatement(sql: "SELECT 1; SELECT 2") }, 21, "SELECT 1; SELECT 2"),
            ({ db in _ = try db.makeStatement(sql: "  -- nothing") }, 1, "  -- nothing"),
            ({ db in try db.execute(sql: "SELECT ?", arguments: [1, 2]) }, 21, nil),
            ({ db in try db.execute(sql: "SELECT :a") }, 21, "SELECT :a"),
            ({ db in try db.execute(sql: "INSERT INTO t (id) VALUES (1); INSERT INTO t (id) VALUES (1)") }, 1555, "INSERT INTO t (id) VALUES (1)"),
            ({ db in try db.execute(sql: "INSERT INTO missing VALUES (1)") }, 1, "INSERT INTO missing VALUES (1)"),
            ({ db in _ = try Int.fetchAll(db, sql: "SELECT NULL") }, 20, "SELECT NULL"),
            ({ db in try db.execute(sql: "SELECT \"no such column\" FROM t") }, 1, #"SELECT "no such column" FROM t"#),
        ]
        let database = try TestDatabase(.memory)
        try database.writer.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE t (id INTEGER PRIMARY KEY)") }
        for (index, testCase) in cases.enumerated() {
            var caught: DatabaseError?
            do {
                try await database.writer.write { db in try testCase.work(db) }
            } catch let error as DatabaseError {
                caught = error
            }
            let error = try #require(caught, "case \(index): no error")
            #expect(error.extendedResultCode == testCase.code, "case \(index)")
            #expect(error.sql == testCase.sql, "case \(index)")
            #expect(error.message?.isEmpty == false, "case \(index): a message")
        }
    }

    /// Z8: `close()` returns once a read in progress has ended and its reader is closed (GRDB's
    /// pool barrier), so the file opens again at once.
    @Test func closeWaitsForAReadInProgress() async throws {
        let database = try TestDatabase(.pool)
        let writer = database.writer
        try writer.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE t (x); INSERT INTO t VALUES (1)") }
        let inRead = Signal(), finish = DispatchSemaphore(value: 0), closeReturned = Signal()
        let events = Mutex<[String]>([])
        let read = Task {
            try await writer.read { db in
                inRead.fire()
                finish.wait()
                let value = try Int.fetchOne(db, sql: "SELECT x FROM t")
                events.withLock { $0.append("read ended") }
                return value
            }
        }
        await inRead.wait()
        Thread.detachNewThread {
            do { try writer.close() } catch { Issue.record("close threw \(error)") }
            events.withLock { $0.append("close returned") }
            closeReturned.fire()
        }
        try await Task.sleep(for: .milliseconds(100)) // time for close to reach the reader
        finish.signal()
        #expect(try await read.value == 1)
        await closeReturned.wait()
        #expect(events.withLock { $0 } == ["read ended", "close returned"])

        let reopened = try DatabasePool(path: database.path!, label: "PlainSQLiteTests") { _ in }
        #expect(try await reopened.read { db in try Int.fetchOne(db, sql: "SELECT x FROM t") } == 1)
        try await reopened.write { db in try db.execute(sql: "INSERT INTO t VALUES (2)") }
        try reopened.close()
    }

}
