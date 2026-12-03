import BrowserCore
import Foundation
import GRDB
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
        #expect(try await database.importFavorites(imported) == 2)
        #expect(try await database.favorites().map(\.title) == ["Mine", "Inbox", "Settings"])
        #expect(try await database.favorites().map(\.position) == [0, 1, 2])
        #expect(try await database.importFavorites(imported) == 0, "the same file again adds nothing")
        #expect(try await database.importFavorites([ImportedFavorite(url: url("https://b.example/"), title: nil)], limit: 0) == 0)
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
        #expect(try await database.importReadingList(items) == 2)
        let list = try await database.readingList()
        #expect(list.first { $0.url == url("https://news.example/a") }?.title == "Mine")
        #expect(list.first { $0.url == url("https://news.example/a") }?.isRead == true)
        #expect(list.first { $0.title == "Opened" }?.isRead == true)
        #expect(try await database.readingList(matching: "tides").map(\.title) == ["Tides, Slowly"])
        #expect(try await database.importReadingList(items) == 0)
    }

    @Test func historyKeepsDatesAndWeighsPagesByTheirVisitCount() async throws {
        let database = try AppDatabase.inMemory()
        let pages = [
            ImportedPage(url: url("https://daily.example/"), title: "Daily", date: days(2), count: 40),
            ImportedPage(url: url("https://once.example/"), title: "Once", date: days(2), count: 1),
        ]
        #expect(try await database.importHistory(pages) == 2)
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
        #expect(try await database.importHistory(first) == 1)
        #expect(try await database.importHistory(first) == 0)
        let later = [ImportedPage(url: url("https://a.example/"), title: "A new", date: days(1), count: 5)]
        #expect(try await database.importHistory(later) == 1)
        let (visits, count) = try await database.writer.read { db in
            (
                try Int.fetchOne(db, sql: "SELECT count(*) FROM historyVisit") ?? 0,
                try Int.fetchOne(db, sql: "SELECT visitCount FROM historyPlace") ?? 0
            )
        }
        #expect(visits == 1, "one imported row per page")
        #expect(count == 5, "a later export's count replaces the earlier one, never adds to it")
        #expect(try await database.importHistory(first) == 0, "an older export changes nothing")
    }

    @Test func singleVisitsSkipOnesAlreadyStoredAndLocalVisitsStay() async throws {
        let database = try AppDatabase.inMemory()
        try await database.record(HistoryVisit(url: url("https://a.example/"), title: "Mine, newer", visitedAt: days(1), kind: .typed))
        let visits = [
            ImportedPage(url: url("https://a.example/"), title: "Theirs, older", date: days(3)),
            ImportedPage(url: url("https://a.example/"), title: "Theirs", date: days(4)),
        ]
        #expect(try await database.importHistory(visits) == 2)
        #expect(try await database.importHistory(visits) == 0)
        let place = try await database.writer.read { db in
            try Row.fetchOne(db, sql: "SELECT title, visitCount FROM historyPlace").map { (title: $0["title"] as String, count: $0["visitCount"] as Int) }!
        }
        #expect(place.title == "Mine, newer", "a newer local title wins")
        #expect(place.count == 3)
        #expect(try await database.searchHistory("a.ex").map(\.url) == [url("https://a.example/")])
        #expect(try await database.visits(matching: "Mine", limit: 10).count == 3)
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
        // A fresh import starts from the new generation.
        #expect(try await database.importHistory([ImportedPage(url: url("https://b.example/"), title: nil, date: days(1))]) == 1)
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
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try await database.keptCounts().historyPages == FixedChoices.importBatchSize, "the written batch stays")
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

    @Test func migrationAddsTheCountToAnExistingHistory() throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v15.closedSplitFocus")
        try queue.write { db in
            try db.execute(sql: "INSERT INTO historyVisit (url, title, visitedAt, kind) VALUES ('https://a.example/', 'A', '2026-11-01 10:00:00.000', 0)")
        }
        try AppDatabase.migrator.migrate(queue)
        let count = try queue.read { db in try Row.fetchOne(db, sql: "SELECT count FROM historyVisit")! }
        #expect(count["count"] as Int? == nil, "a visit recorded before stands for one")
    }

    /// Favorites are read whole for each keystroke (`favoriteMatches`): an import's thousands must
    /// still be quick.
    @Test func manyFavoritesStillSearchQuickly() async throws {
        let database = try AppDatabase.inMemory()
        let favorites = (0..<FixedChoices.importMaxFavorites).map {
            ImportedFavorite(url: url("https://site\($0).example/path/\($0)"), title: "Bookmark number \($0)")
        }
        _ = try await database.importFavorites(favorites)
        let clock = ContinuousClock()
        let elapsed = try await database.writer.read { db in
            clock.measure {
                for text in ["s", "si", "sit", "site1", "bookmark 12"] { _ = try? AppDatabase.favoriteMatches(text, in: db) }
            }
        }
        // Five keystrokes; a debug build on a shared Mac.
        #expect(elapsed < .milliseconds(150), "\(elapsed)")
    }
}
