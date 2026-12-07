import Foundation
import PlainSQLite
import SQLite3
import Synchronization
import Testing

/// The typed binding tap (design section 8) records every binding losslessly. `BindingTap` owns the
/// listeners for the whole `swift test` process (StorageTests' harness listens too), so these
/// tests only add and remove their own, and filter records by a table name only they use.
@Suite(.serialized) struct BindingTapTests {
    func recording(_ body: () async throws -> Void) async rethrows -> [BindingRecord] {
        let records = Mutex<[BindingRecord]>([])
        let token = BindingTap.addListener { record in records.withLock { $0.append(record) } }
        defer { BindingTap.removeListener(token) }
        try await body()
        return records.withLock { $0 }.filter { $0.sql.contains("tapped") }
    }

    @Test func recordsEveryStatementExactly() async throws {
        let database = try TestDatabase(.memory)
        try await database.writer.write { db in try db.execute(sql: "CREATE TABLE tapped (a, b)") }
        let real = 1.0000000000000002
        let records = try await recording {
            try await database.writer.write { db in
                // Statement.execute
                try db.makeStatement(sql: "INSERT INTO tapped VALUES (?, ?)").execute(arguments: [real, "a\u{0}b"])
                // Multi-statement execute: one record per statement, with its own SQL.
                var arguments: StatementArguments = [7]
                arguments += ["x": Data([0, 1])]
                try db.execute(sql: "INSERT INTO tapped VALUES (?, NULL); INSERT INTO tapped (a) VALUES (:x)", arguments: arguments)
                // Cursor start and fetchOne.
                _ = try Row.fetchAll(db, sql: "SELECT * FROM tapped WHERE a = ?", arguments: [real])
                _ = try Int.fetchOne(db, sql: "SELECT count(*) FROM tapped WHERE b = :b", arguments: ["b": "a\u{0}b"])
            }
        }
        #expect(records == [
            BindingRecord(sql: "INSERT INTO tapped VALUES (?, ?)", values: [.real(real), .text("a\u{0}b")]),
            BindingRecord(sql: "INSERT INTO tapped VALUES (?, NULL)", values: [.integer(7)]),
            BindingRecord(sql: "INSERT INTO tapped (a) VALUES (:x)", values: [.blob(Data([0, 1]))]),
            BindingRecord(sql: "SELECT * FROM tapped WHERE a = ?", values: [.real(real)]),
            BindingRecord(sql: "SELECT count(*) FROM tapped WHERE b = :b", values: [.text("a\u{0}b")]),
        ])
        if case .real(let bits) = records.first?.values.first { #expect(bits.bitPattern == real.bitPattern) }
        // Each record names the statement about to run.
        #expect(records.allSatisfy { $0.statementID != 0 })
    }

    @Test func recordsRecordWrites() async throws {
        let database = try TestDatabase(.memory)
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TABLE tapped (a TEXT PRIMARY KEY, b INTEGER NOT NULL, value TEXT) WITHOUT ROWID")
        }
        struct Tapped: StoredRecord {
            static let table = RecordTable(name: "tapped", columns: ["a", "b", "value"], primaryKey: ["a"], updateColumns: ["b", "value"])
            var a: String, b: Int, value: String?
            init(a: String, b: Int, value: String?) { (self.a, self.b, self.value) = (a, b, value) }
            init(row: Row) throws { (a, b, value) = (try row.decode(String.self, at: 0), try row.decode(Int.self, at: 1), try row.decodeIfPresent(String.self, at: 2)) }
            func encode(into values: inout ContiguousArray<DatabaseValue>) { values += [a.databaseValue, b.databaseValue, value.databaseValue] }
        }
        let records = try await recording {
            try await database.writer.write { db in
                try Tapped(a: "k", b: 1, value: nil).insert(db)
                try Tapped(a: "k", b: 2, value: "v").update(db)
            }
        }
        #expect(records.map(\.values) == [[.text("k"), .integer(1), .null], [.integer(2), .text("v"), .text("k")]])
    }

    @Test func aListenerThatLeftHearsNothing() async throws {
        let database = try TestDatabase(.memory)
        let records = Mutex<[BindingRecord]>([])
        BindingTap.removeListener(BindingTap.addListener { record in records.withLock { $0.append(record) } })
        try await database.writer.write { db in try db.execute(sql: "CREATE TABLE tapped (a); INSERT INTO tapped VALUES (?)", arguments: [1]) }
        #expect(records.withLock { $0 }.isEmpty)
    }

    // An exit test: macOS only, Swift Testing has none on iOS.
    #if os(macOS)
    /// With no listener, a statement records nothing: `record` returns before it reads the SQL or
    /// builds a record. In a child process, where no other suite's listener is active; a listener
    /// that ran there would end it with a failure.
    /// Disabled under ThreadSanitizer and AddressSanitizer: the exit-test child process aborts
    /// (SIGABRT) in the sanitizer runtime before the body runs, so the result says nothing about
    /// the tap. Plain builds run it.
    @Test(.disabled(if: Sanitizers.active, "exit tests abort under sanitizers"))
    func aStatementWithNoListenerRecordsNothing() async {
        await #expect(processExitsWith: .success) {
            BindingTap.removeListener(BindingTap.addListener { _ in exit(1) })
            let database = try TestDatabase(.memory)
            try await database.writer.write { db in
                try db.execute(sql: "CREATE TABLE tapped (a); INSERT INTO tapped VALUES (?)", arguments: [1])
                _ = try Int.fetchOne(db, sql: "SELECT a FROM tapped WHERE a = ?", arguments: [1])
            }
            func unread() -> String { exit(1) }
            BindingTap.record(sql: unread(), values: [], statement: OpaquePointer(bitPattern: 1)!)
        }
    }
    #endif

    /// A tap that stays set for a whole run: each record must not wrap the closure again (it
    /// once did, through `Mutex`'s `inout`, and overflowed the stack after a few thousand).
    @Test func aLongLivedTapStaysFlat() async throws {
        let count = Mutex(0)
        let token = BindingTap.addListener { record in if record.sql == "tapped-flat" { count.withLock { $0 += 1 } } }
        defer { BindingTap.removeListener(token) }
        // A real statement, on a connection of its own: other listeners in the process (the
        // StorageTests harness) may read the handle.
        var connection: OpaquePointer?
        var statement: OpaquePointer?
        #expect(sqlite3_open(":memory:", &connection) == SQLITE_OK)
        #expect(sqlite3_prepare_v2(connection, "SELECT 1", -1, &statement, nil) == SQLITE_OK)
        defer { sqlite3_finalize(statement); sqlite3_close(connection) }
        let handle = UInt(bitPattern: statement)
        // On a thread with a small stack, so a growing chain of thunks would fail here.
        let thread = Thread {
            let statement = OpaquePointer(bitPattern: handle)!
            for _ in 0 ..< 200_000 { BindingTap.record(sql: "tapped-flat", values: [], statement: statement) }
        }
        thread.stackSize = 64 * 1024
        thread.start()
        while !thread.isFinished { try await Task.sleep(for: .milliseconds(10)) }
        #expect(count.withLock { $0 } == 200_000)
    }
}

extension BindingTapTests {
    /// The tap records application statements only, as it did on GRDB (C8): nothing for the
    /// backend's own SQL (transactions, schema queries, setup).
    @Test func bindingTapsSkipTheBackendsOwnSQL() async throws {
        let database = try TestDatabase(.pool) { db in
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
        }
        try await database.writer.write { db in try db.execute(sql: "CREATE TABLE tapped (a, b)") }
        let records = try await recording {
            try await database.writer.write { db in
                try db.execute(sql: "INSERT INTO tapped VALUES (?, ?)", arguments: [1, "x"])
                _ = try db.tableExists("tapped")
                _ = try Row.fetchAll(db.cachedStatement(sql: "SELECT * FROM tapped WHERE a = ?"), arguments: [1])
            }
            _ = try await database.writer.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM tapped") }
        }
        #expect(records == [
            BindingRecord(sql: "INSERT INTO tapped VALUES (?, ?)", values: [.integer(1), .text("x")]),
            BindingRecord(sql: "SELECT * FROM tapped WHERE a = ?", values: [.integer(1)]),
            BindingRecord(sql: "SELECT count(*) FROM tapped", values: []),
        ])
    }
}
