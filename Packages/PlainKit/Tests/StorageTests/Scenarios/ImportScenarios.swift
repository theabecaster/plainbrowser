import BrowserCore
import Foundation
@testable import Storage
import Testing

/// Import from another browser: favorites (duplicates, the cap), the reading list, and history
/// (counted rows, re-imports, merges with local visits).
@Suite struct ImportScenarios {
    @Test func importing() async throws {
        let run = try ScenarioRun("Import")
        run.witnessFrecency()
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
        // One new page per import call: a batch's new pages get their ids in Set order.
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
}
