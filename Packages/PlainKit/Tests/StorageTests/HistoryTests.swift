import BrowserCore
import Foundation
import PlainSQLite
@testable import Storage
import Testing

let t0 = Date(timeIntervalSince1970: 1_800_000_000)

func visit(_ url: String, _ title: String? = nil, at offset: TimeInterval = 0) -> HistoryVisit {
    HistoryVisit(url: URL(string: url)!, title: title, visitedAt: t0.addingTimeInterval(offset))
}

extension HistoryPlace {
    /// Every stored page, ordered by its URL; for tests.
    static func all(in db: PlainSQLite.Database) throws -> [HistoryPlace] {
        try fetchAll(db, sql: "SELECT \(table.projection) FROM \(Schema.historyPlace) ORDER BY url")
    }
}

/// An in-memory database migrated only up to one release, to fill as that release left it, then
/// migrated the rest of the way.
struct SteppedMigration {
    let writer: any PlainSQLite.DatabaseWriter

    init(upTo identifier: String) throws {
        writer = try InMemoryDatabase()
        try AppDatabase.migrator.migrate(writer, upTo: identifier)
    }

    /// Runs every migration after the one it stopped at.
    func finish() throws {
        try AppDatabase.migrator.migrate(writer)
    }
}

@Suite struct MigrationTests {
    @Test func v1VisitsAreCarriedIntoSearchablePlaces() async throws {
        // Build the database as the first release left it.
        let migration = try SteppedMigration(upTo: "v1.history")
        let writer = migration.writer
        try await writer.write { db in
            for (url, title, offset) in [
                ("https://github.com/apple/swift", "Swift", 0.0),
                ("https://github.com/apple/swift", nil, 60),
                ("https://www.example.com/", "Example", 120),
            ] {
                try db.execute(
                    sql: "INSERT INTO historyVisit (url, title, visitedAt) VALUES (?, ?, ?)",
                    arguments: [url, title, t0.addingTimeInterval(offset)]
                )
            }
        }
        try migration.finish()

        let places = try await writer.read { db in try HistoryPlace.all(in: db) }
        #expect(places.map(\.visitCount) == [2, 1])
        #expect(places.map(\.title) == ["Swift", "Example"])
        #expect(places.map(\.address) == ["github.com/apple/swift", "example.com"])

        let found = try await writer.read { db in
            try AppDatabase.historyMatches(HistoryQuery("git sw"), limit: 5, in: db)
        }
        #expect(found.map(\.url.absoluteString) == ["https://github.com/apple/swift"])
    }

    @Test func everyMigrationRunsOnAFileDatabase() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-migrate-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try await AppDatabase.open(at: folder.appending(path: "Plain.sqlite"))
        // Reopening an up-to-date database is a no-op.
        let database = try await AppDatabase.open(at: folder.appending(path: "Plain.sqlite"))
        let applied = try await database.writer.read { db in try AppDatabase.migrator.appliedMigrations(db) }
        #expect(applied == AppDatabase.migrator.identifiers)
    }
}

@Suite struct HistoryTests {
    @Test func recordedVisitsComeBackNewestFirst() async throws {
        let database = try AppDatabase.inMemory()
        try await database.record(visit("https://a.example", "A"))
        try await database.record(visit("https://b.example", at: 60))

        let visits = try await database.recentVisits(limit: 10)
        #expect(visits.map(\.url.host) == ["b.example", "a.example"])
        #expect(visits.allSatisfy { $0.id != nil })
        #expect(try await database.recentVisits(limit: 1).count == 1)
    }

    @Test func knownHostsAreTheHostsOfHistoryAndFavorites() async throws {
        let database = try AppDatabase.inMemory()
        try await database.record(visit("https://www.github.com/apple/swift", "Swift"))
        try await database.record(visit("https://developer.apple.com/documentation", at: 60))
        try await database.record(visit("http://localhost:8080/", at: 120))
        // The searchable address decodes `%2F`; the host is read from the URL, not from it.
        try await database.record(visit("https://lookalike.com%2F@actual.com/", at: 180))
        _ = try await database.addFavorite(url: URL(string: "https://Example.org/")!, title: "Example")

        #expect(try await database.knownHosts()
            == ["www.github.com", "developer.apple.com", "localhost", "actual.com", "example.org"])
        // Bounded by frecency: the favorites still come with it.
        #expect(try await database.knownHosts(limit: 0) == ["example.org"])
    }

    @Test func recentPagesAreDistinctNewestFirstWithTitles() async throws {
        let database = try AppDatabase.inMemory()
        try await database.record(visit("https://a.example", "A"))
        try await database.record(visit("https://b.example", at: 60))
        try await database.record(visit("https://www.a.example/", "A again", at: 120))
        try await database.record(visit("https://c.example", "C", at: 180))

        let pages = try await database.recentPages(limit: 10)
        // One place per address (scheme, `www.` and a trailing slash aside), newest visit first.
        #expect(pages.map(\.url.absoluteString) == ["https://c.example", "https://www.a.example/", "https://b.example"])
        #expect(pages.first?.title == "C")
        #expect(try await database.recentPages(limit: 2).count == 2)
        #expect(try await database.recentPages(limit: 0).isEmpty)
    }

    @Test func prefixSearchMatchesTitleAndAddress() async throws {
        let database = try AppDatabase.inMemory()
        try await database.apply([
            .visit(visit("https://github.com/apple/swift-testing", "Swift Testing")),
            .visit(visit("https://www.swift.org/documentation/", "Documentation")),
            .visit(visit("https://news.example/", "Café culture")),
        ])
        func urls(_ text: String) async throws -> Set<String> {
            Set(try await database.searchHistory(text, limit: 10).map(\.url.absoluteString))
        }
        #expect(try await urls("swi") == ["https://github.com/apple/swift-testing", "https://www.swift.org/documentation/"])
        #expect(try await urls("swift doc") == ["https://www.swift.org/documentation/"])
        #expect(try await urls("git") == ["https://github.com/apple/swift-testing"])
        #expect(try await urls("cafe") == ["https://news.example/"])
        #expect(try await urls("CAFÉ cul") == ["https://news.example/"])
        #expect(try await urls("www").isEmpty)
        #expect(try await urls("https").isEmpty)
        #expect(try await urls("zzz").isEmpty)
        #expect(try await urls("  ").isEmpty)
        #expect(try await urls("\"*:(") .isEmpty)
        // One character matches only addresses that start with it, never title words.
        #expect(try await urls("s") == ["https://www.swift.org/documentation/"])
        #expect(try await urls("G") == ["https://github.com/apple/swift-testing"])
        #expect(try await urls("c").isEmpty)
        #expect(try await urls("/").isEmpty)
        // Typed schemes and www. are dropped, as the index holds addresses without them.
        #expect(try await urls("https://www.swift.org/doc") == ["https://www.swift.org/documentation/"])
        #expect(try await urls("HTTP://github.com/apple") == ["https://github.com/apple/swift-testing"])
    }

    @Test func addressPrefixMatchesAreNotCrowdedOutByFrecency() async throws {
        let database = try AppDatabase.inMemory()
        var changes: [HistoryChange] = (0..<6).flatMap { index in
            (0..<10).map { _ in .visit(visit("https://blog.example/git-tip-\(index)", "Git tip \(index)")) }
        }
        changes.append(.visit(visit("https://github.com/", "GitHub", at: -30 * 86_400)))
        try await database.apply(changes)

        let found = try await database.searchHistory("git", limit: 4)
        #expect(found.first?.url.absoluteString == "https://github.com/")
        #expect(found.count == 4)

        // End to end through the merge: github.com is the top hit.
        let candidates = try await database.addressBarCandidates(for: "git")
        let merged = AddressBarSuggestions.merge(
            query: "git", history: candidates.history, favorites: candidates.favorites, searches: []
        )
        #expect(merged.first == .page(url: URL(string: "https://github.com/")!, title: "GitHub", isFavorite: false))
    }

    @Test func urlVariantsDoNotShortenTheMergedList() async throws {
        let database = try AppDatabase.inMemory()
        var changes: [HistoryChange] = []
        // Twenty well-visited variants of one page outrank everything else.
        for index in 0..<20 {
            for _ in 0..<5 { changes.append(.visit(visit("https://top.example/news#section-\(index)"))) }
        }
        for host in ["a", "b", "c", "d"] {
            for variant in ["https://\(host).example/news", "http://\(host).example/news", "https://www.\(host).example/news/"] {
                changes.append(.visit(visit(variant, at: -86_400)))
            }
        }
        try await database.apply(changes)
        let candidates = try await database.addressBarCandidates(for: "news")
        #expect(candidates.history.count == FixedChoices.maxPageSuggestions)
        #expect(Set(candidates.history.compactMap { $0.url.host() }).count == FixedChoices.maxPageSuggestions)
        let merged = AddressBarSuggestions.merge(query: "news", history: candidates.history, favorites: [], searches: [])
        #expect(merged.count == FixedChoices.maxPageSuggestions)
    }

    @Test func historyDedupesWithTheMergeKey() async throws {
        let database = try AppDatabase.inMemory()
        try await database.apply([
            .visit(visit("https://a.example/news/?x=1")),
            .visit(visit("http://www.A.example/news?x=1")),
            .visit(visit("https://a.example/News?x=1")),
        ])
        let found = try await database.searchHistory("news", limit: 10)
        // Paths are case-sensitive, so /News is its own page; the other two are one page.
        #expect(found.count == 2)
    }

    @Test func controlCharactersInInputAreHarmless() async throws {
        let database = try AppDatabase.inMemory()
        try await database.record(visit("https://a.example/b", "A B"))
        #expect(try await database.searchHistory("a\u{0000}b").map(\.title) == ["A B"])
        #expect(try await database.searchHistory("\u{0000}").isEmpty)
        #expect(try await database.searchHistory("\"a\" OR NEAR(b) *").isEmpty)
    }

    @Test func resultsAreRankedByFrecency() async throws {
        let database = try AppDatabase.inMemory()
        try await database.apply([
            .visit(visit("https://once.example/news")),
            .visit(visit("https://often.example/news")),
            .visit(visit("https://often.example/news", at: 10)),
            .visit(visit("https://often.example/news", at: 20)),
            .visit(visit("https://old.example/news", at: -365 * 86_400)),
        ])
        let found = try await database.searchHistory("news", limit: 2)
        #expect(found.map(\.url.host) == ["often.example", "once.example"])
        #expect(found.allSatisfy { $0.frecency != nil && !$0.isFavorite })
    }

    @Test func titleArrivingAfterTheVisitIsSearchable() async throws {
        let database = try AppDatabase.inMemory()
        let url = URL(string: "https://example.com/page")!
        try await database.apply([.visit(visit(url.absoluteString)), .title("Quarterly Report", url: url)])
        #expect(try await database.searchHistory("quarter").map(\.title) == ["Quarterly Report"])
        #expect(try await database.recentVisits(limit: 1).first?.title == "Quarterly Report")

        try await database.apply([.title("Annual Report", url: url)])
        #expect(try await database.searchHistory("quarter").isEmpty)
        #expect(try await database.searchHistory("annual").count == 1)
    }

    @Test func deleteAndClearRemoveFromSearch() async throws {
        let database = try AppDatabase.inMemory()
        try await database.apply([.visit(visit("https://a.example/x", "Alpha")), .visit(visit("https://b.example/x", "Alpine"))])
        try await database.deleteHistory(for: URL(string: "https://a.example/x")!)
        #expect(try await database.searchHistory("alp").map(\.title) == ["Alpine"])
        try await database.clearHistory(since: nil)
        #expect(try await database.searchHistory("alp").isEmpty)
        #expect(try await database.recentVisits(limit: 10).isEmpty)
    }

    @Test func rebuildPicksDeterministicTitleWhenVisitsShareATimestamp() async throws {
        let database = try AppDatabase.inMemory()
        let url = URL(string: "https://tie.example/page")!
        try await database.apply([
            .visit(HistoryVisit(url: url, title: "First Title", visitedAt: t0)),
            .visit(HistoryVisit(url: url, title: "Second Title", visitedAt: t0)),
            .visit(HistoryVisit(url: url, title: "Later Cleared", visitedAt: t0.addingTimeInterval(60))),
        ])
        // Clearing the newer visit triggers `HistoryPlace.rebuild`; the equal-timestamp tie-breaker
        // matches the prior `ORDER BY visitedAt DESC LIMIT 1` (lowest id wins).
        try await database.clearHistory(since: t0.addingTimeInterval(30))
        let places = try await database.writer.read { db in try HistoryPlace.all(in: db) }
        #expect(places.map(\.title) == ["First Title"])

        // When the lowest-id tied visit has no title, the other tied visit's non-empty title still wins.
        let untitledURL = URL(string: "https://tie-null.example/page")!
        try await database.apply([
            .visit(HistoryVisit(url: untitledURL, title: nil, visitedAt: t0)),
            .visit(HistoryVisit(url: untitledURL, title: "Non-Empty Tied", visitedAt: t0)),
            .visit(HistoryVisit(url: untitledURL, title: "Later Cleared", visitedAt: t0.addingTimeInterval(60))),
        ])
        try await database.clearHistory(since: t0.addingTimeInterval(30))
        let place = try await database.writer.read { db in
            try HistoryPlace.all(in: db).first { $0.url == untitledURL }
        }
        #expect(place?.title == "Non-Empty Tied")
    }
}

@Suite struct HistoryRecorderTests {
    @Test func flushWritesBufferedChangesInOrder() async throws {
        let database = try AppDatabase.inMemory()
        let recorder = HistoryRecorder(database: database, interval: .seconds(60), batchSize: 100)
        let url = URL(string: "https://example.com")!
        await recorder.record(visit(url.absoluteString))
        await recorder.recordTitle("Example Domain", for: url)
        #expect(try await database.recentVisits(limit: 10).isEmpty)

        await recorder.flush()
        #expect(try await database.searchHistory("example").map(\.title) == ["Example Domain"])
    }

    /// Waits up to 5 s for `count` visits to be on disk, without calling `flush()`.
    func waitForVisits(_ count: Int, in database: AppDatabase) async throws -> Int {
        let deadline = ContinuousClock.now + .seconds(5)
        var found = 0
        while ContinuousClock.now < deadline {
            found = try await database.recentVisits(limit: 100).count
            if found >= count { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        return found
    }

    @Test func fullBufferIsWrittenWithoutAFlush() async throws {
        let database = try AppDatabase.inMemory()
        let recorder = HistoryRecorder(database: database, interval: .seconds(60), batchSize: 3)
        for index in 0..<3 { await recorder.record(visit("https://e.example/\(index)")) }
        #expect(try await waitForVisits(3, in: database) == 3)
    }

    @Test func timerFlushesAfterTheInterval() async throws {
        let database = try AppDatabase.inMemory()
        let recorder = HistoryRecorder(database: database, interval: .milliseconds(20), batchSize: 100)
        await recorder.record(visit("https://e.example"))
        #expect(try await waitForVisits(1, in: database) == 1)
        #expect(await recorder.lastError == nil)
    }

    @Test func clearDropsBufferedAndInFlightVisits() async throws {
        let database = try AppDatabase.inMemory()
        let recorder = HistoryRecorder(database: database, interval: .seconds(60), batchSize: 2)
        // The first two start writing; the third waits in the buffer.
        for index in 0..<3 { await recorder.record(visit("https://e.example/\(index)")) }
        try await recorder.clearHistory()
        await recorder.flush()
        #expect(try await database.recentVisits(limit: 10).isEmpty)

        await recorder.record(visit("https://after.example"))
        await recorder.flush()
        #expect(try await database.recentVisits(limit: 10).map(\.url.host) == ["after.example"])
    }

    @Test func deleteDropsBufferedChangesForThatPageOnly() async throws {
        let database = try AppDatabase.inMemory()
        let recorder = HistoryRecorder(database: database, interval: .seconds(60), batchSize: 100)
        let gone = URL(string: "https://gone.example")!
        await recorder.record(visit(gone.absoluteString))
        await recorder.flush()
        await recorder.record(visit(gone.absoluteString, at: 10))
        await recorder.recordTitle("Gone", for: gone)
        await recorder.record(visit("https://kept.example", at: 20))

        try await recorder.deleteHistory(for: gone)
        await recorder.flush()
        #expect(try await database.recentVisits(limit: 10).map(\.url.host) == ["kept.example"])
        #expect(try await database.searchHistory("gone").isEmpty)
    }
}

/// A stored value of the wrong type (text in `frecency`) at the address bar's reads. What Plain
/// should do with such a cell is undecided: the reads that took copied rows trap (strict
/// conversion, as GRDB did), the lead walk's scan takes SQLite's conversion. The exit tests that
/// pinned the traps only because GRDB trapped were removed; a decision (skip the row, or recover
/// the file) gets its own test here.
@Suite struct MalformedHistoryValueTests {
    /// One root page, `https://github.com/`, picked once for "gith", then broken by `sql`.
    static func database(breaking sql: String) async throws -> AppDatabase {
        let database = try AppDatabase.inMemory()
        let page = URL(string: "https://github.com/")!
        try await database.apply([
            .visit(HistoryVisit(url: page, title: "GitHub", visitedAt: t0)),
            .pick(input: "gith", url: page, at: t0),
        ])
        try await database.writer.write { db in try db.execute(sql: sql) }
        return database
    }

    static let textFrecency = "UPDATE historyPlace SET frecency = 'abc'"

    @Test func aWellFormedPageIsFoundByEveryRead() async throws {
        let database = try await Self.database(breaking: "SELECT 1")
        let query = HistoryQuery("gith")
        let found = try await database.writer.read { db in
            (
                try AppDatabase.historyMatches(query, limit: 4, in: db).count,
                try AppDatabase.siteMatch(query, in: db) != nil,
                try InputHistory.matches(for: query.inputKey, in: db).count
            )
        }
        #expect(found == (1, true, 1))
    }

    /// `siteMatch`'s row, read from a cursor on `sql` (url, title, frecency).
    static func siteCandidate(_ sql: String) async throws -> PageCandidate? {
        try await AppDatabase.inMemory().writer.read { db in
            guard let row = try Row.fetchCursor(db, sql: sql).next() else { return nil }
            return AppDatabase.siteCandidate(row)
        }
    }

    @Test func theSiteMatchReadsANullTitleOrFrecencyAsNone() async throws {
        let site = try #require(try await Self.siteCandidate("SELECT 'https://github.com/', NULL, NULL"))
        #expect(site.url == URL(string: "https://github.com/"))
        #expect(site.title == nil)
        #expect(site.frecency == nil)
        let whole = try #require(try await Self.siteCandidate("SELECT 'https://github.com/', 'GitHub', 2"))
        #expect(whole.title == "GitHub")
        #expect(whole.frecency == 2)
    }

    /// The URL is checked before the other columns are read: values that would trap are never touched.
    @Test func theSiteMatchPassesOverARowWhoseURLIsNoURL() async throws {
        #expect(try await Self.siteCandidate("SELECT '', 5, 'abc'") == nil)
    }

    /// The scan read rows on its cursor before too: text reads as SQLite converts it, 0.
    @Test func theLeadWalksScanStillReadsTextInFrecencyAsZero() async throws {
        let database = try await Self.database(breaking: Self.textFrecency)
        let rows = try await database.writer.read { db in
            try AppDatabase.addressRows("gith", pattern: "^ \"gith\"*", like: "gith%", limit: 4, in: db).map(\.frecency)
        }
        #expect(rows == [0])
    }
}
