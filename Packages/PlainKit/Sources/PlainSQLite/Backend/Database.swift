// BACKEND CONTRACT (design section 1, "The frozen backend contract"). Step 1 implements it over
// GRDB; step 2 (lane K) reimplements it over the SQLite C API with the same declarations. A change
// to any `package` declaration in Backend/ is its own commit, with both backends and
// PlainSQLiteTests updated.

import Foundation
import GRDB
import SQLite3

/// One connection, inside one operation. Not `Sendable`: it reaches closures only as a parameter
/// and never escapes them.
///
/// Step 1: a wrapper over the `GRDB.Database` GRDB hands the closure, created per closure call.
package final class Database {
    /// The GRDB connection this wrapper forwards to. Exposed across modules only by GRDBBridge.swift.
    unowned let grdbDatabase: GRDB.Database

    init(grdb: GRDB.Database) {
        grdbDatabase = grdb
    }

    /// Runs every statement in `sql`, in order. Each statement takes the positional values it uses
    /// (`extractBindings(…, allowingRemainingValues: true)`) and reports them to `BindingTap`;
    /// positional values left after the last statement throw "wrong number of statement arguments".
    /// A comment-only tail is skipped.
    package func execute(sql: String, arguments: StatementArguments = []) throws {
        try mapGRDBErrors {
            var arguments = arguments
            let initialCount = arguments.values.count
            let statements = try grdbDatabase.allStatements(sql: sql)
            while let grdbStatement = try statements.next() {
                try Statement(grdb: grdbStatement).execute(resolving: &arguments, allowingRemainingValues: true)
            }
            if !arguments.values.isEmpty {
                throw DatabaseError(resultCode: SQLITE_MISUSE, message: "wrong number of statement arguments: \(initialCount)")
            }
        }
    }

    /// Prepares exactly one statement; throws `SQLITE_MISUSE` "Multiple statements found…" when
    /// the tail holds more than whitespace and comments. Not cached.
    package func makeStatement(sql: String) throws -> Statement {
        try mapGRDBErrors { Statement(grdb: try grdbDatabase.makeStatement(sql: sql)) }
    }

    /// A statement from the connection's cache, keyed by exact SQL text. Its metadata (trimmed
    /// SQL, parameter names) is computed once per prepared statement.
    ///
    /// Step 1: GRDB owns the prepared statement cache. The connection keeps the metadata of each
    /// GRDB statement (`GRDBConnectionCache`) with a weak link to it, and reuses the metadata only
    /// while GRDB returns that same statement, so GRDB's cache clears (`releaseMemory`, schema
    /// changes, close) invalidate it. The cache never retains a GRDB statement: one left
    /// unfinalized would make `sqlite3_close` fail with `SQLITE_BUSY`.
    package func cachedStatement(sql: String) throws -> Statement {
        try mapGRDBErrors {
            let grdbStatement = try grdbDatabase.cachedStatement(sql: sql)
            let cache = GRDBConnectionCache.of(grdbDatabase)
            if let entry = cache.statements[sql], entry.statement === grdbStatement {
                return Statement(grdb: grdbStatement, sql: entry.sql, parameterNames: entry.parameterNames)
            }
            let statement = Statement(grdb: grdbStatement)
            cache.statements[sql] = .init(statement: grdbStatement, sql: statement.sql, parameterNames: statement.parameterNames)
            return statement
        }
    }

    /// The cache for PlainSQLite's own SQL: records, migrator, schema queries. Step 1 shares GRDB's
    /// public cache (GRDB's internal one is not public); step 2 keeps a separate one.
    package func internalCachedStatement(sql: String) throws -> Statement {
        try cachedStatement(sql: sql)
    }

    /// `sqlite3_changes`: rows changed by the last INSERT, UPDATE or DELETE.
    package var changesCount: Int { grdbDatabase.changesCount }
    /// `sqlite3_total_changes`.
    package var totalChangesCount: Int { grdbDatabase.totalChangesCount }
    /// `sqlite3_last_insert_rowid`.
    package var lastInsertedRowID: Int64 { grdbDatabase.lastInsertedRowID }
    /// Not in autocommit mode.
    package var isInsideTransaction: Bool { grdbDatabase.isInsideTransaction }

    /// Whether a table named `name` exists in any schema (main, temp, attached), case-insensitively.
    /// Views and `sqlite_master` do not count: GRDB 7.12's `tableExists` (type `table` only).
    package func tableExists(_ name: String) throws -> Bool {
        try mapGRDBErrors { try grdbDatabase.tableExists(name) }
    }

    /// Runs `onCommit` after the next transaction commits, or `onRollback` after it rolls back, on
    /// the connection that ran it. An empty explicit `COMMIT` counts as a commit. The callbacks run
    /// with cancellation suppressed (SQL inside them never throws `CancellationError`), and receive
    /// the delivering connection's `Database` as a parameter: they never capture one.
    package func afterNextTransaction(
        onCommit: @escaping @Sendable (Database) -> Void,
        onRollback: @escaping @Sendable (Database) -> Void = { _ in }
    ) {
        grdbDatabase.afterNextTransaction(
            onCommit: { grdb in onCommit(Database(grdb: grdb)) },
            onRollback: { grdb in onRollback(Database(grdb: grdb)) }
        )
    }

    /// Registers a function on this connection.
    package func add(function: DatabaseFunction) {
        grdbDatabase.add(function: function.grdbFunction)
    }

    /// `sqlite3_wal_checkpoint_v2` on main.
    package func checkpoint(_ mode: CheckpointMode) throws {
        try mapGRDBErrors {
            let kind: GRDB.Database.CheckpointMode = switch mode {
            case .passive: .passive
            case .full: .full
            case .restart: .restart
            case .truncate: .truncate
            }
            _ = try grdbDatabase.checkpoint(kind)
        }
    }

    /// The connection's `sqlite3 *` handle, valid only inside the closure that received this
    /// `Database`. For the step 0 harness only (a raw `sqlite3_trace_v2` and exact cell reads):
    /// production code never touches it. The handle must not be closed, and a trace installed on it
    /// must be removed before the operation ends.
    package var sqliteConnection: OpaquePointer { grdbDatabase.sqliteConnection! }

    /// Reports every statement this connection runs, until called with nil. Tests only.
    package func trace(_ body: (@Sendable (TraceEvent) -> Void)?) {
        guard let body else {
            grdbDatabase.trace(options: [], nil)
            return
        }
        grdbDatabase.trace(options: .statement) { event in
            if case .statement(let statement) = event {
                body(TraceEvent(sql: statement.sql, expandedSQL: statement.expandedSQL))
            }
        }
    }
}

@available(*, unavailable)
extension Database: Sendable {}
