import BrowserCore
import Foundation
@testable import Storage
import Testing

/// Adaptive history: picks recorded through the history writer, read by the address bar.
@Suite struct InputHistoryScenarios {
    @Test func inputHistory() async throws {
        let run = try ScenarioRun("InputHistory")
        let db = run.database, i = run.inputs
        let page = i.url("https://github.com/apple/swift")
        try await db.apply([.visit(HistoryVisit(url: page, title: i.text("Swift"), visitedAt: i.date(Fixed.date(0))))])
        try await run.step("recordPickedSuggestion(gi)") {
            await db.recordPickedSuggestion(input: i.text("gi"), url: page, at: i.date(Fixed.date(10)))
            await db.historyRecorder.flush()
        }
        try await run.step("recordPickedSuggestion(GI) again") {
            await db.recordPickedSuggestion(input: i.text("GI"), url: page, at: i.date(Fixed.date(20)))
            await db.historyRecorder.flush()
        }
        try await run.step("recordPickedSuggestion(https://www.git) unvisited page") {
            await db.recordPickedSuggestion(input: i.text("https://www.git"), url: i.url("https://gitlab.example/"), at: i.date(Fixed.date(30)))
            await db.historyRecorder.flush()
        }
        try await run.step("addressBarCandidates(g).history") { try await db.addressBarCandidates(for: i.text("g")).history }
        try await run.step("addressBarCandidates(git).history") { try await db.addressBarCandidates(for: i.text("git")).history }
        try await run.step("deleteHistory(for: page) drops its picks") { try await db.deleteHistory(for: page) }
        try run.finish()
    }
}
