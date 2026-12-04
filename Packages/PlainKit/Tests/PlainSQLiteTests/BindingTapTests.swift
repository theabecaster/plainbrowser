import Foundation
import PlainSQLite
import Synchronization
import Testing

/// The one owner of the process-wide binding tap in this test target: installed once, never
/// replaced or cleared. Tests register a scoped listener instead, so no test can stop another's
/// capture.
enum TapListeners {
    private static let listeners = Mutex<[UUID: @Sendable (BindingRecord) -> Void]>([:])
    private static let installed: Void = {
        BindingTap._bindingTap = { record in
            for listener in listeners.withLock({ Array($0.values) }) { listener(record) }
        }
    }()

    static func with<T>(_ listener: @escaping @Sendable (BindingRecord) -> Void, _ body: () async throws -> T) async rethrows -> T {
        _ = installed
        let id = UUID()
        listeners.withLock { $0[id] = listener }
        defer { listeners.withLock { $0[id] = nil } }
        return try await body()
    }
}

/// The typed binding tap (design section 8) records every binding losslessly. Records are
/// filtered by a table name only these tests use.
@Suite(.serialized) struct BindingTapTests {
    func recording(_ body: () async throws -> Void) async rethrows -> [BindingRecord] {
        let records = Mutex<[BindingRecord]>([])
        try await TapListeners.with({ record in records.withLock { $0.append(record) } }, body)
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
        await TapListeners.with({ record in records.withLock { $0.append(record) } }) {}
        try await database.writer.write { db in try db.execute(sql: "CREATE TABLE tapped (a); INSERT INTO tapped VALUES (?)", arguments: [1]) }
        #expect(records.withLock { $0 }.isEmpty)
    }

    /// A tap that stays set for a whole run: each record must not wrap the closure again (it
    /// once did, through `Mutex`'s `inout`, and overflowed the stack after a few thousand).
    @Test func aLongLivedTapStaysFlat() async throws {
        let count = Mutex(0)
        try await TapListeners.with({ record in if record.sql == "tapped-flat" { count.withLock { $0 += 1 } } }) {
            // On a thread with a small stack, so a growing chain of thunks would fail here.
            let thread = Thread {
                let statement = OpaquePointer(bitPattern: 1)!
                for _ in 0 ..< 200_000 { BindingTap.record(sql: "tapped-flat", values: [], statement: statement) }
            }
            thread.stackSize = 64 * 1024
            thread.start()
            while !thread.isFinished { try await Task.sleep(for: .milliseconds(10)) }
        }
        #expect(count.withLock { $0 } == 200_000)
    }
}
