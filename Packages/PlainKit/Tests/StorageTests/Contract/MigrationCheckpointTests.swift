import BrowserCore
import Foundation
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
        let migrator = AppDatabase.migrator
        let writer = try HarnessBackend.inMemory()
        let recorder = try SQLRecorder(writer: writer)
        defer { try? recorder.detach() }
        var last = try writer.bootstrapRead { try TableDumper.dump($0) }
        var seen: [String] = []
        for (order, identifier) in migrator.identifiers.enumerated() {
            _ = recorder.take()
            try migrator.migrate(writer, upTo: identifier)
            let statements = recorder.take()
            let (schema, dumps) = try recorder.whileMuted {
                try writer.bootstrapRead { db in (try SchemaSnapshot.read(db), try TableDumper.dump(db)) }
            }
            var changed: [String: TableDump] = [:]
            for (table, dump) in dumps where last[table] != dump && table != "grdb_migrations" { changed[table] = dump }
            let normalizer = Normalizer(window: Date.distantPast ... Date.distantPast)
            let checkpoint = MigrationCheckpoint(
                order: order, identifier: identifier,
                statements: SQLRecorder.captured(statements, normalizer: normalizer, ordered: true),
                schema: schema, dumps: changed.mapValues { TableDumper.normalized($0, normalizer) })
            try Self.check(checkpoint, "migrations/\(String(format: "%02d", order))-\(identifier).json")
            try recorder.whileMuted {
                try writer.bootstrapWrite { db in for sql in Self.seeds[identifier] ?? [] { try db.execute(sql: sql) } }
            }
            last = try recorder.whileMuted { try writer.bootstrapRead { try TableDumper.dump($0) } }
            seen.append(identifier)
        }
        #expect(seen == migrator.identifiers && seen.count == 25)
        #expect(Array(seen.suffix(4)) == ["v16.siteHiddenItems", "v16.trackerBlock", "v16.historyImport", "v16.sync"])
        // The data the seeds put in moved as each era's migration says.
        let (places, appearance, checked) = try writer.bootstrapWrite { db in
            (try Int.fetchOne(db, sql: "SELECT count(*) FROM historyPlace"),
             try String.fetchOne(db, sql: "SELECT appearance FROM sitePageAppearance WHERE site = 'dark.example'"),
             try FTSIntegrity.check(db))
        }
        // Three: the v2 loop keeps "not a url", which Foundation's `URL(string:)` accepts (percent-encoded).
        #expect(places == 3)
        #expect(appearance == "off")
        #expect(checked.contains("historyRanked"))
    }

    /// v12 with more than `searchIndexInlineLimit` pages takes the background branch: the first
    /// index stays and the ordered one starts empty. Its SQL is captured on its own.
    @Test func v12TakesTheBackgroundBranchOnALargeHistory() throws {
        let migrator = AppDatabase.migrator
        let writer = try HarnessBackend.inMemory()
        try migrator.migrate(writer, upTo: "v11.sitePageAppearance")
        try writer.bootstrapWrite { db in try FixtureContent.seedPlaces(FixedChoices.searchIndexInlineLimit + 1, in: db) }
        let recorder = try SQLRecorder(writer: writer)
        defer { try? recorder.detach() }
        try migrator.migrate(writer, upTo: "v12.historyRanked")
        let statements = SQLRecorder.captured(recorder.take(), normalizer: Normalizer(window: Date.distantPast ... Date.distantPast), ordered: true)
        let (moving, legacy, ordered) = try recorder.whileMuted {
            try writer.bootstrapRead { db in
                (try HistorySearchIndex.isMoving(in: db), try db.tableExists("historySearch"),
                 try Int.fetchOne(db, sql: "SELECT count(*) FROM historyPlace WHERE searchOrder IS NOT NULL"))
            }
        }
        #expect(moving && legacy)
        #expect(ordered == 0)
        let golden = try Self.golden([CapturedStatement].self, "migrations/v12-background-branch.json")
        let problems = try Self.compare(golden: golden, candidate: statements)
        #expect(problems.isEmpty, "\(problems.prefix(5))")
    }

    /// The projection allowance maps the expansion back and still compares every bound value.
    @Test func projectionAllowanceStillComparesBindings() throws {
        let entry = try #require(try TranscriptGate.allowlist().first { $0.kind == .projectionExpansion })
        func statement(_ sql: String, _ value: String) -> CapturedStatement {
            CapturedStatement(
                index: 0, kind: .application, sql: sql, expanded: sql.replacingOccurrences(of: "?", with: "'\(value)'"),
                parameterNames: [nil], readonly: true, decodedArguments: [], typedArguments: nil)
        }
        #expect(SQLGate.expandedMatch(statement(entry.s0, "https://a.example/"), statement(entry.candidate, "https://a.example/")))
        #expect(!SQLGate.expandedMatch(statement(entry.s0, "https://a.example/"), statement(entry.candidate, "https://b.example/")))
        #expect(SQLGate.projectionChange("SELECT * FROM t WHERE a = ?", "SELECT \"a\" FROM t WHERE b = ?") == nil)
    }

    /// Only the record's own column list may replace `*`; every other byte stays S0's.
    @Test func projectionAllowanceRejectsAnyOtherChange() {
        let s0 = #"SELECT * FROM "historyPlace" WHERE "url" = ?"#
        let columns = HistoryPlace.table.projection
        #expect(SQLGate.projectionChange(s0, #"SELECT \#(columns) FROM "historyPlace" WHERE "url" = ?"#) != nil)
        let rejected = [
            // Another statement joined on.
            #"SELECT "id" FROM other WHERE b = 1 UNION SELECT "id" FROM t WHERE a = ?"#,
            #"SELECT "id" FROM other WHERE b = 1 UNION SELECT \#(columns) FROM "historyPlace" WHERE "url" = ?"#,
            // An extra WHERE term.
            #"SELECT \#(columns) FROM "historyPlace" WHERE "url" = ? AND "id" > 0"#,
            // A different table, with its own record's columns too.
            #"SELECT \#(columns) FROM "favorite" WHERE "url" = ?"#,
            #"SELECT \#(Favorite.table.projection) FROM "favorite" WHERE "url" = ?"#,
            // Column lists that are not the record's: one short, reordered, unquoted, an expression.
            #"SELECT "id", "url" FROM "historyPlace" WHERE "url" = ?"#,
            #"SELECT "url", "id", "address", "title", "visitCount", "lastVisitedAt", "frecency" FROM "historyPlace" WHERE "url" = ?"#,
            #"SELECT id, url, address, title, visitCount, lastVisitedAt, frecency FROM "historyPlace" WHERE "url" = ?"#,
            #"SELECT \#(columns), 1 FROM "historyPlace" WHERE "url" = ?"#,
            // A different prefix.
            #"SELECT DISTINCT \#(columns) FROM "historyPlace" WHERE "url" = ?"#,
        ]
        for candidate in rejected {
            #expect(SQLGate.projectionChange(s0, candidate) == nil, "\(candidate)")
        }
        // The literal example: neither side names a record's table.
        #expect(SQLGate.projectionChange(
            "SELECT * FROM t WHERE a = ?", #"SELECT "id" FROM other WHERE b = 1 UNION SELECT "id" FROM t WHERE a = ?"#) == nil)
        // An aliased projection follows `projection(alias:)`.
        let aliased = #"SELECT "p".* FROM "historyPlace" "p" WHERE "p"."url" = ?"#
        #expect(SQLGate.projectionChange(aliased, "SELECT \(HistoryPlace.table.projection(alias: "p")) FROM \"historyPlace\" \"p\" WHERE \"p\".\"url\" = ?") != nil)
        #expect(SQLGate.projectionChange(aliased, "SELECT \(columns) FROM \"historyPlace\" \"p\" WHERE \"p\".\"url\" = ?") == nil)
    }

    /// The RETURNING kind allows only the trailing ` RETURNING "rowid"` to go.
    @Test func returningAllowanceRejectsAnyOtherChange() {
        let s0 = #"INSERT INTO "t" ("a") VALUES (?) ON CONFLICT DO UPDATE SET "a" = "excluded"."a" RETURNING "rowid""#
        func shaped(_ candidate: String) -> Bool {
            TranscriptGate.AllowedSQL(s0: s0, candidate: candidate, kind: .returningRemoved, mapping: [0], reason: "").isShaped
        }
        #expect(shaped(#"INSERT INTO "t" ("a") VALUES (?) ON CONFLICT DO UPDATE SET "a" = "excluded"."a""#))
        #expect(!shaped(#"INSERT INTO "t" ("a") VALUES (?) ON CONFLICT DO NOTHING"#))
        #expect(!shaped(#"INSERT INTO "u" ("a") VALUES (?) ON CONFLICT DO UPDATE SET "a" = "excluded"."a""#))
        #expect(!shaped(#"INSERT INTO "t" ("a") VALUES (?) ON CONFLICT DO UPDATE SET "a" = "excluded"."a" RETURNING "id""#))
    }

    // MARK: Comparing with S0

    /// The S0 checkpoint GRDB's migrator recorded. Never regenerated: Plain's migrator is checked
    /// against it, so GRDB's DDL stays the oracle.
    static func golden<T: Decodable>(_: T.Type, _ relative: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(contentsOf: Goldens.bundled("Goldens", relative)))
    }

    /// Schema and rows exactly; statements through the SQL gate (`sql-allowlist.json`), with
    /// GRDB's own builder statements left out of S0's side (`withoutGRDBBuilderStatements`).
    static func check(_ checkpoint: MigrationCheckpoint, _ relative: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let golden = try golden(MigrationCheckpoint.self, relative)
        #expect(checkpoint.order == golden.order && checkpoint.identifier == golden.identifier, sourceLocation: sourceLocation)
        #expect(checkpoint.schema == golden.schema, "\(relative): schema", sourceLocation: sourceLocation)
        #expect(checkpoint.dumps == golden.dumps, "\(relative): rows", sourceLocation: sourceLocation)
        let problems = try compare(golden: golden.statements, candidate: checkpoint.statements)
        #expect(problems.isEmpty, "\(relative): \(problems.prefix(5))", sourceLocation: sourceLocation)
    }

    static func compare(golden: [CapturedStatement], candidate: [CapturedStatement]) throws -> [String] {
        let allowlist = try TranscriptGate.allowlist().map { ($0.s0, $0.candidate) }
        var problems = SQLGate.compare(
            golden: withoutGRDBBuilderStatements(golden), candidate: candidate, allowance: try SQLGate.allowance(),
            allowlist: allowlist)
        if candidate.contains(where: isGRDBBuilderStatement) { problems.append("the candidate ran a GRDB builder statement") }
        return problems
    }

    /// GRDB's FTS5 builder ran these on its own: `SELECT QUOTE(?)`, quoting the tokenizer and
    /// the options through SQLite before writing them into the DDL, and a savepoint around
    /// `synchronize(withTable:)`. Neither reaches the schema or the rows: the quoted text is in
    /// the DDL Plain runs, and the savepoint sat inside the migration's own transaction, which
    /// rolls back on any error just the same.
    static func isGRDBBuilderStatement(_ statement: CapturedStatement) -> Bool {
        switch statement.kind {
        case .application: statement.sql == "SELECT QUOTE(?)" && statement.readonly
        case .transaction: statement.sql == "SAVEPOINT grdb" || statement.sql == "RELEASE SAVEPOINT grdb"
        default: false
        }
    }

    static func withoutGRDBBuilderStatements(_ list: [CapturedStatement]) -> [CapturedStatement] {
        var kept = list.filter { !isGRDBBuilderStatement($0) }
        for index in kept.indices { kept[index].index = index }
        return kept
    }
}

extension HarnessBackend {
    /// Registers `plain_sync_tracking()` as `AppDatabase`'s connections do, for databases the
    /// harness makes without `AppDatabase` (migrations, fixtures).
    static func prepare(tracking: Bool = false) -> @Sendable (Database) throws -> Void {
        let flags = SyncFlags()
        flags.setTracking(tracking)
        return { db in flags.register(in: db) }
    }

    /// An empty in-memory database whose connection answers `plain_sync_tracking()`.
    static func inMemory(tracking: Bool = false) throws -> any DatabaseWriter {
        try InMemoryDatabase(prepare: prepare(tracking: tracking))
    }
}
