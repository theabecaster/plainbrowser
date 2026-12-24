// Follows GRDB.swift 7.12's `DatabaseMigrator` and `Migration` (`GRDB/Migration/`) statement for
// statement, for the default `foreignKeyChecks: .deferred` that every Plain migration uses. Adapted
// under the MIT license; the full notice is in StatementArguments.swift.

import SQLite3

/// Applies registered migrations in order and records them in GRDB's `grdb_migrations` table, so a
/// database migrated by GRDB is read as is and the reverse.
///
/// Each migration runs as GRDB runs it, with these statements when foreign keys are on:
/// `PRAGMA foreign_keys = OFF`, `BEGIN IMMEDIATE TRANSACTION`, the body,
/// `INSERT INTO grdb_migrations (identifier) VALUES (?)`, `PRAGMA foreign_key_check`,
/// `COMMIT TRANSACTION`, `PRAGMA foreign_keys = ON`. With foreign keys off, the two pragmas and the
/// check are skipped.
package struct Migrator: Sendable {
    private var migrations: [(identifier: String, body: @Sendable (Database) throws -> Void)] = []

    package init() {}

    /// The registered identifiers, in order.
    package var identifiers: [String] { migrations.map(\.identifier) }

    package mutating func registerMigration(_ identifier: String, _ body: @escaping @Sendable (Database) throws -> Void) {
        precondition(!migrations.contains { $0.identifier == identifier }, "already registered migration: \(String(reflecting: identifier))")
        migrations.append((identifier, body))
    }

    /// Applies every unapplied migration. Synchronous: it runs through `bootstrapWrite`, during
    /// construction only (design section 2, "Bootstrap").
    package func migrate(_ writer: any DatabaseWriter) throws {
        guard let last = migrations.last?.identifier else { return }
        try migrate(writer, upTo: last)
    }

    package func migrate(_ writer: any DatabaseWriter, upTo target: String) throws {
        try writer.bootstrapWrite { db in try migrate(db, upTo: target) }
    }

    /// Applies unapplied migrations up to `target` on a connection outside any transaction.
    package func migrate(_ db: Database, upTo target: String) throws {
        try db.execute(sql: "CREATE TABLE IF NOT EXISTS grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY)")
        let applied = try appliedMigrations(db) // only known identifiers
        if let targetIndex = migrations.firstIndex(where: { $0.identifier == target }),
           let lastApplied = applied.last,
           let lastAppliedIndex = migrations.firstIndex(where: { $0.identifier == lastApplied }),
           targetIndex < lastAppliedIndex
        {
            fatalError("database is already migrated beyond migration \(String(reflecting: target))")
        }
        let appliedIdentifiers = try self.appliedIdentifiers(db) // all identifiers, even unknown ones
        var foundTarget = false
        var pending: [(identifier: String, body: @Sendable (Database) throws -> Void)] = []
        for migration in migrations {
            if !appliedIdentifiers.contains(migration.identifier) { pending.append(migration) }
            if migration.identifier == target {
                foundTarget = true
                break
            }
        }
        precondition(foundTarget, "undefined migration: \(String(reflecting: target))")
        for migration in pending {
            try run(migration.identifier, migration.body, in: db)
        }
    }

    /// The registered identifiers already applied, in registration order.
    package func appliedMigrations(_ db: Database) throws -> [String] {
        let applied = try appliedIdentifiers(db)
        return migrations.map(\.identifier).filter { applied.contains($0) }
    }

    /// Every identifier in `grdb_migrations`, known or not; empty when the table does not exist.
    package func appliedIdentifiers(_ db: Database) throws -> Set<String> {
        do {
            return try String.fetchSet(db, sql: "SELECT identifier FROM grdb_migrations")
        } catch {
            if (try? !db.tableExists("grdb_migrations")) ?? false { return [] }
            throw error
        }
    }

    private func run(_ identifier: String, _ body: @Sendable (Database) throws -> Void, in db: Database) throws {
        guard try Bool.fetchOne(db, sql: "PRAGMA foreign_keys") ?? false else {
            // GRDB's immediate checks: foreign keys are off, so nothing to defer.
            try inImmediateTransaction(db) {
                try body(db)
                try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES (?)", arguments: [identifier])
            }
            return
        }
        // https://www.sqlite.org/lang_altertable.html#otheralter, steps 1, 2, 10, 11 and 12.
        try db.execute(sql: "PRAGMA foreign_keys = OFF")
        var firstError: (any Error)?
        do {
            try inImmediateTransaction(db) {
                try body(db)
                try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES (?)", arguments: [identifier])
                try checkForeignKeys(db)
            }
        } catch {
            firstError = error
        }
        do {
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        } catch {
            if firstError == nil { firstError = error }
        }
        if let firstError { throw firstError }
    }

    /// GRDB's `inTransaction(.immediate)`: commit, or roll back and rethrow the first error.
    private func inImmediateTransaction(_ db: Database, _ body: () throws -> Void) throws {
        try db.execute(sql: "BEGIN IMMEDIATE TRANSACTION")
        do {
            try body()
            if !db.isInsideTransaction {
                throw DatabaseError(resultCode: SQLITE_ABORT, message: "Transaction was aborted")
            }
            try db.execute(sql: "COMMIT TRANSACTION")
        } catch {
            if db.isInsideTransaction {
                try? db.execute(sql: "ROLLBACK TRANSACTION")
            }
            throw error
        }
    }

    /// Throws on the first row of `PRAGMA foreign_key_check`.
    private func checkForeignKeys(_ db: Database) throws {
        let violations = try Row.fetchCursor(db, sql: "PRAGMA foreign_key_check")
        guard let violation = try violations.next() else { return }
        let origin: String = violation[0]
        let destination: String = violation[2]
        let rowID: Int64? = violation[1]
        var message = "FOREIGN KEY constraint violation - from \(origin) to \(destination)"
        if let rowID { message += ", in rowid \(rowID)" }
        // SQLITE_CONSTRAINT_FOREIGNKEY is a C macro Swift does not import.
        throw DatabaseError(resultCode: SQLITE_CONSTRAINT | (3 << 8), message: message)
    }
}
