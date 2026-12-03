import BrowserCore
import Foundation
import GRDB
@testable import Storage
import Testing

@Suite struct PrivacyReportTests {
    static let day: TimeInterval = 86_400

    func rows(_ database: AppDatabase) async throws -> Int {
        try await database.writer.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM trackerBlock") ?? 0 }
    }

    @Test func aggregatesDistinctTrackersAndSites() async throws {
        let database = try AppDatabase.inMemory()
        try await database.apply([
            .trackers(["a.example", "b.example"], site: "news.test", at: t0),
            // The same tracker on the same site and day again: one row.
            .trackers(["a.example"], site: "news.test", at: t0.addingTimeInterval(60)),
            .trackers(["a.example"], site: "shop.test", at: t0.addingTimeInterval(-Self.day)),
        ])
        #expect(try await rows(database) == 3)
        let report = try await database.privacyReport(now: t0)
        #expect(report.trackerCount == 2)
        #expect(report.siteCount == 2)
        #expect(report.trackers == [.init(name: "a.example", count: 2), .init(name: "b.example", count: 1)])
        #expect(report.sites == [.init(name: "news.test", count: 2), .init(name: "shop.test", count: 1)])
    }

    @Test func keepsThirtyDaysOnly() async throws {
        let database = try AppDatabase.inMemory()
        let days = Double(FixedChoices.privacyReportDays)
        try await database.apply([
            .trackers(["old.example"], site: "a.test", at: t0.addingTimeInterval(-days * Self.day)),
            .trackers(["kept.example"], site: "a.test", at: t0.addingTimeInterval(-(days - 1) * Self.day)),
        ])
        // Read: the old day is already left out.
        #expect(try await database.privacyReport(now: t0).trackers.map(\.name) == ["kept.example"])
        // Maintenance deletes it.
        _ = try await database.runMaintenance(now: t0, lastRun: nil)
        #expect(try await rows(database) == 1)
    }

    @Test func clearHistoryRemovesTheReport() async throws {
        let database = try AppDatabase.inMemory()
        try await database.apply([
            .trackers(["early.example"], site: "a.test", at: t0.addingTimeInterval(-7200)),
            .trackers(["late.example"], site: "a.test", at: t0),
        ])
        try await database.clearHistory(since: t0.addingTimeInterval(-3600))
        #expect(try await database.privacyReport(now: t0).trackers.map(\.name) == ["early.example"])
        try await database.clearHistory(since: nil)
        #expect(try await rows(database) == 0)
    }

    @Test func deletingAPageRemovesItsSite() async throws {
        let database = try AppDatabase.inMemory()
        try await database.apply([
            .trackers(["a.example"], site: "news.test", at: t0),
            .trackers(["a.example"], site: "other.test", at: t0),
        ])
        try await database.deleteHistory(for: URL(string: "https://www.news.test/story")!)
        #expect(try await database.privacyReport(now: t0).sites.map(\.name) == ["other.test"])
    }

    /// Trackers still buffered go with a clear, and trackers judged during a clear (blocked before
    /// it, recorded after it) never bring the cleared time back.
    @Test func bufferedAndLateTrackersNeverOutliveAClear() async throws {
        let database = try AppDatabase.inMemory()
        let recorder = HistoryRecorder(database: database, interval: .seconds(60), batchSize: 100)
        let blocked = Date()
        await recorder.recordTrackers(["buffered.example"], site: "a.test", at: blocked)
        try await recorder.clearHistory(since: nil)
        await recorder.recordTrackers(["late.example"], site: "a.test", at: blocked)
        await recorder.flush()
        #expect(try await rows(database) == 0)
        // Blocked after the clear: recorded.
        await recorder.recordTrackers(["new.example"], site: "a.test", at: Date().addingTimeInterval(1))
        await recorder.flush()
        #expect(try await rows(database) == 1)
    }

    /// Trackers blocked before a page of their site was deleted, judged after, never bring it back.
    @Test func lateTrackersNeverOutliveADeletedSite() async throws {
        let database = try AppDatabase.inMemory()
        let recorder = HistoryRecorder(database: database, interval: .seconds(60), batchSize: 100)
        let blocked = Date()
        try await recorder.deleteHistory(for: URL(string: "https://news.test/a")!)
        await recorder.recordTrackers(["late.example"], site: "news.test", at: blocked)
        await recorder.recordTrackers(["other.example"], site: "other.test", at: blocked)
        await recorder.flush()
        #expect(try await rows(database) == 1)
    }

    @Test func recordsThroughTheDatabaseWithTheSiteName() async throws {
        let database = try AppDatabase.inMemory()
        await database.recordBlockedTrackers(["a.example"], onHost: "WWW.News.test", at: Date())
        #expect(try await database.privacyReport().sites.map(\.name) == ["news.test"])
    }

    @Test func dayNumbersFollowTheCalendar() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let lateEvening = Date(timeIntervalSince1970: 1_800_000_000) // 2027-01-15 08:00 UTC = midnight in LA
        let day = PrivacyReportDay.number(for: lateEvening, calendar: calendar)
        #expect(PrivacyReportDay.number(for: lateEvening.addingTimeInterval(-1), calendar: calendar) == day - 1)
        #expect(PrivacyReportDay.firstKept(on: lateEvening, calendar: calendar) == day - FixedChoices.privacyReportDays + 1)
    }

    @Test func migratesFromTheLastReleaseSchema() async throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v15.closedSplitFocus")
        try AppDatabase.migrator.migrate(queue)
        let exists = try await queue.read { db in try db.tableExists("trackerBlock") }
        #expect(exists)
    }
}
