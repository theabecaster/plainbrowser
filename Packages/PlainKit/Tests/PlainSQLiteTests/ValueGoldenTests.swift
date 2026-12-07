import Foundation
import PlainSQLite
import Synchronization
import Testing

/// Every cell of S0's GRDB 7.12 oracle (`Values/values.json`, `Values/date-parser.json`, recorded
/// on GRDB in step 0 and frozen): 34 stored values × 9 types × 7 read paths, the bindings, and the
/// date parser. PlainSQLite must read and bind exactly as GRDB did.
///
/// Path mapping: `fetchOne`, `fetchAll` (first) are the typed fetches; `optionalFetchAll` (GRDB's
/// `Optional<T>.fetchAll`, which Plain does not use) reads as a cursor's `decodeIfPresent`;
/// `cursorRow` is a borrowed row's `decodeIfPresent`; `copiedRow` an owned row's; `record` and
/// `recordRequired` are a `StoredRecord` decoding with `decodeIfPresent` and `decode`.
///
/// One recorded difference: GRDB traps (a debug assert in its date parser) on Date text with a
/// NUL; PlainSQLite throws (design, Deviations).
@Suite struct ValueGoldenTests {
    struct StoredProbe: Decodable { var literal: String; var cell: String; var reads: [String: [String: String]] }
    struct BindProbe: Decodable { var label: String; var cell: String; var expanded: String; var readBack: String? }
    struct Values: Decodable { var stored: [StoredProbe]; var bindings: [BindProbe] }
    struct Parse: Decodable { var text: String; var fast: String; var strict: String }

    static func load<T: Decodable>(_ name: String) throws -> T {
        let url = try #require(Bundle.module.url(forResource: "Values/\(name)", withExtension: "json"))
        return try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
    }

    static func hex(_ data: some Sequence<UInt8>) -> String { data.map { String(format: "%02x", $0) }.joined() }

    /// S0's encoding of a read value (`Reflect`).
    static func render(_ value: Any) -> String {
        switch value {
        case let v as Int: String(v)
        case let v as Int64: String(v)
        case let v as Bool: String(v)
        case let v as Double: "real:" + String(format: "%016llx", v.bitPattern)
        case let v as String: "text:" + hex(Array(v.utf8))
        case let v as Data: "blob:" + hex(v)
        case let v as Date: "date:" + String(format: "%016llx", v.timeIntervalSince1970.bitPattern)
        case let v as UUID: "uuid:" + v.uuidString
        case let v as URL: "url:" + hex(Array(v.absoluteString.utf8))
        default: "unknown \(value)"
        }
    }

    /// S0's encoding of a stored cell.
    static func cell(_ value: DatabaseValue) -> String {
        switch value {
        case .null: "null"
        case .integer(let v): "integer:\(v)"
        case .real(let v): "real:" + String(format: "%016llx", v.bitPattern)
        case .text(let v): "text:" + hex(Array(v.utf8))
        case .blob(let v): "blob:" + hex(v)
        }
    }

    static func outcome(_ body: () throws -> Any?) -> String {
        do {
            guard let value = try body() else { return "nil" }
            return render(value)
        } catch {
            return "throws"
        }
    }

    struct Box<T: DatabaseValueConvertible & StatementColumnDecodable>: StoredRecord {
        static var table: RecordTable { RecordTable(name: "p", columns: ["v"], primaryKey: ["v"], updateColumns: []) }
        var v: T?
        init(row: Row) throws { v = try row.decodeIfPresent(T.self, at: 0) }
        func encode(into values: inout ContiguousArray<DatabaseValue>) { values.append(v.databaseValue) }
    }

    struct Required<T: DatabaseValueConvertible & StatementColumnDecodable>: StoredRecord {
        static var table: RecordTable { RecordTable(name: "p", columns: ["v"], primaryKey: ["v"], updateColumns: []) }
        var v: T
        init(row: Row) throws { v = try row.decode(T.self, at: 0) }
        func encode(into values: inout ContiguousArray<DatabaseValue>) { values.append(v.databaseValue) }
    }

    struct AnyBox<T: DatabaseValueConvertible>: StoredRecord {
        static var table: RecordTable { RecordTable(name: "p", columns: ["v"], primaryKey: ["v"], updateColumns: []) }
        var v: T?
        let required: Bool
        init(row: Row) throws { v = try row.decodeIfPresent(T.self, at: 0); required = false }
        func encode(into values: inout ContiguousArray<DatabaseValue>) {}
    }

    struct AnyRequired<T: DatabaseValueConvertible>: StoredRecord {
        static var table: RecordTable { RecordTable(name: "p", columns: ["v"], primaryKey: ["v"], updateColumns: []) }
        var v: T
        init(row: Row) throws { v = try row.decode(T.self, at: 0) }
        func encode(into values: inout ContiguousArray<DatabaseValue>) {}
    }

    static let query = "SELECT v FROM p WHERE rowid = ?"

    static func optionalCursor(_ db: Database, _ decode: (Row) throws -> Any?) -> String {
        outcome {
            let cursor = try Row.fetchCursor(db, sql: query, arguments: [1])
            return try decode(cursor.next()!)
        }
    }

    /// Types with a fast path.
    static func reads<T: DatabaseValueConvertible & StatementColumnDecodable>(_: T.Type, _ db: Database) -> [String: String] {
        [
            "fetchOne": outcome { try T.fetchOne(db, sql: query, arguments: [1]) },
            "fetchAll": outcome { try T.fetchAll(db, sql: query, arguments: [1]).first },
            "optionalFetchAll": optionalCursor(db) { try $0.decodeIfPresent(T.self, at: 0) },
            "cursorRow": optionalCursor(db) { try $0.decodeIfPresent(T.self, at: 0) },
            "copiedRow": outcome { try Row.fetchOne(db, sql: query, arguments: [1])!.decodeIfPresent(T.self, at: 0) },
            "record": outcome { try Box<T>.fetchOne(db, sql: query, arguments: [1])?.v },
            "recordRequired": outcome { try Required<T>.fetchOne(db, sql: query, arguments: [1])?.v },
        ]
    }

    /// URL: no fast path; there is no typed fetch, so the two fetch cells read like the cursor,
    /// with NULL throwing in `fetchAll` as GRDB's non-optional fetch does.
    static func urlReads(_ db: Database) -> [String: String] {
        [
            "fetchOne": optionalCursor(db) { try $0.decodeIfPresent(URL.self, at: 0) },
            "fetchAll": optionalCursor(db) { try $0.decode(URL.self, at: 0) },
            "optionalFetchAll": optionalCursor(db) { try $0.decodeIfPresent(URL.self, at: 0) },
            "cursorRow": optionalCursor(db) { try $0.decodeIfPresent(URL.self, at: 0) },
            "copiedRow": outcome { try Row.fetchOne(db, sql: query, arguments: [1])!.decodeIfPresent(URL.self, at: 0) },
            "record": outcome { try AnyBox<URL>.fetchOne(db, sql: query, arguments: [1])?.v },
            "recordRequired": outcome { try AnyRequired<URL>.fetchOne(db, sql: query, arguments: [1])?.v },
        ]
    }

    @Test func storedValuesReadAsGRDBReadThem() async throws {
        let golden: Values = try Self.load("values")
        #expect(golden.stored.count == 34)
        let database = try TestDatabase(.memory)
        try database.writer.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE p (v)") }
        for probe in golden.stored {
            let (cell, reads) = try await database.writer.write { db in
                try db.execute(sql: "DELETE FROM p")
                try db.execute(sql: "INSERT INTO p (rowid, v) VALUES (1, \(probe.literal))")
                let cell = Self.cell(try Row.fetchOne(db, sql: "SELECT v FROM p")!.databaseValue(at: 0))
                let reads: [String: [String: String]] = [
                    "Int": Self.reads(Int.self, db), "Int64": Self.reads(Int64.self, db),
                    "Double": Self.reads(Double.self, db), "Bool": Self.reads(Bool.self, db),
                    "String": Self.reads(String.self, db), "Data": Self.reads(Data.self, db),
                    "Date": Self.reads(Date.self, db), "UUID": Self.reads(UUID.self, db), "URL": Self.urlReads(db),
                ]
                return (cell, reads)
            }
            #expect(cell == probe.cell, "\(probe.literal)")
            for (type, paths) in probe.reads {
                if paths == ["all": "trap: SQLiteDateParser assert (debug)"] {
                    // GRDB traps; PlainSQLite throws on every path but the NULL-checking ones.
                    #expect(Set(reads[type]!.values) == ["throws"], "\(probe.literal) \(type)")
                    continue
                }
                for (path, expected) in paths {
                    #expect(reads[type]?[path] == expected, "\(probe.literal) \(type).\(path)")
                }
            }
        }
    }

    @Test func valuesBindAsGRDBBoundThem() async throws {
        let golden: Values = try Self.load("values")
        func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: seconds) }
        let values: [String: any DatabaseValueConvertible] = [
            "Int 0": 0, "Int64.min": Int64.min, "Int64.max": Int64.max,
            "Double.nan": Double.nan, "Double.infinity": Double.infinity, "-Double.infinity": -Double.infinity,
            "Double -0.0": -0.0, "Double 0.1": 0.1, "Double 1.0000000000000002": 1.0000000000000002,
            "Double.greatestFiniteMagnitude": Double.greatestFiniteMagnitude, "Double.leastNonzeroMagnitude": Double.leastNonzeroMagnitude,
            "Bool true": true, "Bool false": false,
            "String empty": "", "String NUL": "a\u{0}b", "String é": "é", "String emoji": "🌞",
            "Data empty": Data(), "Data NUL": Data([0]), "Data abc": Data("abc".utf8),
            "Date 1.0015": date(1.0015), "Date 1.9996": date(1.9996), "Date -1.0005": date(-1.0005), "Date 0.0004": date(0.0004),
            "Date 1709251200.123": date(1_709_251_200.123), "Date year 1": date(-62_135_596_800 + 86_400), "Date year 9999": date(253_402_300_000),
            "UUID": UUID(uuidString: "e621e1f8-c36c-495a-93fc-0c247a3e6e5f")!, "URL": URL(string: "https://a.example/%C3%A9?x=1#y")!,
        ]
        #expect(Set(values.keys) == Set(golden.bindings.map(\.label)))
        let database = try TestDatabase(.memory)
        try database.writer.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE p (v)") }
        for probe in golden.bindings {
            let value = values[probe.label]!
            let expanded = Mutex<[String]>([])
            let (cell, readBack) = try await database.writer.write { db in
                try db.execute(sql: "DELETE FROM p")
                db.trace { event in expanded.withLock { $0.append(event.expandedSQL) } }
                try db.execute(sql: "INSERT INTO p (rowid, v) VALUES (1, ?)", arguments: [value])
                db.trace(nil)
                let cell = Self.cell(try Row.fetchOne(db, sql: "SELECT v FROM p")!.databaseValue(at: 0))
                var readBack: String?
                if value is Date { readBack = Self.outcome { try Date.fetchOne(db, sql: Self.query, arguments: [1]) } }
                if value is Double { readBack = Self.outcome { try Double.fetchOne(db, sql: Self.query, arguments: [1]) } }
                return (cell, readBack)
            }
            #expect(cell == probe.cell, "\(probe.label)")
            #expect(expanded.withLock { $0 } == [probe.expanded], "\(probe.label)")
            #expect(readBack == probe.readBack, "\(probe.label)")
        }
    }

    @Test func dateParserMatchesGRDB() async throws {
        let golden: [Parse] = try Self.load("date-parser")
        let database = try TestDatabase(.memory)
        for probe in golden {
            let (fast, strict) = try await database.writer.read { db in
                (Self.outcome { try Date.fetchOne(db, sql: "SELECT ?", arguments: [probe.text]) },
                 Self.outcome { try Row.fetchOne(db, sql: "SELECT ?", arguments: [probe.text])!.decodeIfPresent(Date.self, at: 0) })
            }
            #expect(fast == probe.fast, "\(probe.text)")
            #expect(strict == probe.strict, "\(probe.text)")
        }
    }
}
