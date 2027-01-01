import BrowserCore
import Foundation
import PlainSQLite

/// The Privacy Report's stored rows: one per day, site and tracker (`Schema.trackerBlock`).
/// Written only through `HistoryRecorder` (`HistoryChange.trackers`), so clears run in order
/// with them.
enum PrivacyReportRows {
    static func record(_ trackers: [String], site: String, at date: Date, in db: Database) throws {
        let day = PrivacyReportDay.number(for: date)
        let statement = try db.makeStatement(sql: """
            INSERT INTO \(Schema.trackerBlock) (day, site, tracker, lastBlockedAt) VALUES (?, ?, ?, ?)
            ON CONFLICT(day, site, tracker) DO UPDATE SET lastBlockedAt = max(lastBlockedAt, excluded.lastBlockedAt)
            """)
        for tracker in Set(trackers) {
            try statement.execute(arguments: [day, site, tracker, date])
        }
    }

    static func delete(site: String, in db: Database) throws {
        try db.execute(sql: "DELETE FROM \(Schema.trackerBlock) WHERE site = ?", arguments: [site])
    }

    static func prune(now: Date, in db: Database) throws {
        try db.execute(
            sql: "DELETE FROM \(Schema.trackerBlock) WHERE day < ?", arguments: [PrivacyReportDay.firstKept(on: now)]
        )
    }

    static func summary(now: Date, in db: Database) throws -> PrivacyReportSummary {
        let first = PrivacyReportDay.firstKept(on: now)
        let trackers = try Row.fetchAll(db, sql: """
            SELECT tracker, count(DISTINCT site) AS n FROM \(Schema.trackerBlock) WHERE day >= ?
            GROUP BY tracker ORDER BY n DESC, tracker ASC
            """, arguments: [first]).map { PrivacyReportSummary.Entry(name: $0[0], count: $0[1]) }
        let sites = try Row.fetchAll(db, sql: """
            SELECT site, count(DISTINCT tracker) AS n FROM \(Schema.trackerBlock) WHERE day >= ?
            GROUP BY site ORDER BY n DESC, site ASC
            """, arguments: [first]).map { PrivacyReportSummary.Entry(name: $0[0], count: $0[1]) }
        return PrivacyReportSummary(trackerCount: trackers.count, siteCount: sites.count, trackers: trackers, sites: sites)
    }
}

extension AppDatabase {
    /// The last `FixedChoices.privacyReportDays` days of the report, after the trackers the
    /// history writer still holds are written.
    public func privacyReport(now: Date = Date()) async throws -> PrivacyReportSummary {
        await historyRecorder.flush()
        return try await writer.read { db in try PrivacyReportRows.summary(now: now, in: db) }
    }

    /// One value now and one after every change to the report's rows, from any window or writer.
    /// Ends when the consuming task is cancelled.
    public func privacyReportChanges() -> AsyncStream<Void> {
        let observation = writer.observe(tracking: [Schema.trackerBlock], removeDuplicates: false) { _ in true }
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task {
                do {
                    for try await _ in observation { continuation.yield() }
                } catch {}
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func recordBlockedTrackers(_ trackers: [String], onHost host: String, at date: Date = Date()) async {
        await historyRecorder.recordTrackers(trackers, site: PrivacyReportSite.name(forHost: host), at: date)
    }
}
