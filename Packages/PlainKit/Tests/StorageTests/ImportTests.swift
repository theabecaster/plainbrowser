import BrowserCore
import Foundation
import PlainSQLite
import PlainTestSupport
import SQLite3
@testable import Storage
import Testing

/// Importing from another browser: merges never double, history keeps its dates and weight,
/// and a clear wins over an import still running.
@Suite struct ImportTests {
    private let now = Date()
    private func url(_ text: String) -> URL { URL(string: text)! }
    private func days(_ count: Double) -> Date { now.addingTimeInterval(-count * 86_400) }

    @Test func favoritesAppendAfterTheUsersOwnAndNeverDouble() async throws {
        let database = try AppDatabase.inMemory()
        try await database.addFavorite(url: url("https://mine.example/"), title: "Mine")
        let imported = [
            ImportedFavorite(url: url("https://mine.example"), title: "Mine again"),  // same page, no path
            ImportedFavorite(url: url("https://a.example/#/inbox"), title: "Inbox"),
            ImportedFavorite(url: url("https://a.example/#/settings"), title: "Settings"),
            ImportedFavorite(url: url("https://a.example/#/inbox"), title: "Inbox twice"),
        ]
        #expect(try await database.importFavorites(imported).added == 2)
        #expect(try await database.favorites().map(\.title) == ["Mine", "Inbox", "Settings"])
        #expect(try await database.favorites().map(\.position) == [0, 1, 2])
        #expect(try await database.importFavorites(imported).added == 0, "the same file again adds nothing")
        #expect(try await database.importFavorites([ImportedFavorite(url: url("https://b.example/"), title: nil)], limit: 0) == (0, 1))
    }

    @Test func readingListKeepsWhatIsAlreadySavedAndSearchesImports() async throws {
        let database = try AppDatabase.inMemory()
        let saved = try await database.saveForLater(SavedPage(url: url("https://news.example/a"), title: "Mine"), at: days(1))
        try await database.setReadingListItemRead(id: saved.id!, at: now)
        let items = [
            ImportedReadingItem(url: url("https://news.example/a"), title: "Theirs", addedAt: days(9)),
            ImportedReadingItem(url: url("https://news.example/tides"), title: "Tides, Slowly", addedAt: days(3)),
            ImportedReadingItem(url: url("https://news.example/read"), title: "Opened", addedAt: days(4), readAt: days(2)),
        ]
        #expect(try await database.importReadingList(items).added == 2)
        let list = try await database.readingList()
        #expect(list.first { $0.url == url("https://news.example/a") }?.title == "Mine")
        #expect(list.first { $0.url == url("https://news.example/a") }?.isRead == true)
        #expect(list.first { $0.title == "Opened" }?.isRead == true)
        #expect(try await database.readingList(matching: "tides").map(\.title) == ["Tides, Slowly"])
        #expect(try await database.importReadingList(items).added == 0)
    }

    @Test func historyKeepsDatesAndWeighsPagesByTheirVisitCount() async throws {
        let database = try AppDatabase.inMemory()
        let pages = [
            ImportedPage(url: url("https://daily.example/"), title: "Daily", date: days(2), count: 40),
            ImportedPage(url: url("https://once.example/"), title: "Once", date: days(2), count: 1),
        ]
        #expect(try await database.importHistory(pages).added == 2)
        let visits = try await database.recentVisits(limit: 10)
        #expect(visits.count == 2)
        #expect(visits.allSatisfy { abs($0.visitedAt.timeIntervalSince(days(2))) < 0.01 }, "the History screen shows them on their day")
        let ranked = try await database.searchHistory("example")
        #expect(ranked.first?.url == url("https://daily.example/"), "a page visited daily ranks first")
        let counts = try await database.writer.read { db in
            try Row.fetchAll(db, sql: "SELECT url, visitCount, frecency FROM historyPlace ORDER BY url").map {
                (url: $0["url"] as String, visitCount: $0["visitCount"] as Int, frecency: $0["frecency"] as Double)
            }
        }
        let daily = counts.first { $0.url == "https://daily.example/" }!
        let once = counts.first { $0.url == "https://once.example/" }!
        #expect(daily.visitCount == 40)
        let weight = daily.frecency - once.frecency
        #expect(abs(weight - log(Double(FixedChoices.importVisitWeightCap))) < 1e-6, "the weight is capped")
    }

    @Test func reimportingTheSameExportChangesNothingAndANewerOneReplacesIt() async throws {
        let database = try AppDatabase.inMemory()
        let first = [ImportedPage(url: url("https://a.example/"), title: "A", date: days(5), count: 3)]
        #expect(try await database.importHistory(first).added == 1)
        #expect(try await database.importHistory(first).added == 0)
        let later = [ImportedPage(url: url("https://a.example/"), title: "A new", date: days(1), count: 5)]
        #expect(try await database.importHistory(later).added == 1)
        let (visits, count) = try await database.writer.read { db in
            (
                try Int.fetchOne(db, sql: "SELECT count(*) FROM historyVisit") ?? 0,
                try Int.fetchOne(db, sql: "SELECT visitCount FROM historyPlace") ?? 0
            )
        }
        #expect(visits == 1, "one imported row per page")
        #expect(count == 5, "a later export's count replaces the earlier one, never adds to it")
        #expect(try await database.importHistory(first).added == 0, "an older export changes nothing")
    }

    @Test func singleVisitsSkipOnesAlreadyStoredAndLocalVisitsStay() async throws {
        let database = try AppDatabase.inMemory()
        try await database.record(HistoryVisit(url: url("https://a.example/"), title: "Mine, newer", visitedAt: days(1), kind: .typed))
        let visits = [
            ImportedPage(url: url("https://a.example/"), title: "Theirs, older", date: days(3)),
            ImportedPage(url: url("https://a.example/"), title: "Theirs", date: days(4)),
        ]
        #expect(try await database.importHistory(visits).added == 2)
        #expect(try await database.importHistory(visits).added == 0)
        let place = try await database.writer.read { db in
            try Row.fetchOne(db, sql: "SELECT title, visitCount FROM historyPlace").map { (title: $0["title"] as String, count: $0["visitCount"] as Int) }!
        }
        #expect(place.title == "Mine, newer", "a newer local title wins")
        #expect(place.count == 3)
        #expect(try await database.searchHistory("a.ex").map(\.url) == [url("https://a.example/")])
        #expect(try await database.visits(matching: "Mine", limit: 10).count == 3)
    }

    @Test func manyVisitsToOnePageRebuildItOncePerBatch() async throws {
        let database = try AppDatabase.inMemory()
        let visits = (0..<2_000).map { ImportedPage(url: url("https://busy.example/"), title: "Busy", date: days(Double($0) / 100)) }
        #expect(try await database.importHistory(visits).added == 2_000)
        let count = try await database.writer.read { db in try Int.fetchOne(db, sql: "SELECT visitCount FROM historyPlace") }
        #expect(count == 2_000)
    }

    @Test func aPartialClearKeepsAnOlderImportsWeight() async throws {
        let database = try AppDatabase.inMemory()
        _ = try await database.importHistory([ImportedPage(url: url("https://a.example/"), title: "A", date: days(10), count: 8)])
        try await database.record(HistoryVisit(url: url("https://a.example/"), title: "A", visitedAt: now))
        try await database.clearHistory(since: now.addingTimeInterval(-3_600))
        let place = try await database.writer.read { db in
            try Row.fetchOne(db, sql: "SELECT visitCount, frecency FROM historyPlace").map { (count: $0["visitCount"] as Int, frecency: $0["frecency"] as Double) }!
        }
        #expect(place.count == 8)
        let expected = Frecency.adding(visitAt: days(10), weight: 8, to: nil)
        #expect(abs(place.frecency - expected) < 1e-6)
        try await database.clearHistory(since: days(11))
        #expect(try await database.searchHistory("a.ex").isEmpty)
        #expect(try await database.keptCounts().historyPages == 0)
    }

    @Test func aClearDuringAnImportWinsAndStopsIt() async throws {
        let database = try AppDatabase.inMemory()
        let recorder = database.historyRecorder
        let generation = await recorder.generation
        // A batch enqueued before the clear is cleared with the rest.
        let batch = Task {
            try await recorder.importBatch(generation: generation) { writer in
                try await writer.write { db in
                    try db.execute(sql: "INSERT INTO historyVisit (url, title, visitedAt, kind, count) VALUES ('https://a.example/', 'A', ?, 0, 1)", arguments: [days(1)])
                    try HistoryPlace.rebuild(url: "https://a.example/", in: db)
                    return 1
                }
            }
        }
        _ = try await batch.value
        try await database.clearHistory(since: nil)
        // One after it is never written.
        await #expect(throws: HistoryImportStopped.self) {
            try await recorder.importBatch(generation: generation) { _ in 1 }
        }
        // An import whose generation was taken before the clear (when it began, before its
        // favorites) writes no history.
        let stale = try await database.importHistory(
            [ImportedPage(url: url("https://c.example/"), title: nil, date: days(1))], generation: generation)
        #expect(stale == ImportWrite(added: 0, stop: .historyCleared))
        // A fresh import starts from the new generation.
        #expect(try await database.importHistory([ImportedPage(url: url("https://b.example/"), title: nil, date: days(1))]).added == 1)
        #expect(try await database.keptCounts().historyPages == 1, "only the fresh import's page")
    }

    @Test func cancellingStopsBetweenBatches() async throws {
        let database = try AppDatabase.inMemory()
        let pages = (0..<(FixedChoices.importBatchSize * 3)).map {
            ImportedPage(url: url("https://p\($0).example/"), title: nil, date: days(1), count: 1)
        }
        let task = Task {
            try await database.importHistory(pages) { done in
                if done == FixedChoices.importBatchSize { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        let result = try await task.value
        #expect(result.stop == .cancelled)
        #expect(result.added == FixedChoices.importBatchSize, "the written batch is counted")
        #expect(try await database.keptCounts().historyPages == FixedChoices.importBatchSize, "and stays")
    }

    @Test func importedPagesAreFoundThroughTheFirstIndexToo() async throws {
        let database = try AppDatabase.inMemory()
        try await SearchIndexTests.addFirstIndex(to: database)
        _ = try await database.importHistory([ImportedPage(url: url("https://tides.example/"), title: "Tide Tables", date: days(1), count: 2)])
        try await database.writer.read { db in
            let first = try AppDatabase.historyMatches(HistoryQuery("tide"), limit: 5, firstIndex: true, in: db)
            let ranked = try AppDatabase.historyMatches(HistoryQuery("tide"), limit: 5, in: db)
            #expect(first.map(\.url) == [url("https://tides.example/")])
            #expect(ranked.map(\.url) == first.map(\.url))
        }
        try await database.deleteHistory(for: url("https://tides.example/"))
        #expect(try await database.searchHistory("tide").isEmpty)
    }

    @Test func migrationAddsTheCountToAnExistingHistory() async throws {
        let migration = try SteppedMigration(upTo: "v15.closedSplitFocus")
        try await migration.writer.write { db in
            try db.execute(sql: "INSERT INTO historyVisit (url, title, visitedAt, kind) VALUES ('https://a.example/', 'A', '2026-11-01 10:00:00.000', 0)")
        }
        try migration.finish()
        let (visits, counted) = try await migration.writer.read { db in
            (try Int.fetchOne(db, sql: "SELECT count(*) FROM historyVisit") ?? 0,
             try Int.fetchOne(db, sql: "SELECT count(*) FROM historyVisit WHERE count IS NOT NULL") ?? 0)
        }
        #expect(visits == 1)
        #expect(counted == 0, "a visit recorded before stands for one")
    }

    /// SQLite narrows the favorites before the exact match, and never drops one the exact match
    /// keeps: folded letters, percent escapes, LIKE's own characters.
    @Test func narrowedFavoritesStillMatchLikeBefore() async throws {
        let database = try AppDatabase.inMemory()
        _ = try await database.importFavorites([
            ImportedFavorite(url: url("https://cafe.example/menu"), title: "Café Menu"),
            ImportedFavorite(url: url("https://www.shop.example/caf%C3%A9"), title: "Shop"),
            ImportedFavorite(url: url("https://deals.example/"), title: "50% off_today"),
            ImportedFavorite(url: url("https://other.example/"), title: "Other"),
        ])
        let inputs = ["café menu", "cafe", "50% off_", "50_ off", "sh", "ot"]
        let found = try await database.writer.read { db in
            try inputs.map { try AppDatabase.favoriteMatches($0, in: db).map(\.title) }
        }
        #expect(found[0] == ["Café Menu"])
        #expect(found[1] == ["Café Menu", "Shop"], "folded, and through the percent escape")
        #expect(found[2] == ["50% off_today"])
        #expect(found[3] == [])
        #expect(found[4] == ["Shop"], "past www.")
        #expect(found[5] == ["Other"])
    }

    /// The cut keeps a favorite whose address starts with the text, which the address bar makes
    /// its top hit, even behind many favorites that match only by title.
    @Test func theCutKeepsAnAddressThatStartsWithTheText() async throws {
        let database = try AppDatabase.inMemory()
        var favorites = (0..<(FixedChoices.favoriteMatchLimit + 10)).map {
            ImportedFavorite(url: url("https://page\($0).example/"), title: "Tide table \($0)")
        }
        favorites.append(ImportedFavorite(url: url("https://tides.example/"), title: "Harbor"))
        _ = try await database.importFavorites(favorites)
        let found = try await database.writer.read { db in try AppDatabase.favoriteMatches("tide", in: db) }
        #expect(found.count == FixedChoices.favoriteMatchLimit + 1, "the best ranked, and the top hit past the cut")
        #expect(found.contains { $0.url == url("https://tides.example/") })
        #expect(found.first?.title == "Tide table 0", "returned in the favorites' own order")
    }

    /// Address starts never push a better ranked favorite out: the cut takes favorites in the
    /// address bar's order, and only the top hit is added past it.
    @Test func addressStartsDoNotCrowdOutBetterRankedFavorites() async throws {
        let database = try AppDatabase.inMemory()
        var favorites = [ImportedFavorite(url: url("https://charts.example/"), title: "Tide charts")]
        favorites += (0..<(FixedChoices.favoriteMatchLimit + 5)).map {
            ImportedFavorite(url: url("https://tide\($0).example/"), title: "Harbor \($0)")
        }
        _ = try await database.importFavorites(favorites)
        let found = try await database.writer.read { db in try AppDatabase.favoriteMatches("tide", in: db) }
        #expect(found.first?.title == "Tide charts")
        #expect(found.count == FixedChoices.favoriteMatchLimit)
    }

    /// A top hit with a user name in its address (`https://reader@tides.example/`) still survives
    /// the cut: the address bar's key drops the user name.
    @Test func theTopHitWithAUserNameSurvivesTheCut() async throws {
        let database = try AppDatabase.inMemory()
        var favorites = (0..<(FixedChoices.favoriteMatchLimit + 1)).map {
            ImportedFavorite(url: url("https://page\($0).example/"), title: "Tide table \($0)")
        }
        favorites.append(ImportedFavorite(url: url("https://reader@tides.example/"), title: "Tide reader"))
        _ = try await database.importFavorites(favorites)
        let found = try await database.writer.read { db in try AppDatabase.favoriteMatches("tide", in: db) }
        #expect(found.contains { $0.url == url("https://reader@tides.example/") })
    }

    /// While the text is still a host, the host's own page past the cut comes with the top hit.
    @Test func theTopHitsSitePageSurvivesTheCut() async throws {
        let database = try AppDatabase.inMemory()
        var favorites = (0..<(FixedChoices.favoriteMatchLimit + 5)).map {
            ImportedFavorite(url: url("https://page\($0).example/"), title: "Tides table \($0)")
        }
        favorites.append(ImportedFavorite(url: url("https://tides.example/charts"), title: "Charts"))
        // Spelled as the key reduces to the host: `www.`, two slashes, a fragment.
        favorites.append(ImportedFavorite(url: url("https://www.tides.example//#top"), title: "Tides home"))
        _ = try await database.importFavorites(favorites)
        let found = try await database.writer.read { db in try AppDatabase.favoriteMatches("tides", in: db) }
        #expect(found.contains { $0.url == url("https://tides.example/charts") })
        #expect(found.contains { $0.url == url("https://www.tides.example//#top") })
    }

    /// Variants of one page (fragments, `www.`, a trailing slash) count once toward the cut, as
    /// the address bar merges them: they never crowd a different favorite out.
    @Test func variantsOfOnePageNeverCrowdOutAnother() async throws {
        let database = try AppDatabase.inMemory()
        var favorites = (0..<(FixedChoices.favoriteMatchLimit + 10)).map {
            ImportedFavorite(url: url("https://inbox.example/#/tide\($0)"), title: "Tide view \($0)")
        }
        favorites.append(ImportedFavorite(url: url("https://www.inbox.example/"), title: "Tide inbox"))
        favorites.append(ImportedFavorite(url: url("https://charts.example/"), title: "Tide charts"))
        _ = try await database.importFavorites(favorites)
        let found = try await database.writer.read { db in try AppDatabase.favoriteMatches("tide", in: db) }
        #expect(found.map { $0.url.host() } == ["inbox.example", "charts.example"], "one per page, and the other page kept")
        #expect(found.first?.title == "Tide view 0", "the best ranked variant stands for the page")
    }

    /// Favorites are read whole for each keystroke (`favoriteMatches`): an import's thousands must
    /// still be quick.
    @Test func manyFavoritesStillSearchQuickly() async throws {
        let database = try AppDatabase.inMemory()
        let favorites = (0..<FixedChoices.importMaxFavorites).map {
            ImportedFavorite(url: url("https://site\($0).example/path/\($0)"), title: "Bookmark number \($0)")
        }
        _ = try await database.importFavorites(favorites)
        let read = try await database.writer.read { db in
            try ["s", "si", "sit", "site1", "bookmark 12"].map { text in
                var matched = 0
                let rows = try Self.rowsRead(in: db) { matched = try AppDatabase.favoriteMatches(text, in: db).count }
                #expect(matched > 0, "\(text)")
                return (text: text, rows: rows)
            }
        }
        print("favoriteMatches with \(FixedChoices.importMaxFavorites) favorites, rows read per keystroke: \(read)")
        // A guard against the full scan coming back: before SQLite narrowed them and the read
        // stopped at the limit, every keystroke decoded and matched all of them in Swift (27 ms
        // here). Counted in rows, not time, so a slow or busy machine can never fail it. SQLite
        // still looks at every favorite (`LIKE` on a substring cannot use an index), which costs
        // little; the rows it hands to Swift are what cost. On the worst data there is, every
        // keystroke matching hundreds to all of them, a keystroke reads its pages up to the limit
        // and the address bar's top hit past it (`limit + 1` rows, then one or two more). The
        // address bar's whole keystroke with 5,000 imported favorites and 100k history pages is
        // held to its 16 ms p95 budget by OmniboxPerformanceTests.
        for (text, rows) in read {
            #expect(rows <= 2 * FixedChoices.favoriteMatchLimit, "\"\(text)\" read \(rows) rows")
        }
    }

    /// The rows SQLite hands back on `db`'s connection while `body` runs (`SQLITE_TRACE_ROW`).
    private static func rowsRead(in db: Database, _ body: () throws -> Void) rethrows -> Int {
        let count = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        count.initialize(to: 0)
        defer { count.deallocate() }
        sqlite3_trace_v2(db.sqliteConnection, UInt32(SQLITE_TRACE_ROW), { _, context, _, _ in
            context?.assumingMemoryBound(to: Int.self).pointee += 1
            return 0
        }, count)
        defer { sqlite3_trace_v2(db.sqliteConnection, 0, nil, nil) }
        try body()
        return count.pointee
    }
}
