// BACKEND CONTRACT: a change to any `package` declaration in Backend/ is its own commit, with
// PlainSQLiteTests updated.

import Foundation
import SQLite3

/// One connection, inside one operation. Not `Sendable`: it reaches closures only as a parameter
/// and never escapes them. In debug builds any use outside an operation traps.
package final class Database {
    unowned(unsafe) let native: NativeConnection
    var isLive = false

    init(native: NativeConnection) {
        self.native = native
    }

    /// Runs every statement in `sql`, in order. Each statement takes the positional values it uses;
    /// values left after the last one throw "wrong number of statement arguments". A comment-only
    /// tail is skipped.
    package func execute(sql: String, arguments: StatementArguments = []) throws {
        try native.execute(sql: sql, arguments: arguments, tapping: true)
    }

    /// Prepares exactly one statement; throws `SQLITE_MISUSE` "Multiple statements found…" when
    /// the tail holds more than whitespace and comments. Not cached.
    package func makeStatement(sql: String) throws -> Statement {
        try native.makeStatement(sql, persistent: false)
    }

    /// A statement from the connection's cache, keyed by exact SQL text. SQLite re-prepares it
    /// after a schema change.
    package func cachedStatement(sql: String) throws -> Statement {
        try native.cachedStatement(sql)
    }

    /// The cache for PlainSQLite's own SQL (records, migrator, schema queries), apart from the
    /// application's.
    package func internalCachedStatement(sql: String) throws -> Statement {
        try native.internalCachedStatement(sql)
    }

    package var changesCount: Int {
        Int(sqlite3_changes(native.handle))
    }

    package var totalChangesCount: Int {
        Int(sqlite3_total_changes(native.handle))
    }

    package var lastInsertedRowID: Int64 {
        sqlite3_last_insert_rowid(native.handle)
    }

    package var isInsideTransaction: Bool {
        native.isInsideTransaction
    }

    /// Whether a table named `name` exists in any schema (main, temp, attached), case-insensitively.
    /// Views and `sqlite_master` do not count.
    package func tableExists(_ name: String) throws -> Bool {
        try native.tableExists(name)
    }

    /// Runs `onCommit` after the next transaction commits, or `onRollback` after it rolls back, on
    /// the connection that ran it. An empty explicit `COMMIT` counts as a commit. The callbacks run
    /// with cancellation suppressed, and must use the `Database` they receive, never a captured
    /// one.
    package func afterNextTransaction(
        onCommit: @escaping @Sendable (Database) -> Void,
        onRollback: @escaping @Sendable (Database) -> Void = { _ in }
    ) {
        native.afterNextTransaction(onCommit: onCommit, onRollback: onRollback)
    }

    package func add(function: DatabaseFunction) {
        native.add(function: function)
    }

    package func checkpoint(_ mode: CheckpointMode) throws {
        try native.checkpoint(mode)
    }

    /// The connection's `sqlite3 *` handle, valid only inside the closure that received this
    /// `Database`. For tests only: never close the handle, and remove a trace installed on it
    /// before the operation ends.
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
