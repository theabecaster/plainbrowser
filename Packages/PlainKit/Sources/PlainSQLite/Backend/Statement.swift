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
///
/// Step 2: owns its `sqlite3_stmt` (finalized on deinit). The first step after a reset runs the
/// connection's checks (cancellation, aborted transaction) and tracks the statement as active;
/// completion runs the epilogue (schema cache, post-commit delivery).
package final class Statement {
    /// `sqlite3_sql`, trimmed of whitespace, newlines and `;` at both ends (GRDB 7.12's
    /// `Statement.sql`). In a multi-statement `execute`, each statement's own text.
    package let sql: String
    /// The `sqlite3_stmt *`, on both backends.
    let handle: OpaquePointer
    // Single owner (the connection's queue), so the per-step state skips dynamic exclusivity
    // checks: they were a measurable share of a 10k-row decode.
    @exclusivity(unchecked) package private(set) var rowGeneration: UInt32 = 0
    private(set) lazy var parameterNames: [String?] = StatementArguments.parameterNames(of: handle)

    // Step 1
    let grdbStatement: GRDB.Statement?
    private var cursor: GRDB.RowCursor?

    // Step 2
    /// Unmanaged, not `unowned(unsafe)`: loading an unowned reference retains it, and `step()`
    /// paid a retain and a release on every row. The connection owns its statements.
    let nativeConnection: Unmanaged<SQLiteConnection>?
    var connection: SQLiteConnection? { nativeConnection?.takeUnretainedValue() }
    let metadata: StatementMetadata
    /// Stepped since its last reset (tracked by the connection).
    @exclusivity(unchecked) var isActive = false
    /// Whether the connection was inside a transaction at the first step.
    @exclusivity(unchecked) var wasInTransaction = false

    init(grdb: GRDB.Statement) {
        grdbStatement = grdb
        handle = grdb.sqliteStatement
        sql = grdb.sql
        nativeConnection = nil
        metadata = StatementMetadata()
    }

    /// A wrapper with metadata computed earlier for the same GRDB statement.
    init(grdb: GRDB.Statement, sql: String, parameterNames: [String?]) {
        grdbStatement = grdb
        handle = grdb.sqliteStatement
        self.sql = sql
        nativeConnection = nil
        metadata = StatementMetadata()
        self.parameterNames = parameterNames
    }

    init(native connection: SQLiteConnection, handle: OpaquePointer, metadata: StatementMetadata) {
        grdbStatement = nil
        self.handle = handle
        nativeConnection = .passUnretained(connection)
        self.metadata = metadata
        sql = String(cString: sqlite3_sql(handle)).trimmedSQLStatement
    }

    deinit {
        if nativeConnection != nil { sqlite3_finalize(handle) }
    }

    package var columnCount: Int32 { sqlite3_column_count(handle) }

    package func columnName(_ index: Int32) -> String {
        String(cString: sqlite3_column_name(handle, index))
    }

    /// `sqlite3_stmt_readonly`.
    package var isReadonly: Bool { sqlite3_stmt_readonly(handle) != 0 }

    /// Resets, binds `arguments` (all of them must be used) and runs the statement to completion.
    package func execute(arguments: StatementArguments = []) throws {
        var arguments = arguments
        if connection != nil {
            return try execute(resolving: &arguments, allowingRemainingValues: false, tapping: true)
        }
        try mapGRDBErrors { try execute(resolving: &arguments, allowingRemainingValues: false) }
    }

    /// The shared path of `execute(arguments:)` and the multi-statement `Database.execute`.
    func execute(resolving arguments: inout StatementArguments, allowingRemainingValues: Bool, tapping: Bool = true) throws {
        reset()
        let bindings = try arguments.extractBindings(
            forParameterNames: parameterNames, sql: sql, allowingRemainingValues: allowingRemainingValues
        )
        if tapping { BindingTap.record(sql: sql, values: bindings, statement: handle) }
        if let connection {
            try bind(bindings)
            while try nativeStep(connection) {}
            return
        }
        try grdbStatement!.execute(arguments: GRDB.StatementArguments(bindings.map(\.grdbValue)))
    }

    // MARK: Stepping

    package func start(arguments: StatementArguments) throws {
        reset()
        var arguments = arguments
        let bindings = try arguments.extractBindings(
            forParameterNames: parameterNames, sql: sql, allowingRemainingValues: false
        )
        BindingTap.record(sql: sql, values: bindings, statement: handle)
        if connection != nil { return try bind(bindings) }
        cursor = try mapGRDBErrors {
            try GRDB.Row.fetchCursor(grdbStatement!, arguments: GRDB.StatementArguments(bindings.map(\.grdbValue)))
        }
    }

    @inline(__always)
    package func step() throws -> Bool {
        rowGeneration &+= 1
        if let nativeConnection {
            return try nativeConnection._withUnsafeGuaranteedRef { try nativeStep($0) }
        }
        return try grdbStep()
    }

    @inline(never)
    private func grdbStep() throws -> Bool {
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
        if let connection {
            if isActive {
                sqlite3_reset(handle)
                connection.deactivate(self)
            }
            return
        }
        if cursor != nil {
            cursor = nil
        } else {
            sqlite3_reset(handle)
        }
    }

    // MARK: Step 2 internals

    /// One `sqlite3_step`, with the first-step checks and the completion epilogue. Done or failed,
    /// the statement is reset before the epilogue runs.
    @inline(__always)
    func nativeStep(_ connection: SQLiteConnection) throws -> Bool {
        if !isActive { try connection.statementWillStart(self) }
        let code = sqlite3_step(handle)
        if code == SQLITE_ROW { return true }
        if code == SQLITE_DONE {
            sqlite3_reset(handle)
            connection.deactivate(self)
            connection.statementDidFinish(self, .succeeded)
            return false
        }
        let error = connection.stepError(code, self)
        sqlite3_reset(handle)
        connection.deactivate(self)
        connection.statementDidFinish(self, error is CancellationError ? .cancelled : .failed)
        throw error
    }

    /// The operation ended: a borrowed row from before must not read this statement again.
    func invalidateRows() {
        rowGeneration &+= 1
    }

    /// Binds one value per parameter index, with SQLite copying text and blobs.
    private func bind(_ values: [DatabaseValue]) throws {
        var index: Int32 = 0
        for value in values {
            index += 1
            let code: Int32
            switch value {
            case .null:
                code = sqlite3_bind_null(handle, index)
            case .integer(let value):
                code = sqlite3_bind_int64(handle, index, value)
            case .real(let value):
                code = sqlite3_bind_double(handle, index, value)
            case .text(var value):
                code = value.withUTF8 { bytes in
                    guard let base = bytes.baseAddress, bytes.count > 0 else {
                        return sqlite3_bind_text(handle, index, "", 0, sqliteTransient)
                    }
                    return base.withMemoryRebound(to: CChar.self, capacity: bytes.count) {
                        sqlite3_bind_text(handle, index, $0, Int32(bytes.count), sqliteTransient)
                    }
                }
            case .blob(let data):
                // A zero-length blob, not NULL: a nil pointer would bind NULL, and `zeroblob(0)`
                // would expand differently from GRDB (`x''`).
                code = data.isEmpty
                    ? withUnsafeBytes(of: 0) { sqlite3_bind_blob(handle, index, $0.baseAddress, 0, sqliteTransient) }
                    : data.withUnsafeBytes { sqlite3_bind_blob(handle, index, $0.baseAddress, Int32($0.count), sqliteTransient) }
            }
            if code != SQLITE_OK {
                throw DatabaseError(resultCode: code, message: String(cString: sqlite3_errmsg(sqlite3_db_handle(handle))), sql: sql)
            }
        }
    }

    // MARK: Column access (positioned on a row)

    /// The raw `sqlite3_stmt *`, for the frontend's fast-path decoders.
    package var sqliteStatement: OpaquePointer { handle }

    /// `sqlite3_column_type`: `SQLITE_INTEGER`, `SQLITE_FLOAT`, `SQLITE_TEXT`, `SQLITE_BLOB` or
    /// `SQLITE_NULL`.
    package func columnType(_ index: Int32) -> Int32 {
        sqlite3_column_type(handle, index)
    }
}

@available(*, unavailable)
extension Statement: Sendable {}
