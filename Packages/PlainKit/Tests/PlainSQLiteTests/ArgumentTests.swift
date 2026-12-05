import Foundation
import PlainSQLite
import SQLite3
import Testing

/// GRDB's binding algorithm (design section 5): named and positional values, a name used twice,
/// missing names, leftovers, multi-statement consumption and `?NNN`, with GRDB's error texts.
@Suite struct ArgumentTests {
    // MARK: extractBindings alone

    @Test func namedTakesItsValueFirstThenTheNextPositional() throws {
        var arguments: StatementArguments = [1, 2]
        arguments += ["b": "B"]
        let bindings = try arguments.extractBindings(forParameterNames: ["a", nil, "b"], sql: "s", allowingRemainingValues: false)
        #expect(bindings == [.integer(1), .integer(2), .text("B")])
        #expect(arguments.values.isEmpty)
    }

    @Test func missingNameThrowsGRDBsMessage() {
        var arguments: StatementArguments = ["x": 1]
        #expect {
            try arguments.extractBindings(forParameterNames: ["a"], sql: "SELECT :a", allowingRemainingValues: false)
        } throws: { error in
            let error = error as! DatabaseError
            return error.resultCode == SQLITE_MISUSE && error.message == "missing statement argument: a" && error.sql == "SELECT :a"
        }
    }

    @Test func tooFewPositionalValuesThrow() {
        var arguments: StatementArguments = [1]
        #expect {
            try arguments.extractBindings(forParameterNames: [nil, nil], sql: "s", allowingRemainingValues: true)
        } throws: { error in
            (error as! DatabaseError).message == "wrong number of statement arguments: 1"
        }
    }

    @Test func leftoverValuesThrowUnlessAllowed() throws {
        var strict: StatementArguments = [1, 2, 3]
        #expect {
            try strict.extractBindings(forParameterNames: [nil], sql: "s", allowingRemainingValues: false)
        } throws: { error in
            (error as! DatabaseError).message == "wrong number of statement arguments: 3"
        }
        var lenient: StatementArguments = [1, 2, 3]
        let bindings = try lenient.extractBindings(forParameterNames: [nil], sql: "s", allowingRemainingValues: true)
        #expect(bindings == [.integer(1)])
        #expect(lenient.values == [.integer(2), .integer(3)])
    }

    @Test func plusEqualsConcatenatesAndMerges() {
        var arguments: StatementArguments = [1]
        arguments += [2, 3]
        arguments += ["a": "x"]
        #expect(arguments.values == [.integer(1), .integer(2), .integer(3)])
        #expect(arguments.namedValues == ["a": .text("x")])
    }

    @Test func initializers() {
        let optionals: [String?] = ["a", nil]
        #expect(StatementArguments(optionals).values == [.text("a"), .null])
        let existentials: [any DatabaseValueConvertible] = [true, 2.5]
        #expect(StatementArguments([1] + existentials).values == [.integer(1), .integer(1), .real(2.5)])
        #expect(StatementArguments(["k": 1]).namedValues == ["k": .integer(1)])
        #expect(StatementArguments().isEmpty)
    }

    // MARK: Through SQLite

    @Test func aNameUsedTwiceBindsOnce() async throws {
        let database = try TestDatabase(.memory)
        let values = try await database.writer.read { db in
            let row = try Row.fetchOne(db, sql: "SELECT :a, ?, :a", arguments: ["x", "y"])!
            return [row[0], row[1], row[2]] as [String]
        }
        #expect(values == ["x", "y", "x"])
    }

    @Test func mixedNamedAndPositional() async throws {
        let database = try TestDatabase(.memory)
        let values = try await database.writer.read { db in
            var arguments: StatementArguments = [1, 2]
            arguments += ["b": 20]
            arguments += ["c": 30]
            let row = try Row.fetchOne(db, sql: "SELECT ?, :b, @c, $d", arguments: arguments)
            return row.map { [$0[0], $0[1], $0[2], $0[3]] as [Int] }
        }
        #expect(values == [1, 20, 30, 2])
    }

    @Test func numberedParameters() async throws {
        let database = try TestDatabase(.memory)
        let values = try await database.writer.read { db in
            let row = try Row.fetchOne(db, sql: "SELECT ?2, ?1", arguments: [10, 20])!
            return [row[0], row[1]] as [Int]
        }
        #expect(values == [20, 10])
    }

    @Test func multiStatementExecuteConsumesPositionalValuesInOrder() async throws {
        let database = try TestDatabase(.memory)
        let rows = try await database.writer.write { db in
            try db.execute(sql: "CREATE TABLE t (a, b)")
            var arguments: StatementArguments = [1, 2]
            arguments += ["x": "X"]
            try db.execute(sql: "INSERT INTO t (a) VALUES (?); INSERT INTO t (a, b) VALUES (?, :x); -- done", arguments: arguments)
            return try Row.fetchAll(db, sql: "SELECT a, b FROM t ORDER BY rowid").map { [$0.databaseValue(at: 0), $0.databaseValue(at: 1)] }
        }
        #expect(rows == [[.integer(1), .null], [.integer(2), .text("X")]])
    }

    @Test func multiStatementLeftoversThrow() async throws {
        let database = try TestDatabase(.memory)
        await #expect {
            try await database.writer.write { db in
                try db.execute(sql: "CREATE TABLE t (a); INSERT INTO t VALUES (?)", arguments: [1, 2])
            }
        } throws: { error in
            let error = error as! DatabaseError
            return error.resultCode == SQLITE_MISUSE && error.message == "wrong number of statement arguments: 2"
        }
        // The write rolled back.
        #expect(try await database.writer.read { db in try db.tableExists("t") } == false)
    }

    @Test func statementExecuteRejectsLeftovers() async throws {
        let database = try TestDatabase(.memory)
        await #expect(throws: DatabaseError.self) {
            try await database.writer.write { db in
                try db.execute(sql: "CREATE TABLE t (a)")
                try db.makeStatement(sql: "INSERT INTO t VALUES (?)").execute(arguments: [1, 2])
            }
        }
    }

    @Test func makeStatementRefusesMultipleStatements() async throws {
        let database = try TestDatabase(.memory)
        await #expect {
            try await database.writer.read { db in _ = try db.makeStatement(sql: "SELECT 1; SELECT 2") }
        } throws: { error in
            let error = error as! DatabaseError
            return error.resultCode == SQLITE_MISUSE && (error.message ?? "").hasPrefix("Multiple statements found")
        }
        let sql = try await database.writer.read { db in try db.makeStatement(sql: "SELECT 1; -- comment").sql }
        #expect(sql.hasPrefix("SELECT 1"))
    }

    @Test func syntaxErrorsCarryTheirSQL() async throws {
        let database = try TestDatabase(.memory)
        await #expect {
            try await database.writer.read { db in _ = try db.makeStatement(sql: "SELEC 1") }
        } throws: { error in
            let error = error as! DatabaseError
            return error.resultCode == SQLITE_ERROR && error.sql == "SELEC 1"
                && error.description.hasPrefix("SQLite error 1: near \"SELEC\": syntax error - while executing `SELEC 1`")
        }
    }
}
