import Foundation
import PlainSQLite
import SQLite3
import Testing

/// Rows (borrowed and owned), cursors and statement lifetimes.
@Suite struct RowCursorTests {
    let database: TestDatabase

    init() throws {
        database = try TestDatabase(.memory)
        try database.writer.bootstrapWrite { db in
            try db.execute(sql: "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT, score REAL)")
            for (index, name) in ["a", "b", "c"].enumerated() {
                try db.execute(sql: "INSERT INTO t (name, score) VALUES (?, ?)", arguments: [name, Double(index) + 0.5])
            }
        }
    }

    @Test func cursorYieldsBorrowedRowsAndCopiesSurvive() async throws {
        let (names, copies) = try await database.writer.read { db in
            let cursor = try Row.fetchCursor(db, sql: "SELECT id, name FROM t ORDER BY id")
            var names: [String] = []
            var copies: [Row] = []
            while let row = try cursor.next() {
                names.append(row["name"])
                copies.append(row.copy())
            }
            let atEnd = try cursor.next() == nil
            precondition(atEnd)
            return (names, copies.map { $0[1] as String })
        }
        #expect(names == ["a", "b", "c"])
        #expect(copies == ["a", "b", "c"])
    }

    @Test func nameLookupIsCaseInsensitiveAndFirstMatchWins() async throws {
        let values = try await database.writer.read { db in
            let owned = try Row.fetchOne(db, sql: "SELECT 1 AS a, 2 AS A, 3 AS Name")!
            let cursor = try Row.fetchCursor(db, sql: "SELECT 1 AS a, 2 AS A, 3 AS Name")
            let borrowed = try cursor.next()!
            return [
                owned["a"], owned["A"], owned["name"], borrowed["A"], borrowed["NAME"],
                owned["missing"] ?? -1, borrowed["missing"] ?? -1,
            ] as [Int]
        }
        #expect(values == [1, 1, 3, 1, 3, -1, -1])
    }

    @Test func columnNames() async throws {
        let names = try await database.writer.read { db in
            let owned = try Row.fetchOne(db, sql: "SELECT id, name AS Label FROM t")!
            let borrowed = try Row.fetchCursor(db, sql: "SELECT id, name AS Label FROM t").next()!
            return [owned.columnNames, borrowed.columnNames, borrowed.copy().columnNames]
        }
        #expect(names == Array(repeating: ["id", "Label"], count: 3))
    }

    @Test func ownedRowsShareTheirFetchAndReadStrictly() async throws {
        let rows = try await database.writer.read { db in
            try Row.fetchAll(db, sql: "SELECT id, name, score FROM t ORDER BY id")
                .map { [$0.databaseValue(at: 0), $0.databaseValue(at: 1), $0.databaseValue(at: 2)] }
        }
        #expect(rows.count == 3)
        #expect(rows[2] == [.integer(3), .text("c"), .real(2.5)])
    }

    /// Every way a use ends leaves the statement reset (`sqlite3_stmt_busy` is 0).
    @Test func statementsAreResetWhenTheirUseEnds() async throws {
        let busy = try await database.writer.read { db in
            let sql = "SELECT id FROM t ORDER BY id"
            let statement = try db.cachedStatement(sql: sql)
            func isBusy() -> Bool { sqlite3_stmt_busy(statement.sqliteStatement) != 0 }
            var states: [Bool] = []

            // fetchOne on a multi-row result.
            _ = try Int.fetchOne(statement)
            states.append(isBusy())

            // A cursor run to the end.
            let cursor = try Row.fetchCursor(statement)
            while try cursor.next() != nil {}
            states.append(isBusy())

            // A cursor abandoned mid-way, then released.
            do {
                let partial = try Row.fetchCursor(statement)
                _ = try partial.next()
                states.append(isBusy()) // true: positioned on a row
            }
            states.append(isBusy())

            // fetchAll, then explicit reset twice (idempotent).
            _ = try Int.fetchAll(statement)
            statement.reset()
            statement.reset()
            states.append(isBusy())
            return states
        }
        #expect(busy == [false, false, true, false, false])
    }

    @Test func aStepErrorResetsTheStatementAndEndsTheCursor() async throws {
        let database = try TestDatabase(.memory) { db in
            db.add(function: DatabaseFunction("failOnTwo", argumentCount: 1) { values in
                if values[0] == .integer(2) { throw DatabaseError(message: "two") }
                return values[0]
            })
        }
        let outcome = try await database.writer.read { db in
            let statement = try db.cachedStatement(sql: "SELECT failOnTwo(value) FROM (SELECT 1 AS value UNION ALL SELECT 2 UNION ALL SELECT 3)")
            let cursor = try Row.fetchCursor(statement)
            var seen: [Int] = []
            var message: String?
            do {
                while let row = try cursor.next() { seen.append(row[0]) }
            } catch let error as DatabaseError {
                message = error.message
            }
            let afterError = try cursor.next() == nil
            return (seen, message, afterError, sqlite3_stmt_busy(statement.sqliteStatement) != 0)
        }
        #expect(outcome.0 == [1])
        #expect(outcome.1 == "two")
        #expect(outcome.2)
        #expect(outcome.3 == false)
    }

    @Test func cachedStatementsRebindEveryUse() async throws {
        let names = try await database.writer.read { db in
            let statement = try db.cachedStatement(sql: "SELECT name FROM t WHERE id = ?")
            return try [1, 3, 2].map { try String.fetchOne(statement, arguments: [$0])! }
                + (try String.fetchAll(statement, arguments: [3]))
        }
        #expect(names == ["a", "c", "b", "c"])
    }

    @Test func statementMetadata() async throws {
        let info = try await database.writer.read { db in
            let select = try db.makeStatement(sql: "SELECT id, name FROM t")
            let insert = try db.makeStatement(sql: "INSERT INTO t (name) VALUES (?)")
            return (select.columnCount, select.columnName(1), select.isReadonly, insert.isReadonly, insert.columnCount)
        }
        #expect(info.0 == 2)
        #expect(info.1 == "name")
        #expect(info.2)
        #expect(info.3 == false)
        #expect(info.4 == 0)
    }

    @Test func columnTypeWhilePositioned() async throws {
        let types = try await database.writer.read { db in
            let statement = try db.makeStatement(sql: "SELECT 1, 1.5, 'x', x'00', NULL")
            try statement.start(arguments: [])
            defer { statement.reset() }
            _ = try statement.step()
            return (0..<5).map { statement.columnType(Int32($0)) }
        }
        #expect(types == [SQLITE_INTEGER, SQLITE_FLOAT, SQLITE_TEXT, SQLITE_BLOB, SQLITE_NULL])
    }

    @Test func manualRowsDecodeStrictly() {
        let row = Row(columns: [("a", .integer(1)), ("b", .text("x"))])
        #expect(row["a"] as Int == 1)
        #expect(row["B"] as String == "x")
        #expect(row.count == 2)
    }
}
