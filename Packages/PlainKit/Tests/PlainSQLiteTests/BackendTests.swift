import Foundation
import PlainSQLite
import SQLite3
import Synchronization
import Testing

/// The rest of the backend contract: functions, schema queries, counters, checkpoint, trace,
/// connection setup, memory release and close.
@Suite struct BackendTests {
    @Test(arguments: WriterKind.allCases)
    func functionsConvertValuesBothWays(_ kind: WriterKind) async throws {
        let database = try TestDatabase(kind) { db in
            db.add(function: DatabaseFunction("echo", argumentCount: 1, pure: true) { $0[0] })
            db.add(function: DatabaseFunction("describe", argumentCount: 1) { values in
                switch values[0] {
                case .null: "null"
                case .integer: "integer"
                case .real: "real"
                case .text: "text"
                case .blob: "blob"
                }
            })
            db.add(function: DatabaseFunction("nullresult", argumentCount: 0) { _ in nil })
            db.add(function: DatabaseFunction("fail", argumentCount: 0) { _ in throw DatabaseError(message: "plain failure") })
        }
        let values = try await database.writer.read { db in
            let row = try Row.fetchOne(db, sql: "SELECT echo(1), echo(1.5), echo(?), echo(x'0001'), echo(NULL), describe(2.5), nullresult()", arguments: ["a\u{0}b"])!
            return (0..<7).map { row.databaseValue(at: $0) }
        }
        #expect(values == [.integer(1), .real(1.5), .text("a\u{0}b"), .blob(Data([0, 1])), .null, .text("real"), .null])
        await #expect {
            try await database.writer.read { db in try Int.fetchOne(db, sql: "SELECT fail()") }
        } throws: { error in
            let error = error as! DatabaseError
            return error.resultCode == SQLITE_ERROR && error.message == "plain failure"
        }
    }

    @Test func prepareRunsOnEveryConnection() async throws {
        let connections = Mutex(0)
        let database = try TestDatabase(.pool) { db in
            connections.withLock { $0 += 1 }
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
        }
        try await database.writer.write { db in try db.execute(sql: "CREATE TABLE t (x)") }
        let synchronous = try await database.writer.read { db in try Int.fetchOne(db, sql: "PRAGMA synchronous") }
        #expect(synchronous == 1) // NORMAL, on the reader
        #expect(connections.withLock { $0 } >= 2)
    }

    @Test(arguments: WriterKind.allCases)
    func connectionDefaults(_ kind: WriterKind) async throws {
        let database = try TestDatabase(kind)
        let (foreignKeys, journal) = try await database.writer.read { db in
            (try Bool.fetchOne(db, sql: "PRAGMA foreign_keys"), try String.fetchOne(db, sql: "PRAGMA journal_mode"))
        }
        #expect(foreignKeys == true)
        #expect(journal == (kind == .pool ? "wal" : "memory"))
    }

    @Test(arguments: WriterKind.allCases)
    func tableExistsIsCaseInsensitiveAndTablesOnly(_ kind: WriterKind) async throws {
        let database = try TestDatabase(kind)
        let results = try await database.writer.write { db in
            try db.execute(sql: "CREATE TABLE syncOutbox (x); CREATE VIEW v AS SELECT 1; CREATE TEMP TABLE scratch (y)")
            return try ["syncOutbox", "SYNCOUTBOX", "v", "scratch", "sqlite_master", "missing"].map { try db.tableExists($0) }
        }
        // GRDB 7.12: tables only, in any schema; views and sqlite_master are not tables.
        #expect(results == [true, true, false, true, false, false])
    }

    @Test(arguments: WriterKind.allCases)
    func counters(_ kind: WriterKind) async throws {
        let database = try TestDatabase(kind)
        let (changes, total, rowID) = try await database.writer.write { db in
            try db.execute(sql: "CREATE TABLE t (id INTEGER PRIMARY KEY, x)")
            try db.execute(sql: "INSERT INTO t (id, x) VALUES (41, 'a'), (42, 'b')")
            let rowID = db.lastInsertedRowID
            let before = db.totalChangesCount
            try db.execute(sql: "UPDATE t SET x = 'c'")
            return (db.changesCount, db.totalChangesCount - before, rowID)
        }
        #expect(changes == 2)
        #expect(total == 2)
        #expect(rowID == 42)
    }

    @Test func checkpointTruncatesTheWAL() async throws {
        let database = try TestDatabase(.pool)
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TABLE t (x)")
            try db.execute(sql: "INSERT INTO t VALUES (randomblob(100000))")
        }
        let wal = database.path! + "-wal"
        #expect(try FileManager.default.attributesOfItem(atPath: wal)[.size] as? Int ?? 0 > 0)
        try await database.writer.writeWithoutTransaction { db in try db.checkpoint(.truncate) }
        #expect(try FileManager.default.attributesOfItem(atPath: wal)[.size] as? Int == 0)
        for mode in [CheckpointMode.passive, .full, .restart] {
            try await database.writer.writeWithoutTransaction { db in try db.checkpoint(mode) }
        }
    }

    @Test func traceReportsSQLAndExpandedSQL() async throws {
        let database = try TestDatabase(.memory)
        let events = Mutex<[TraceEvent]>([])
        try await database.writer.writeWithoutTransaction { db in
            db.trace { event in events.withLock { $0.append(event) } }
            _ = try Int.fetchOne(db, sql: "SELECT ? + 1", arguments: [41])
            db.trace(nil)
            _ = try Int.fetchOne(db, sql: "SELECT 0")
        }
        let traced = events.withLock { $0 }
        #expect(traced.map(\.sql) == ["SELECT ? + 1"])
        #expect(traced.map(\.expandedSQL) == ["SELECT 41 + 1"])
    }

    /// The raw handle is the connection the operation runs on: what the C API changes through it
    /// the operation sees, and readers get their own connection.
    @Test(arguments: WriterKind.allCases)
    func sqliteConnectionIsTheOperationsConnection(_ kind: WriterKind) async throws {
        let database = try TestDatabase(kind)
        let changes = try await database.writer.writeWithoutTransaction { db in
            try db.execute(sql: "CREATE TABLE t (a)")
            #expect(sqlite3_exec(db.sqliteConnection, "INSERT INTO t VALUES (1), (2)", nil, nil, nil) == SQLITE_OK)
            #expect(sqlite3_get_autocommit(db.sqliteConnection) != 0)
            return (db.changesCount, try Int.fetchOne(db, sql: "SELECT count(*) FROM t"))
        }
        #expect(changes.0 == 2 && changes.1 == 2)
        let readerSees = try await database.writer.read { db in
            var statement: OpaquePointer?
            #expect(sqlite3_prepare_v2(db.sqliteConnection, "SELECT count(*) FROM t", -1, &statement, nil) == SQLITE_OK)
            defer { sqlite3_finalize(statement) }
            #expect(sqlite3_step(statement) == SQLITE_ROW)
            return sqlite3_column_int64(statement, 0)
        }
        #expect(readerSees == 2)
    }

    @Test(arguments: WriterKind.allCases)
    func bootstrapAccess(_ kind: WriterKind) throws {
        let database = try TestDatabase(kind)
        let inside = try database.writer.bootstrapWrite { db in
            try db.execute(sql: "CREATE TABLE t (x); INSERT INTO t VALUES (1)")
            return db.isInsideTransaction
        }
        #expect(inside == false)
        let (count, readInside) = try database.writer.bootstrapRead { db in
            (try Int.fetchOne(db, sql: "SELECT count(*) FROM t"), db.isInsideTransaction)
        }
        #expect(count == 1)
        #expect(readInside)
    }

    @Test(arguments: WriterKind.allCases)
    func releaseMemoryKeepsTheDatabaseWorking(_ kind: WriterKind) async throws {
        let database = try TestDatabase(kind)
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TABLE t (x)")
            _ = try db.cachedStatement(sql: "SELECT count(*) FROM t")
        }
        _ = try await database.writer.read { db in try Int.fetchOne(db.cachedStatement(sql: "SELECT count(*) FROM t")) }
        await database.writer.releaseMemory()
        try await database.writer.write { db in try db.execute(sql: "INSERT INTO t VALUES (1)") }
        #expect(try await database.writer.read { db in try Int.fetchOne(db.cachedStatement(sql: "SELECT count(*) FROM t")) } == 1)
    }

    /// Cached statements keep working across a schema change (GRDB re-prepares them) and a memory
    /// release, still validate their arguments, and never keep a connection from closing.
    @Test(arguments: WriterKind.allCases)
    func cachedStatementsReuseAndInvalidateMetadata(_ kind: WriterKind) async throws {
        let database = try TestDatabase(kind)
        let insert = "INSERT INTO t (x) VALUES (:x)"
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TABLE t (x)")
            for value in 0..<3 { try db.cachedStatement(sql: insert).execute(arguments: ["x": value]) }
            try db.execute(sql: "DROP TABLE t; CREATE TABLE t (x, y)")
            try db.cachedStatement(sql: insert).execute(arguments: ["x": 9])
            try #require(throws: DatabaseError.self) {
                try db.cachedStatement(sql: insert).execute(arguments: ["y": 9])
            }
        }
        await database.writer.releaseMemory()
        let rows = try await database.writer.write { db in
            try db.cachedStatement(sql: insert).execute(arguments: ["x": 10])
            return try Int.fetchAll(db.cachedStatement(sql: "SELECT x FROM t ORDER BY x"))
        }
        #expect(rows == [9, 10])
        try database.writer.close()
    }

    @Test(arguments: WriterKind.allCases)
    func closedDatabasesThrow(_ kind: WriterKind) async throws {
        let database = try TestDatabase(kind)
        try database.writer.close()
        await #expect(throws: (any Error).self) {
            try await database.writer.read { db in try Int.fetchOne(db, sql: "SELECT 1") }
        }
    }

    /// The primary code comes from an extended one, and an error without a message gets
    /// SQLite's text for its code. (The description's exact wording is not pinned.)
    @Test func primaryCodeComesFromTheExtendedOne() {
        let error = DatabaseError(resultCode: SQLITE_CONSTRAINT | (3 << 8), message: "m", sql: " SELECT 1 ")
        #expect(error.resultCode == SQLITE_CONSTRAINT)
        #expect(error.extendedResultCode == SQLITE_CONSTRAINT | (3 << 8))
        #expect(DatabaseError(message: "x").resultCode == SQLITE_ERROR)
        #expect(DatabaseError(resultCode: SQLITE_BUSY).message?.isEmpty == false)
    }

    @Test func sqliteErrorsMapToDatabaseError() async throws {
        let database = try TestDatabase(.memory)
        await #expect {
            try await database.writer.write { db in
                try db.execute(sql: "CREATE TABLE t (x UNIQUE); INSERT INTO t VALUES (1); INSERT INTO t VALUES (1)")
            }
        } throws: { error in
            let error = error as! DatabaseError
            return error.resultCode == SQLITE_CONSTRAINT && error.extendedResultCode == SQLITE_CONSTRAINT | (8 << 8)
                && error.sql == "INSERT INTO t VALUES (1)"
        }
    }
}
