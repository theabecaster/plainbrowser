import BrowserCore
import Foundation
import GRDB
import PlainSQLite
@testable import Storage
import Testing

/// One migration's statements and the schema and rows after it.
struct MigrationCheckpoint: Codable, Equatable {
    var order: Int
    var identifier: String
    var statements: [CapturedStatement]
    var schema: SchemaSnapshot
    /// Tables whose rows the migration changed (data moves: v2's loop, v9's defaults, v11's move,
    /// v12's ordering), in the exact cell encoding.
    var dumps: [String: TableDump]
}

/// Each migration, in registration order (not sorted: `v16.siteHiddenItems`, `v16.trackerBlock`,
/// `v16.historyImport`, `v16.sync`), on a database seeded with each era's own rows, so dropped
/// objects, v2's data loop, v12's size-dependent branch and FTS rebuilds are compared, not only
/// the final schema.
@Suite struct MigrationCheckpointTests {
    /// Raw rows written right after a migration, in that era's columns.
    static let seeds: [String: [String]] = [
        "v1.history": [
            "INSERT INTO historyVisit (url, title, visitedAt) VALUES ('https://www.a.example/', 'Alpha', '2024-03-01 00:00:00.000')",
            "INSERT INTO historyVisit (url, title, visitedAt) VALUES ('https://www.a.example/', NULL, '2024-03-01 00:01:00.123')",
            "INSERT INTO historyVisit (url, title, visitedAt) VALUES ('https://b.example/caf%C3%A9', 'Café', '2024-03-02 00:00:00.000')",
            "INSERT INTO historyVisit (url, title, visitedAt) VALUES ('not a url', 'Bad', '2024-03-03 00:00:00.000')",
        ],
        "v2.tabs": [
            "INSERT INTO tab (id, url, title, position, lastActiveAt) VALUES ('00000000-0000-4000-8000-000000000001', 'https://t.example/', 'Tab', 0, '2024-03-01 00:00:00.000')",
        ],
        "v7.darkPagesOff": ["INSERT INTO darkPagesOff (site) VALUES ('dark.example')"],
    ]

    @Test func everyMigrationMatchesItsCheckpoint() throws {
        let migrator = AppDatabase.grdbMigrator
        let queue = try DatabaseQueue(configuration: HarnessBackend.configuration())
        let recorder = try SQLRecorder(grdb: queue)
        defer { try? recorder.detach() }
        var last = try queue.read { try TableDumper.dump($0.plain) }
        var seen: [String] = []
        for (order, identifier) in migrator.migrations.enumerated() {
            _ = recorder.take()
            try migrator.migrate(queue, upTo: identifier)
            let statements = recorder.take()
            let (schema, dumps) = try recorder.whileMuted {
                try queue.read { db in (try SchemaSnapshot.read(db.plain), try TableDumper.dump(db.plain)) }
            }
            var changed: [String: TableDump] = [:]
            for (table, dump) in dumps where last[table] != dump && table != "grdb_migrations" { changed[table] = dump }
            let normalizer = Normalizer(window: Date.distantPast ... Date.distantPast)
            let checkpoint = MigrationCheckpoint(
                order: order, identifier: identifier,
                statements: SQLRecorder.captured(statements, normalizer: normalizer, ordered: true),
                schema: schema, dumps: changed.mapValues { TableDumper.normalized($0, normalizer) })
            try Goldens.check(checkpoint, "migrations/\(String(format: "%02d", order))-\(identifier).json")
            try recorder.whileMuted {
                try queue.write { db in for sql in Self.seeds[identifier] ?? [] { try db.execute(sql: sql) } }
            }
            last = try recorder.whileMuted { try queue.read { try TableDumper.dump($0.plain) } }
            seen.append(identifier)
        }
        #expect(seen == migrator.migrations && seen.count == 25)
        #expect(Array(seen.suffix(4)) == ["v16.siteHiddenItems", "v16.trackerBlock", "v16.historyImport", "v16.sync"])
        // The data the seeds put in moved as each era's migration says.
        let (places, appearance, checked) = try queue.write { db in
            (try Int.fetchOne(db, sql: "SELECT count(*) FROM historyPlace"),
             try String.fetchOne(db, sql: "SELECT appearance FROM sitePageAppearance WHERE site = 'dark.example'"),
             try FTSIntegrity.check(db.plain))
        }
        // Three: the v2 loop keeps "not a url", which Foundation's `URL(string:)` accepts (percent-encoded).
        #expect(places == 3)
        #expect(appearance == "off")
        #expect(checked.contains("historyRanked"))
    }

    /// v12 with more than `searchIndexInlineLimit` pages takes the background branch: the first
    /// index stays and the ordered one starts empty. Its SQL is captured on its own.
    @Test func v12TakesTheBackgroundBranchOnALargeHistory() throws {
        let migrator = AppDatabase.grdbMigrator
        let queue = try DatabaseQueue(configuration: HarnessBackend.configuration())
        try migrator.migrate(queue, upTo: "v11.sitePageAppearance")
        try queue.write { db in try FixtureContent.seedPlaces(FixedChoices.searchIndexInlineLimit + 1, in: db.plain) }
        let recorder = try SQLRecorder(grdb: queue)
        defer { try? recorder.detach() }
        try migrator.migrate(queue, upTo: "v12.historyRanked")
        let statements = SQLRecorder.captured(recorder.take(), normalizer: Normalizer(window: Date.distantPast ... Date.distantPast), ordered: true)
        let (moving, legacy, ordered) = try recorder.whileMuted {
            try queue.read { db in
                (try HistorySearchIndex.isMoving(in: db), try db.tableExists("historySearch"),
                 try Int.fetchOne(db, sql: "SELECT count(*) FROM historyPlace WHERE searchOrder IS NOT NULL"))
            }
        }
        #expect(moving && legacy)
        #expect(ordered == 0)
        try Goldens.check(statements, "migrations/v12-background-branch.json")
    }
}
