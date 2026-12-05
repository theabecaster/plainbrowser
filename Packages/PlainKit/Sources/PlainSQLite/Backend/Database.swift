// BACKEND CONTRACT (design section 1, "The frozen backend contract"), implemented over the SQLite
// C API. A change to any `package` declaration in Backend/ is its own commit, with PlainSQLiteTests
// updated.

import Foundation
import SQLite3

/// One connection, inside one operation. Not `Sendable`: it reaches closures only as a parameter
/// and never escapes them.
///
/// One per connection, owned by it; in debug builds any use outside an operation traps.
package final class Database {
    /// The connection that owns this object.
    unowned(unsafe) let native: NativeConnection
    /// True only while an operation (or connection setup) runs.
    var isLive = false

    init(native: NativeConnection) {
        self.native = native
    }

    /// Runs every statement in `sql`, in order. Each statement takes the positional values it uses
    /// (`extractBindings(…, allowingRemainingValues: true)`) and reports them to `BindingTap`;
    /// positional values left after the last statement throw "wrong number of statement arguments".
    /// A comment-only tail is skipped.
    package func execute(sql: String, arguments: StatementArguments = []) throws {
        try native.execute(sql: sql, arguments: arguments, tapping: true)
    }

    /// Prepares exactly one statement; throws `SQLITE_MISUSE` "Multiple statements found…" when
    /// the tail holds more than whitespace and comments. Not cached.
    package func makeStatement(sql: String) throws -> Statement {
        try native.makeStatement(sql, persistent: false)
    }

    /// A statement from the connection's cache, keyed by exact SQL text. Its metadata (trimmed
    /// SQL, parameter names) is computed once per prepared statement.
    ///
    /// The connection's cache holds the `Statement` itself, prepared with
    /// `SQLITE_PREPARE_PERSISTENT`; SQLite re-prepares it after a schema change.
    package func cachedStatement(sql: String) throws -> Statement {
        try native.cachedStatement(sql)
    }

    /// The cache for PlainSQLite's own SQL: records, migrator, schema queries. Kept apart from
    /// the application's cache.
    package func internalCachedStatement(sql: String) throws -> Statement {
        try native.internalCachedStatement(sql)
    }

    /// `sqlite3_changes`: rows changed by the last INSERT, UPDATE or DELETE.
    package var changesCount: Int {
        Int(sqlite3_changes(native.handle))
    }

    /// `sqlite3_total_changes`.
    package var totalChangesCount: Int {
        Int(sqlite3_total_changes(native.handle))
    }

    /// `sqlite3_last_insert_rowid`.
    package var lastInsertedRowID: Int64 {
        sqlite3_last_insert_rowid(native.handle)
    }

    /// Not in autocommit mode.
    package var isInsideTransaction: Bool {
        native.isInsideTransaction
    }

    /// Whether a table named `name` exists in any schema (main, temp, attached), case-insensitively.
    /// Views and `sqlite_master` do not count: GRDB 7.12's `tableExists` (type `table` only).
    package func tableExists(_ name: String) throws -> Bool {
        try native.tableExists(name)
    }

    /// Runs `onCommit` after the next transaction commits, or `onRollback` after it rolls back, on
    /// the connection that ran it. An empty explicit `COMMIT` counts as a commit. The callbacks run
    /// with cancellation suppressed (SQL inside them never throws `CancellationError`), and receive
    /// the delivering connection's `Database` as a parameter: they never capture one.
    package func afterNextTransaction(
        onCommit: @escaping @Sendable (Database) -> Void,
        onRollback: @escaping @Sendable (Database) -> Void = { _ in }
    ) {
        native.afterNextTransaction(onCommit: onCommit, onRollback: onRollback)
    }

    /// Registers a function on this connection.
    package func add(function: DatabaseFunction) {
        native.add(function: function)
    }

    /// `sqlite3_wal_checkpoint_v2` on main.
    package func checkpoint(_ mode: CheckpointMode) throws {
        try native.checkpoint(mode)
    }

    /// The connection's `sqlite3 *` handle, valid only inside the closure that received this
    /// `Database`. For the step 0 harness only (a raw `sqlite3_trace_v2` and exact cell reads):
    /// production code never touches it. The handle must not be closed, and a trace installed on it
    /// must be removed before the operation ends.
    package var sqliteConnection: OpaquePointer {
        native.handle
    }

    /// Reports every statement this connection runs, until called with nil. Tests only.
    package func trace(_ body: (@Sendable (TraceEvent) -> Void)?) {
        native.trace(body)
    }
}

@available(*, unavailable)
extension Database: Sendable {}
