import Foundation
import PlainSQLite
@testable import Storage
import Testing

/// Each record's `RecordTable` against the migrated schema (docs/research/own-sqlite-design.md,
/// section 6, "Guards"): its columns exist, its key is the table's, and its UPDATE's SET list is
/// the table's physical order (`PRAGMA table_xinfo`) minus the key, as GRDB wrote it.
@Suite struct RecordTableTests {
    static let tables: [RecordTable] = [
        HistoryVisit.table, HistoryPlace.table, Favorite.table, ReadingListItem.table, ClosedTabRecord.table,
        TabRecord.table, ProfileRecord.table, TabWindowRecord.table, Favicon.table, DownloadEntry.table,
    ]

    private struct ColumnInfo: Sendable {
        var name: String
        var primaryKeyOrder: Int
    }

    private func columns(of table: String, in database: AppDatabase) async throws -> [ColumnInfo] {
        try await database.writer.read { db in
            try Row.fetchAll(db, sql: "SELECT name, pk FROM pragma_table_xinfo(?) ORDER BY cid", arguments: [table]).map {
                ColumnInfo(name: $0["name"], primaryKeyOrder: $0["pk"])
            }
        }
    }

    @Test(arguments: tables.map(\.name))
    func matchesTheMigratedSchema(table name: String) async throws {
        let table = try #require(Self.tables.first { $0.name == name })
        let database = try AppDatabase.inMemory()
        let physical = try await columns(of: table.name, in: database)
        #expect(!physical.isEmpty)
        let names = Set(physical.map(\.name))
        #expect(Set(table.columns).isSubset(of: names), "\(name): unknown columns \(Set(table.columns).subtracting(names))")
        let key = physical.filter { $0.primaryKeyOrder > 0 }.sorted { $0.primaryKeyOrder < $1.primaryKeyOrder }.map(\.name)
        #expect(table.primaryKey == key)
        let recordColumns = Set(table.columns).subtracting(table.primaryKey)
        #expect(table.updateColumns == physical.map(\.name).filter(recordColumns.contains))
    }

    /// The address bar's ordered index keeps `searchOrder` on the place row; the record never
    /// writes it, so an update or insert leaves it to the index's own writes.
    @Test func historyPlaceNeverWritesSearchOrder() async throws {
        let database = try AppDatabase.inMemory()
        let physical = try await columns(of: HistoryPlace.table.name, in: database).map(\.name)
        #expect(physical.contains("searchOrder"))
        #expect(!HistoryPlace.table.columns.contains("searchOrder"))
    }

    /// The SQL each record writes with, as GRDB 7.12 generated it (design, "SQL shapes").
    @Test func generatedSQL() {
        #expect(Favicon.table.upsertSQL == """
            INSERT INTO "favicon" ("host", "data", "updatedAt") VALUES (?,?,?) \
            ON CONFLICT DO UPDATE SET "data" = "excluded"."data", "updatedAt" = "excluded"."updatedAt"
            """)
        #expect(HistoryPlace.table.updateSQL == """
            UPDATE "historyPlace" SET "url"=?, "address"=?, "title"=?, "visitCount"=?, "lastVisitedAt"=?, "frecency"=? \
            WHERE "id"=?
            """)
        #expect(Favorite.table.insertSQL == #"INSERT INTO "favorite" ("id", "url", "title", "position") VALUES (?,?,?,?)"#)
        #expect(DownloadEntry.table.deleteByKeySQL == #"DELETE FROM "downloadEntry" WHERE "id" = ?"#)
    }
}
