import Foundation
import GRDB
@testable import Storage
import Testing

// A GRDB oracle (docs/research/own-sqlite-design.md, sections 6 and 9): these probes run GRDB 7.12
// itself and pin `values.json` and `date-parser.json` to what it does. PlainSQLite's
// `ValueGoldenTests` read their copies, so the golden that gates both backends stays tied to
// GRDB until step 3 removes GRDB and this file.

extension SQLRecorder {
    /// Records a GRDB queue's connection.
    convenience init(grdb queue: DatabaseQueue) throws {
        try self.init { body in try queue.inDatabase { db in body(db.sqliteConnection!) } }
    }
}

/// Section 6 of the design as data (`Goldens/values.json`): how GRDB 7.12 reads every storage
/// class into each Swift type Plain uses, per path, from an untyped column (`CREATE TABLE p (v)`,
/// so no affinity converts the stored value first), and how each Swift value binds.
/// Non-throwing `Row` subscripts trap where these throw; traps are not probed.
@Suite struct ValueProbeTests {
    static let stored = [
        "NULL", "0", "1", "-1", "2", "9007199254740993", "9223372036854775807", "-9223372036854775808",
        "0.5", "1.0", "-0.0", "1e308", "9.2233720368547758e18", "1.0000000000000002",
        "'1'", "'0'", "'abc'", "''", "' 12'", "'12abc'", "'true'", "'2.5'",
        "'2024-01-02 03:04:05.678'", "'2024-01-02T03:04:05.6789Z'", "'2024-01-02'", "'12:00:00'",
        "'E621E1F8-C36C-495A-93FC-0C247A3E6E5F'", "'e621e1f8-c36c-495a-93fc-0c247a3e6e5f'", "'https://a.example/x y'",
        "'a' || char(0) || 'b'", "x''", "x'00'", "x'616263'", "x'E621E1F8C36C495A93FC0C247A3E6E5F'",
    ]

    struct StoredProbe: Codable, Equatable {
        var literal: String
        var cell: String
        /// Type, then path, then `nil`, `throws` or the exact value (`Reflect`).
        var reads: [String: [String: String]]
    }

    struct BindProbe: Codable, Equatable {
        var label: String
        var cell: String
        var expanded: String
        /// The value read back as the same type (fast path), for dates and doubles.
        var readBack: String?
    }

    struct Values: Codable, Equatable {
        var stored: [StoredProbe]
        var bindings: [BindProbe]
    }

    struct Box<T: Decodable>: Decodable, FetchableRecord { var v: T? }
    struct Required<T: Decodable>: Decodable, FetchableRecord { var v: T }

    static let query = "SELECT v FROM p WHERE rowid = ?"

    static func outcome(_ body: () throws -> Any?) -> String {
        do {
            guard let value = try body() else { return "nil" }
            if case .null = Reflect.json(value) { return "nil" }
            if case .string(let s) = Reflect.json(value) { return s }
            return Reflect.json(value).sortKey
        } catch {
            return "throws"
        }
    }

    /// Types with a fast path (`StatementColumnConvertible`): cursors and typed fetches read the
    /// statement's column directly.
    static func reads<T: DatabaseValueConvertible & StatementColumnConvertible & Decodable>(
        _ type: T.Type, _ db: Database, _ rowid: Int64
    ) -> [String: String] {
        [
            "fetchOne": outcome { try T.fetchOne(db, sql: query, arguments: [rowid]) },
            "fetchAll": outcome { try T.fetchAll(db, sql: query, arguments: [rowid]).first },
            "optionalFetchAll": outcome { try Optional<T>.fetchAll(db, sql: query, arguments: [rowid]).first ?? nil },
            "cursorRow": outcome {
                // The cursor must outlive the borrowed row: releasing it resets the statement.
                let cursor = try Row.fetchCursor(db, sql: query, arguments: [rowid])
                let row = try cursor.next()!
                return try withExtendedLifetime(cursor) { try row.decode(T?.self, atIndex: 0) }
            },
            "copiedRow": outcome { try Row.fetchOne(db, sql: query, arguments: [rowid])!.decode(T?.self, atIndex: 0) },
            "record": outcome { try Box<T>.fetchOne(db, sql: query, arguments: [rowid])?.v },
            "recordRequired": outcome { try Required<T>.fetchOne(db, sql: query, arguments: [rowid])?.v },
        ]
    }

    /// Types without one (URL): every path goes through `DatabaseValue`.
    static func reads<T: DatabaseValueConvertible & Decodable>(_ type: T.Type, _ db: Database, _ rowid: Int64) -> [String: String] {
        [
            "fetchOne": outcome { try T.fetchOne(db, sql: query, arguments: [rowid]) },
            "fetchAll": outcome { try T.fetchAll(db, sql: query, arguments: [rowid]).first },
            "optionalFetchAll": outcome { try Optional<T>.fetchAll(db, sql: query, arguments: [rowid]).first ?? nil },
            "cursorRow": outcome {
                // The cursor must outlive the borrowed row: releasing it resets the statement.
                let cursor = try Row.fetchCursor(db, sql: query, arguments: [rowid])
                let row = try cursor.next()!
                return try withExtendedLifetime(cursor) { try row.decode(T?.self, atIndex: 0) }
            },
            "copiedRow": outcome { try Row.fetchOne(db, sql: query, arguments: [rowid])!.decode(T?.self, atIndex: 0) },
            "record": outcome { try Box<T>.fetchOne(db, sql: query, arguments: [rowid])?.v },
            "recordRequired": outcome { try Required<T>.fetchOne(db, sql: query, arguments: [rowid])?.v },
        ]
    }

    static func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: seconds) }

    static let bindings: [(String, any DatabaseValueConvertible & Sendable)] = [
        ("Int 0", 0), ("Int64.min", Int64.min), ("Int64.max", Int64.max),
        ("Double.nan", Double.nan), ("Double.infinity", Double.infinity), ("-Double.infinity", -Double.infinity),
        ("Double -0.0", -0.0), ("Double 0.1", 0.1), ("Double 1.0000000000000002", 1.0000000000000002),
        ("Double.greatestFiniteMagnitude", Double.greatestFiniteMagnitude), ("Double.leastNonzeroMagnitude", Double.leastNonzeroMagnitude),
        ("Bool true", true), ("Bool false", false),
        ("String empty", ""), ("String NUL", "a\u{0}b"), ("String é", "é"), ("String emoji", "🌞"),
        ("Data empty", Data()), ("Data NUL", Data([0])), ("Data abc", Data("abc".utf8)),
        ("Date 1.0015", date(1.0015)), ("Date 1.9996", date(1.9996)), ("Date -1.0005", date(-1.0005)), ("Date 0.0004", date(0.0004)),
        ("Date 1709251200.123", date(1_709_251_200.123)), ("Date year 1", date(-62_135_596_800 + 86_400)), ("Date year 9999", date(253_402_300_000)),
        ("UUID", UUID(uuidString: "e621e1f8-c36c-495a-93fc-0c247a3e6e5f")!), ("URL", URL(string: "https://a.example/%C3%A9?x=1#y")!),
    ]

    @Test func valuesMatchTheGolden() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in try db.execute(sql: "CREATE TABLE p (v)") }
        var stored: [StoredProbe] = []
        try queue.write { db in
            for literal in Self.stored {
                try db.execute(sql: "DELETE FROM p")
                try db.execute(sql: "INSERT INTO p (rowid, v) VALUES (1, \(literal))")
                let cell = Exact.cell(try HarnessBackend.rawRows(connection: db.sqliteConnection!, sql: "SELECT v FROM p").rows[0][0])
                stored.append(StoredProbe(literal: literal, cell: cell, reads: [
                    "Int": Self.reads(Int.self, db, 1), "Int64": Self.reads(Int64.self, db, 1),
                    "Double": Self.reads(Double.self, db, 1), "Bool": Self.reads(Bool.self, db, 1),
                    "String": Self.reads(String.self, db, 1), "Data": Self.reads(Data.self, db, 1),
                    // GRDB's date parser asserts `strlen == length` (SQLiteDateParser.swift:18): text
                    // with a NUL traps in debug builds, so it is recorded, not run.
                    "Date": literal.contains("char(0)") ? ["all": "trap: SQLiteDateParser assert (debug)"] : Self.reads(Date.self, db, 1),
                    "UUID": Self.reads(UUID.self, db, 1), "URL": Self.reads(URL.self, db, 1),
                ]))
            }
        }
        let recorder = try SQLRecorder(grdb: queue)
        defer { try? recorder.detach() }
        var bindings: [BindProbe] = []
        for (label, value) in Self.bindings {
            _ = recorder.take()
            try queue.write { db in
                try db.execute(sql: "DELETE FROM p")
                try db.execute(sql: "INSERT INTO p (rowid, v) VALUES (1, ?)", arguments: [value])
            }
            let expanded = recorder.take().first { $0.sql.hasPrefix("INSERT") }?.expanded ?? ""
            try recorder.whileMuted {
                try queue.read { db in
                    let cell = Exact.cell(try HarnessBackend.rawRows(connection: db.sqliteConnection!, sql: "SELECT v FROM p").rows[0][0])
                    var readBack: String?
                    if value is Date { readBack = Self.outcome { try Date.fetchOne(db, sql: Self.query, arguments: [1]) } }
                    if value is Double { readBack = Self.outcome { try Double.fetchOne(db, sql: Self.query, arguments: [1]) } }
                    bindings.append(BindProbe(label: label, cell: cell, expanded: expanded, readBack: readBack))
                }
            }
        }
        try Goldens.check(Values(stored: stored, bindings: bindings), "values.json")
    }

    /// The identity `localWins` relies on: a date read from the database, written and read
    /// again, is the same `Date`.
    @Test func aDateReadBackIsStableThroughAnotherWrite() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: "CREATE TABLE p (v)")
            for seconds in [1.0015, 1.9996, 1_709_251_200.1234, -1.0005, 0.0004] {
                try db.execute(sql: "DELETE FROM p")
                try db.execute(sql: "INSERT INTO p (rowid, v) VALUES (1, ?)", arguments: [Self.date(seconds)])
                let first = try #require(try Date.fetchOne(db, sql: Self.query, arguments: [1]))
                try db.execute(sql: "UPDATE p SET v = ?", arguments: [first])
                let second = try #require(try Date.fetchOne(db, sql: Self.query, arguments: [1]))
                #expect(first == second, "\(seconds)")
            }
        }
    }
}

/// `SQLiteDateParser` and the `Calendar` step after it: which texts read as a `Date`, and as
/// which one, on the fast and the strict path (`Goldens/date-parser.json`).
@Suite struct DateParserTests {
    static let texts = [
        "2024-01-02", "2024-01-02 03:04", "2024-01-02 03:04:05", "2024-01-02T03:04:05", "2024-01-02 03:04:05.1",
        "2024-01-02 03:04:05.123", "2024-01-02 03:04:05.123456789", "2024-01-02 03:04:05Z", "2024-01-02T03:04:05.5+01:00",
        "2024-01-02 03:04:05-0130", "2024-01-02 03:04+02:00", "2024-01-02Z", "03:04:05", "03:04", "2024-1-2", "2024-01-02 3:04",
        "24-01-02", "2024-01-02 03:04:05.", "2024-01-02 03:04:05 ", " 2024-01-02", "", "0000-01-01", "0001-01-01 00:00:00.000",
        "9999-12-31 23:59:59.999", "2024-02-30", "2024-13-01", "2024-01-02 25:00", "2024-01-02 03:60", "2024-01-02 03:04:61",
        "2024-01-02 03:04:05.000Z", "2024-01-02 03:04:05+14:00", "2024-01-02 03:04:05+2", "2024-01-02x03:04",
    ]

    struct Parse: Codable, Equatable {
        var text: String
        var fast: String
        var strict: String
    }

    @Test func parserMatchesTheGolden() throws {
        let queue = try DatabaseQueue()
        let results = try queue.read { db in
            try Self.texts.map { text in
                Parse(
                    text: text,
                    fast: ValueProbeTests.outcome { try Date.fetchOne(db, sql: "SELECT ?", arguments: [text]) },
                    strict: ValueProbeTests.outcome { try Row.fetchOne(db, sql: "SELECT ?", arguments: [text])!.decode(Date?.self, atIndex: 0) })
            }
        }
        try Goldens.check(results, "date-parser.json")
    }
}
