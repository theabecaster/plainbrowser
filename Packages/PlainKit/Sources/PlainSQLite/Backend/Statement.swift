// BACKEND CONTRACT (design section 1). See Database.swift for the change rule.

import Foundation
import GRDB
import SQLite3

/// One prepared statement. Not `Sendable`.
///
/// **Stepping contract** (RowCursor, Fetching and Records use it; call sites do not):
/// - `start(arguments:)` resets, then binds with `extractBindings(…, allowingRemainingValues: false)`
///   and reports the bindings to `BindingTap`.
/// - `step()` returns true when positioned on a row, false when done; when done, or when it
///   throws, the statement is reset.
/// - `reset()` is idempotent and ends any iteration.
/// - `rowGeneration` changes on every `step()` and `reset()`, so a borrowed `Row` can tell it is
///   stale.
/// - Column access (`sqliteStatement` with `sqlite3_column_*`, `columnType`) is valid only while
///   positioned on a row.
///
/// Step 1: wraps a `GRDB.Statement`. Iteration runs through a `GRDB.RowCursor`, so GRDB keeps its
/// cancellation checks and observation bookkeeping on every step; decoding is PlainSQLite's.
package final class Statement {
    /// `sqlite3_sql`, trimmed of whitespace, newlines and `;` at both ends (GRDB 7.12's
    /// `Statement.sql`). In a multi-statement `execute`, each statement's own text.
    package let sql: String
    let grdbStatement: GRDB.Statement
    private var cursor: GRDB.RowCursor?
    package private(set) var rowGeneration: UInt32 = 0
    private(set) lazy var parameterNames: [String?] = StatementArguments.parameterNames(of: grdbStatement.sqliteStatement)

    init(grdb: GRDB.Statement) {
        grdbStatement = grdb
        sql = grdb.sql
    }

    /// A wrapper with metadata computed earlier for the same GRDB statement.
    init(grdb: GRDB.Statement, sql: String, parameterNames: [String?]) {
        grdbStatement = grdb
        self.sql = sql
        self.parameterNames = parameterNames
    }

    package var columnCount: Int32 { sqlite3_column_count(grdbStatement.sqliteStatement) }

    package func columnName(_ index: Int32) -> String {
        String(cString: sqlite3_column_name(grdbStatement.sqliteStatement, index))
    }

    /// `sqlite3_stmt_readonly`.
    package var isReadonly: Bool { sqlite3_stmt_readonly(grdbStatement.sqliteStatement) != 0 }

    /// Resets, binds `arguments` (all of them must be used) and runs the statement to completion.
    package func execute(arguments: StatementArguments = []) throws {
        var arguments = arguments
        try mapGRDBErrors { try execute(resolving: &arguments, allowingRemainingValues: false) }
    }

    /// The shared path of `execute(arguments:)` and the multi-statement `Database.execute`.
    func execute(resolving arguments: inout StatementArguments, allowingRemainingValues: Bool) throws {
        reset()
        let bindings = try arguments.extractBindings(
            forParameterNames: parameterNames, sql: sql, allowingRemainingValues: allowingRemainingValues
        )
        BindingTap.record(sql: sql, values: bindings, statement: grdbStatement.sqliteStatement)
        try grdbStatement.execute(arguments: GRDB.StatementArguments(bindings.map(\.grdbValue)))
    }

    // MARK: Stepping

    package func start(arguments: StatementArguments) throws {
        reset()
        var arguments = arguments
        let bindings = try arguments.extractBindings(
            forParameterNames: parameterNames, sql: sql, allowingRemainingValues: false
        )
        BindingTap.record(sql: sql, values: bindings, statement: grdbStatement.sqliteStatement)
        cursor = try mapGRDBErrors {
            try GRDB.Row.fetchCursor(grdbStatement, arguments: GRDB.StatementArguments(bindings.map(\.grdbValue)))
        }
    }

    package func step() throws -> Bool {
        rowGeneration &+= 1
        guard let cursor else { return false }
        do {
            if try cursor.next() != nil { return true }
            self.cursor = nil // GRDB's RowCursor.deinit resets the statement
            return false
        } catch {
            self.cursor = nil
            throw DatabaseError.mapping(error)
        }
    }

    package func reset() {
        rowGeneration &+= 1
        if cursor != nil {
            cursor = nil
        } else {
            sqlite3_reset(grdbStatement.sqliteStatement)
        }
    }

    // MARK: Column access (positioned on a row)

    /// The raw `sqlite3_stmt *`, for the frontend's fast-path decoders.
    package var sqliteStatement: OpaquePointer { grdbStatement.sqliteStatement }

    /// `sqlite3_column_type`: `SQLITE_INTEGER`, `SQLITE_FLOAT`, `SQLITE_TEXT`, `SQLITE_BLOB` or
    /// `SQLITE_NULL`.
    package func columnType(_ index: Int32) -> Int32 {
        sqlite3_column_type(grdbStatement.sqliteStatement, index)
    }
}

@available(*, unavailable)
extension Statement: Sendable {}
