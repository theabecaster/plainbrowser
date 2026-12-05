import Foundation
import PlainSQLite
@testable import Storage
import Testing

/// The capture's argument decoding against real `sqlite3_expanded_sql` output, and the facts
/// that make it supplementary only: REAL is rendered with 15 significant digits and TEXT is cut
/// at a NUL (design revision 3).
@Suite struct ArgumentProbeTests {
    func capture(_ sql: String, _ arguments: StatementArguments) async throws -> (RawStatement, [CapturedValue]) {
        let database = try InMemoryDatabase()
        try await database.write { db in try db.execute(sql: "CREATE TABLE p (a, b, c, d)") }
        let recorder = try SQLRecorder(writer: database)
        defer { try? recorder.detach() }
        try await database.write { db in try db.execute(sql: sql, arguments: arguments) }
        let statement = try #require(recorder.take().first { !$0.sql.hasPrefix("BEGIN") && !$0.sql.hasPrefix("COMMIT") })
        return (statement, try SQLLexer.arguments(sql: statement.sql, expanded: statement.expanded))
    }

    @Test func positionalArgumentsDecode() async throws {
        let (statement, values) = try await capture(
            "INSERT INTO p (a, b, c, d) VALUES (?, ?, ?, ?)", [Int64.min, "it's 'q'", Data([0xAB, 0x00]), nil])
        #expect(values == [.integer(Int64.min), .text("it's 'q'"), .blob("ab00"), .null])
        #expect(statement.parameterNames == [nil, nil, nil, nil])
        #expect(!statement.readonly)
    }

    @Test func namedArgumentsUsedTwiceDecodeOnce() async throws {
        let (statement, values) = try await capture("UPDATE p SET a = :x, b = :x + 1 WHERE d = :y", ["x": 2.5, "y": "k"])
        #expect(statement.parameterNames == [":x", ":y"])
        #expect(values == [.real("2.5"), .text("k")])
    }

    @Test func expansionIsLossyForLongRealsAndNULs() async throws {
        let (_, reals) = try await capture("INSERT INTO p (a, b) VALUES (?, ?)", [1.0000000000000002, 0.1])
        #expect(reals == [.real("1.0"), .real("0.1")])
        let (_, texts) = try await capture("INSERT INTO p (a, b) VALUES (?, ?)", ["a\u{0}b", "a\u{0}c"])
        #expect(texts == [.text("a"), .text("a")])
        #expect(ScenarioInputCheck.significantDigits("1.23456789012345") == 15)
        #expect(ScenarioInputs.Input.real(1.0000000000000002).isAmbiguous)
        #expect(!ScenarioInputs.Input.real(0.1).isAmbiguous)
    }

    @Test func infinitiesAndNaN() async throws {
        let (statement, values) = try await capture("INSERT INTO p (a, b, c) VALUES (?, ?, ?)", [Double.infinity, -Double.infinity, Double.nan])
        // NaN binds NULL; the infinities render as SQLite prints them.
        #expect(values.count == 3 && values[2] == .null, "\(statement.expanded)")
        #expect(values[0] != .null && values[1] != .null)
    }

    @Test func lexerCanonicalFormKeepsLiterals() {
        #expect(SQLLexer.canonical("SELECT  'a  b'\n FROM\tt -- c") == "SELECT 'a  b' FROM t -- c")
        let tokens = SQLLexer.tokens("x'00' ?12 :name @n $v \"q\"\"x\" [a b] 1.5e-3 <= ->>")
        #expect(tokens.filter { $0.kind != .space }.map(\.kind) == [.blob, .parameter, .parameter, .parameter, .parameter, .identifier, .identifier, .number, .symbol, .symbol])
    }
}
