import BrowserCore
import Foundation
@testable import Storage
import Testing

/// Daily maintenance (expiry, the cap, adaptive history decay, stale icons, index optimize) with
/// a fixed clock, and compaction.
@Suite struct MaintenanceScenarios {
    @Test func maintenance() async throws {
        let run = try ScenarioRun("Maintenance")
        let db = run.database, i = run.inputs
        let year: TimeInterval = 365 * 86_400
        let now = i.date(Fixed.date(2 * year))
        try await db.apply([
            .visit(HistoryVisit(url: i.url("https://old.example/"), title: i.text("Old"), visitedAt: i.date(Fixed.date(0)))),
            .visit(HistoryVisit(url: i.url("https://mixed.example/"), title: i.text("Mixed"), visitedAt: i.date(Fixed.date(10)))),
            .visit(HistoryVisit(url: i.url("https://mixed.example/"), title: i.text("Mixed"), visitedAt: i.date(Fixed.date(2 * year - 100)))),
            .visit(HistoryVisit(url: i.url("https://new.example/"), title: i.text("New"), visitedAt: i.date(Fixed.date(2 * year - 50)))),
            .pick(input: i.text("ne"), url: i.url("https://new.example/"), at: i.date(Fixed.date(2 * year - 40))),
        ])
        try await db.saveFavicon(Favicon(host: i.text("stale.example"), data: i.blob(Data([1])), updatedAt: i.date(Fixed.date(0))))
        try await run.step("lastMaintenance() none") { try await db.lastMaintenance() }
        try await run.step("runDailyMaintenanceIfDue(clock: now)") { try await db.runDailyMaintenanceIfDue(clock: { now }) }
        try await run.step("lastMaintenance()") { try await db.lastMaintenance() }
        try await run.step("runDailyMaintenanceIfDue(clock: now + 1h) not due") {
            try await db.runDailyMaintenanceIfDue(clock: { now.addingTimeInterval(3_600) })
        }
        try await run.step("runMaintenance(maxPlaces: 1, now + 2 days)") {
            try await db.runMaintenance(now: i.date(now.addingTimeInterval(2 * 86_400)), lastRun: now, maxPlaces: i.value(1))
        }
        try await run.step("compact()") { try await db.compact() }
        try run.finish()
    }
}
