import BrowserCore
import Foundation
@testable import Storage
import Testing

/// The Privacy Report's rows: recorded through the history writer, summarized, and removed with
/// history deletes and clears.
@Suite struct PrivacyReportScenarios {
    @Test func privacyReport() async throws {
        let run = try ScenarioRun("PrivacyReport")
        let db = run.database, i = run.inputs
        let now = i.date(Fixed.date(10 * 86_400))
        try await run.step("privacyReport() empty") { try await db.privacyReport(now: now) }
        // One tracker per call: several are written in Set order.
        try await run.step("recordBlockedTrackers(t1 on www.a.example)") {
            await db.recordBlockedTrackers([i.text("t1.example")], onHost: i.text("www.a.example"), at: i.date(Fixed.date(9 * 86_400)))
            await db.historyRecorder.flush()
        }
        try await run.step("recordBlockedTrackers(t1, t2, t1 on b)", ordered: false) {
            await db.recordBlockedTrackers([i.text("t1.example"), i.text("t2.example"), i.text("t1.example")], onHost: i.text("b.example"), at: i.date(Fixed.date(9 * 86_400 + 60)))
            await db.historyRecorder.flush()
        }
        try await run.step("recordBlockedTrackers(t1 on a, later same day)") {
            await db.recordBlockedTrackers([i.text("t1.example")], onHost: i.text("a.example"), at: i.date(Fixed.date(9 * 86_400 + 120)))
            await db.historyRecorder.flush()
        }
        try await run.step("recordBlockedTrackers(t3 on old site, 60 days ago)") {
            await db.recordBlockedTrackers([i.text("t3.example")], onHost: i.text("old.example"), at: i.date(Fixed.date(-50 * 86_400)))
            await db.historyRecorder.flush()
        }
        try await run.step("privacyReport(now)") { try await db.privacyReport(now: now) }
        try await run.step("deleteHistory(for: https://b.example/x)") { try await db.deleteHistory(for: i.url("https://b.example/x")) }
        try await run.step("clearHistory(since: day 9 + 90s)") { try await db.clearHistory(since: i.date(Fixed.date(9 * 86_400 + 90))) }
        try await run.step("privacyReport(now) after") { try await db.privacyReport(now: now) }
        try run.finish()
    }
}
