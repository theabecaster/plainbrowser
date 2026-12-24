import Foundation
import PlainSQLite
import Synchronization
import Testing

/// The migrator writes GRDB's `grdb_migrations` format with GRDB's statements.
@Suite struct MigratorTests {
    var migrator: Migrator {
        var migrator = Migrator()
        migrator.registerMigration("v1") { db in try db.execute(sql: "CREATE TABLE parent (id INTEGER PRIMARY KEY)") }
        migrator.registerMigration("v2") { db in
            try db.execute(sql: "CREATE TABLE child (id INTEGER PRIMARY KEY, parentID INTEGER REFERENCES parent(id))")
        }
        return migrator
    }

    @Test(arguments: WriterKind.allCases)
    func migratesInOrderAndOnce(_ kind: WriterKind) async throws {
        let database = try TestDatabase(kind)
        try migrator.migrate(database.writer, upTo: "v1")
        let (afterV1, childAfterV1) = try database.writer.bootstrapRead { db in
            (try migrator.appliedMigrations(db), try db.tableExists("child"))
        }
        #expect(afterV1 == ["v1"])
        #expect(childAfterV1 == false)
        try migrator.migrate(database.writer)
        try migrator.migrate(database.writer) // no-op
        let rows = try await database.writer.read { db in
            try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
        }
        #expect(rows == ["v1", "v2"])
    }

    @Test func emptyDatabaseHasNoAppliedMigrations() throws {
        let database = try TestDatabase(.memory)
        #expect(try database.writer.bootstrapRead { db in try migrator.appliedMigrations(db) } == [])
    }

    @Test func readsIdentifiersItDoesNotKnow() throws {
        let database = try TestDatabase(.memory)
        try database.writer.bootstrapWrite { db in
            try db.execute(sql: "CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY)")
            try db.execute(sql: "INSERT INTO grdb_migrations VALUES ('v1'), ('future')")
        }
        let (known, all) = try database.writer.bootstrapRead { db in
            (try migrator.appliedMigrations(db), try migrator.appliedIdentifiers(db))
        }
        #expect(known == ["v1"])
        #expect(all == ["v1", "future"])
    }

    /// GRDB 7.12's exact statement sequence for one migration, foreign keys on (the default).
    @Test func statementSequenceMatchesGRDB() throws {
        let database = try TestDatabase(.memory)
        let statements = Mutex<[String]>([])
        try database.writer.bootstrapWrite { db in
            db.trace { event in statements.withLock { $0.append(event.expandedSQL) } }
            try migrator.migrate(db, upTo: "v1")
            db.trace(nil)
        }
        #expect(statements.withLock { $0 } == [
            "CREATE TABLE IF NOT EXISTS grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY)",
            "SELECT identifier FROM grdb_migrations",
            "SELECT identifier FROM grdb_migrations",
            "PRAGMA foreign_keys",
            "PRAGMA foreign_keys = OFF",
            "BEGIN IMMEDIATE TRANSACTION",
            "CREATE TABLE parent (id INTEGER PRIMARY KEY)",
            "INSERT INTO grdb_migrations (identifier) VALUES ('v1')",
            "PRAGMA foreign_key_check",
            "COMMIT TRANSACTION",
            "PRAGMA foreign_keys = ON",
        ])
    }

    @Test func withoutForeignKeysTheChecksAreSkipped() throws {
        let database = try TestDatabase(.memory)
        let statements = Mutex<[String]>([])
        try database.writer.bootstrapWrite { db in
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            db.trace { event in statements.withLock { $0.append(event.expandedSQL) } }
            try migrator.migrate(db, upTo: "v1")
            db.trace(nil)
        }
        #expect(Array(statements.withLock { $0 }.dropFirst(3)) == [
            "PRAGMA foreign_keys",
            "BEGIN IMMEDIATE TRANSACTION",
            "CREATE TABLE parent (id INTEGER PRIMARY KEY)",
            "INSERT INTO grdb_migrations (identifier) VALUES ('v1')",
            "COMMIT TRANSACTION",
        ])
    }

    @Test func aForeignKeyViolationRollsBackTheMigration() throws {
        var migrator = migrator
        migrator.registerMigration("v3.orphan") { db in
            try db.execute(sql: "CREATE TABLE marker (x)")
            try db.execute(sql: "INSERT INTO child (id, parentID) VALUES (1, 99)")
        }
        let database = try TestDatabase(.memory)
        #expect {
            try migrator.migrate(database.writer)
        } throws: { error in
            ((error as? DatabaseError)?.message ?? "").hasPrefix("FOREIGN KEY constraint violation - from child to parent")
        }
        let (applied, marker, foreignKeys) = try database.writer.bootstrapRead { db in
            (try migrator.appliedMigrations(db), try db.tableExists("marker"), try Bool.fetchOne(db, sql: "PRAGMA foreign_keys"))
        }
        #expect(applied == ["v1", "v2"])
        #expect(marker == false)
        #expect(foreignKeys == true)
    }

    @Test func aFailingBodyRollsBack() throws {
        var migrator = Migrator()
        migrator.registerMigration("bad") { db in
            try db.execute(sql: "CREATE TABLE half (x)")
            throw DatabaseError(message: "nope")
        }
        let database = try TestDatabase(.memory)
        #expect(throws: DatabaseError.self) { try migrator.migrate(database.writer) }
        let half = try database.writer.bootstrapRead { db in try db.tableExists("half") }
        #expect(half == false)
        #expect(migrator.identifiers == ["bad"])
    }
}
