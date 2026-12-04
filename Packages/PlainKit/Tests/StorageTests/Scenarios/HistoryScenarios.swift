import BrowserCore
import Foundation
@testable import Storage
import Testing

/// History through its one writer (`HistoryRecorder`): visits, titles, reads for the History
/// screen and the address bar, deletes and clears (sync off; the Sync scenario covers clears
/// while tracking).
@Suite struct HistoryScenarios {
    @Test func history() async throws {
        let run = try ScenarioRun("History")
        run.witnessFrecency()
        let db = run.database, i = run.inputs, recorder = db.historyRecorder
        let a = i.url("https://www.a.example/"), a2 = i.url("https://a.example/docs/guide#intro")
        let b = i.url("https://b.example/caf%C3%A9?x=1&y=%20"), c = i.url("http://user:pw@c.example:8080/p")
        func visit(_ url: URL, _ title: String?, _ seconds: TimeInterval, _ kind: VisitKind = .link) -> HistoryVisit {
            HistoryVisit(url: url, title: title.map(i.text), visitedAt: i.date(Fixed.date(seconds)), kind: i.value(kind))
        }
        try await run.step("recentVisits() empty") { try await db.recentVisits(limit: 10) }
        try await run.step("record a, a2 typed, b; flush") {
            await recorder.record(visit(a, "Alpha Home", 0))
            await recorder.record(visit(a2, nil, 60, .typed))
            await recorder.record(visit(b, "Café ☕️", 120))
            await recorder.flush()
        }
        try await run.step("recordTitle(a2) newest; flush") {
            await recorder.recordTitle(i.text("Guide"), for: a2)
            await recorder.flush()
        }
        try await run.step("record a again, c with odd ms; flush") {
            await recorder.record(visit(a, "", 180.0015))
            await recorder.record(visit(c, "Port page", 240.9996, .typed))
            await recorder.flush()
        }
        try await run.step("recordTitle(c, visitedAt) exact; flush") {
            await recorder.recordTitle(i.text("Port page 2"), for: c, visitedAt: i.date(Fixed.date(240.9996)))
            await recorder.flush()
        }
        try await run.step("recordTitle(b, visitedAt) no such visit; flush") {
            await recorder.recordTitle(i.text("Lost"), for: b, visitedAt: i.date(Fixed.date(5)))
            await recorder.flush()
        }
        try await run.step("recentVisits(limit: 3)") { try await db.recentVisits(limit: i.value(3)) }
        try await run.step("recentPages(limit: 10)") { try await db.recentPages(limit: i.value(10)) }
        try await run.step("recentPages(limit: 0)") { try await db.recentPages(limit: i.value(0)) }
        try await run.step("visits(matching: '')") { try await db.visits(matching: i.text(""), limit: 10) }
        try await run.step("visits(matching: guide)") { try await db.visits(matching: i.text("guide"), limit: 10) }
        try await run.step("visits(matching: cafe)") { try await db.visits(matching: i.text("cafe"), limit: 10) }
        try await run.step("visits(matching: 'a', limit 0)") { try await db.visits(matching: i.text("a"), limit: 0) }
        try await run.step("searchHistory(a)") { try await db.searchHistory(i.text("a")) }
        try await run.step("searchHistory(a.example/d)") { try await db.searchHistory(i.text("a.example/d")) }
        try await run.step("searchHistory(port pa)") { try await db.searchHistory(i.text("port pa")) }
        try await run.step("searchHistory(\"quote' %_)") { try await db.searchHistory(i.text("\"quote' %_")) }
        try await run.step("addressBarCandidates(a.ex)") { try await db.addressBarCandidates(for: i.text("a.ex")) }
        try await run.step("addressBarCandidates(c)") { try await db.addressBarCandidates(for: i.text("c")) }
        try await run.step("deleteHistory(for: b)") { try await db.deleteHistory(for: b) }
        try await run.step("clearHistory(since: +170s)") { try await db.clearHistory(since: i.date(Fixed.date(170))) }
        try await run.step("searchHistory(alpha) after partial clear") { try await db.searchHistory(i.text("alpha")) }
        try await run.step("clearHistory(since: nil); compaction") {
            try await db.clearHistory(since: nil)
            await db.waitForMaintenance()
        }
        try await run.step("recentVisits() after clear") { try await db.recentVisits(limit: 10) }
        try run.finish()
    }

    /// The background move into the frecency-ordered index (`HistorySearchIndex`), driven by hand
    /// on a history big enough to take v12's background branch is in the fixtures; this covers the
    /// first index being read while forced, and the ordered one after.
    @Test func historyIndexes() async throws {
        let run = try ScenarioRun("HistoryIndexes")
        run.witnessFrecency()
        let db = run.database, i = run.inputs
        for n in 0 ..< 5 {
            try await db.apply([.visit(HistoryVisit(
                url: i.url("https://p\(n).example/page"), title: i.text("Page \(n)"), visitedAt: i.date(Fixed.date(Double(n) * 60))))])
        }
        try await run.step("searchHistory(page) ordered index") { try await db.searchHistory(i.text("page")) }
        try await run.step("searchHistory(page) first index forced") {
            db.historyIndex.readFirstIndex()
            return try await db.searchHistory(i.text("page"))
        }
        try await run.step("visits(matching: p3) first index forced") { try await db.visits(matching: i.text("p3"), limit: 5) }
        try await run.step("moveHistoryIntoOrderedIndex() when done") { try await db.moveHistoryIntoOrderedIndex() }
        try run.finish()
    }
}
