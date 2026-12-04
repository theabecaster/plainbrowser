import BrowserCore
import Foundation
import PlainSQLite
@testable import Storage
import Synchronization
import Testing

/// Import from another browser: favorites (duplicates, the cap), the reading list, and history
/// (counted rows, re-imports, merges with local visits).
@Suite struct ImportScenarios {
    @Test func importing() async throws {
        let run = try ScenarioRun("Import")
        run.witnessFrecency([.insert, .merge])
        let db = run.database, i = run.inputs
        try await db.addFavorite(url: i.url("https://kept.example/"), title: i.text("Kept"))
        try await run.step("importGeneration()") { await db.importGeneration() }
        try await run.step("importFavorites(dupes, www, limit 2)") {
            try await db.importFavorites([
                ImportedFavorite(url: i.url("https://www.kept.example/"), title: i.text("Same page")),
                ImportedFavorite(url: i.url("https://new.example/a"), title: i.text("New A")),
                ImportedFavorite(url: i.url("https://new.example/a"), title: i.text("New A twice")),
                ImportedFavorite(url: i.url("https://new.example/b"), title: nil),
                ImportedFavorite(url: i.url("https://new.example/c"), title: i.text("Over")),
            ], limit: i.value(2))
        }
        try await run.step("importReadingList") {
            try await db.importReadingList([
                ImportedReadingItem(url: i.url("https://read.example/1"), title: i.text("One"), addedAt: i.date(Fixed.date(10))),
                ImportedReadingItem(url: i.url("https://read.example/2"), title: nil, addedAt: i.date(Fixed.date(20)), readAt: i.date(Fixed.date(30))),
                ImportedReadingItem(url: i.url("https://read.example/1"), title: i.text("Dupe"), addedAt: i.date(Fixed.date(40))),
            ])
        }
        let page = i.url("https://hist.example/page")
        // One new page per import call here: a batch's new pages get their ids in Set order, so
        // multi-page imports are asserted by identity below (`aMultiPageImportMapsEveryPage`).
        try await run.step("importHistory(counted page)") {
            try await db.importHistory([ImportedPage(url: page, title: i.text("Imported"), date: i.date(Fixed.date(100)), count: i.value(5))])
        }
        try await run.step("importHistory(same export again)") {
            try await db.importHistory([ImportedPage(url: page, title: i.text("Imported"), date: i.date(Fixed.date(100)), count: i.value(5))])
        }
        try await run.step("importHistory(newer export, huge count)") {
            try await db.importHistory([ImportedPage(url: page, title: i.text("Newer"), date: i.date(Fixed.date(200)), count: i.value(1_000_000))])
        }
        try await run.step("importHistory(single visit)") {
            try await db.importHistory([ImportedPage(url: i.url("https://hist.example/other"), title: nil, date: i.date(Fixed.date(300.0007)))])
        }
        try await run.step("importHistory(two existing pages, visits)", ordered: false) {
            try await db.importHistory([
                ImportedPage(url: page, title: i.text("Visit"), date: i.date(Fixed.date(400))),
                ImportedPage(url: i.url("https://hist.example/other"), title: i.text("Other"), date: i.date(Fixed.date(300.0007))),
                ImportedPage(url: i.url("https://hist.example/other"), title: i.text("Other later"), date: i.date(Fixed.date(500))),
            ])
        }
        try await run.step("importHistory([])") { try await db.importHistory([]) }
        try await run.step("importHistory(stale generation)") {
            try await db.importHistory([ImportedPage(url: i.url("https://late.example/"), title: nil, date: i.date(Fixed.date(600)))], generation: i.value(-1))
        }
        try await run.step("keptCounts()") { try await db.keptCounts() }
        try await run.step("searchHistory(hist)") { try await db.searchHistory(i.text("hist")) }
        try run.finish()
    }

    /// Several new pages over several batches. Row ids follow Set order, so instead of a
    /// transcript each page is checked by its natural key (the URL): one place per page with the
    /// right count, date and title, one visit row per page, distinct ids and search orders, the
    /// FTS indexes consistent, and every page found by search.
    @Test func aMultiPageImportMapsEveryPage() async throws {
        let db = try AppDatabase.inMemory()
        let count = FixedChoices.importBatchSize + 3
        let pages = (0 ..< count).map { n in
            ImportedPage(
                url: URL(string: "https://multi.example/p\(n)")!, title: "Page \(n) zebra", date: Fixed.date(Double(n)),
                count: n.isMultiple(of: 2) ? n + 1 : nil)
        }
        let progress = Mutex<[Int]>([])
        let result = try await db.importHistory(pages, progress: { done in progress.withLock { $0.append(done) } })
        #expect(result.added == count)
        #expect(result.stop == nil)
        #expect(progress.withLock { $0 } == [FixedChoices.importBatchSize, count])
        try await db.writer.read { database in
            let places = try Row.fetchAll(database, sql: "SELECT id, url, title, visitCount, lastVisitedAt, searchOrder FROM historyPlace")
            #expect(places.count == count)
            var byURL: [String: Row] = [:]
            for row in places { byURL[row["url"]] = row }
            for page in pages {
                guard let row = byURL[page.url.absoluteString] else {
                    Issue.record("no place for \(page.url)")
                    continue
                }
                #expect(row["title"] as String? == page.title)
                #expect(row["visitCount"] as Int == (page.count ?? 1), "\(page.url)")
                #expect(row["lastVisitedAt"] as Date == page.date)
                #expect((row["searchOrder"] as Int64?) != nil)
            }
            #expect(Set(places.map { $0["id"] as Int64 }).count == count)
            #expect(Set(places.map { $0["searchOrder"] as Int64 }).count == count)
            let sequence = try Int64.fetchOne(database, sql: "SELECT seq FROM sqlite_sequence WHERE name = 'historyPlace'")
            #expect(sequence == places.map { $0["id"] as Int64 }.max())
            let visits = try Row.fetchAll(database, sql: "SELECT url, count FROM historyVisit")
            #expect(visits.count == count)
            #expect(Set(visits.map { $0["url"] as String }) == Set(byURL.keys))
        }
        let checked = try await db.writer.write { database in try FTSIntegrity.check(database) }
        #expect(!checked.isEmpty)
        let found = try await db.searchHistory("zebra", limit: 1_000)
        #expect(found.count == min(count, 1_000))
        #expect(Set(found.map(\.url)).isSubset(of: Set(pages.map(\.url))))
    }
}
