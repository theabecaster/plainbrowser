import BrowserCore
import Foundation
import GRDB
import PlainSQLite
@testable import Storage
import Testing

/// The schema as `sqlite_master` holds it, and the migrations GRDB recorded.
struct SchemaSnapshot: Codable, Equatable {
    /// `type`, `name`, `tbl_name`, `sql`, sorted by type then name (rowid order is creation order,
    /// which a rebuilt object changes without changing the schema).
    var objects: [[String?]]
    var migrations: [String]

    static func read(_ db: PlainSQLite.Database) throws -> SchemaSnapshot {
        let objects = try PlainSQLite.Row.fetchAll(db, sql: "SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY type, name")
            .map { row in (0 ..< 4).map { row[$0] as String? } }
        let migrations = try db.tableExists("grdb_migrations")
            ? String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid") : []
        return SchemaSnapshot(objects: objects, migrations: migrations)
    }
}

/// FTS5's own consistency check, with `rank = 1` so external content is compared too
/// (`SearchIndexTests`), for every full-text index the schema holds.
enum FTSIntegrity {
    static let indexes = ["historySearch", "historyRanked", "historyLead", "tabSearch", "readingListSearch"]

    static func check(_ db: PlainSQLite.Database, except skipped: Set<String> = []) throws -> [String] {
        var checked: [String] = []
        for index in indexes where !skipped.contains(index) {
            guard try db.tableExists(index) else { continue }
            try db.execute(sql: "INSERT INTO \(index)(\(index), rank) VALUES ('integrity-check', 1)")
            checked.append(index)
        }
        return checked
    }
}

@Suite struct SchemaGoldenTests {
    @Test func freshSchemaMatchesTheGolden() async throws {
        let database = try AppDatabase.inMemory()
        let schema = try await database.writer.read { try SchemaSnapshot.read($0) }
        #expect(schema.migrations == AppDatabase.grdbMigrator.migrations)
        try Goldens.check(schema, "schema.json")
    }

    /// Every index passes its integrity check on a database written through every trigger table.
    @Test func everyIndexIsConsistentAfterWrites() async throws {
        let database = try AppDatabase.inMemory()
        try await FixtureContent.write(into: database)
        let checked = try await database.writer.write { db in try FTSIntegrity.check(db) }
        #expect(checked == ["historyRanked", "historyLead", "tabSearch", "readingListSearch"])
    }
}
