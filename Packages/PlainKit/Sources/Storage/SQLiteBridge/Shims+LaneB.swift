import BrowserCore
import Foundation
import GRDB
import PlainSQLite

// Lane B's cross-lane forwarding overloads. Lane B owns Tabs, TabSessionWriter, Favorites,
// ReadingList, Favicons, Downloads, SiteSettings, SettingsStore and Sync.
//
// Step 1 only (docs/research/own-sqlite-design.md, section 9, "Bridge lifecycle"). Close-out X
// deletes this file.
//
// Rules:
// - Porting a cross-lane function: change it to take `PlainSQLite.Database`, then add here a
//   forwarding overload that takes `GRDB.Database` and calls the new one with `db.plain`, so the
//   other lanes' unported callers compile unchanged.
// - Calling an unported function from ported code: `f(…, in: db.grdb)` with `// BRIDGE` on the line.
// - Each lane edits only its own Shims file and its own source files.
//
// What is left, now that lanes M, A and B are all ported: only forms that tests in lane A's files
// still call with `db.grdb` (marked `// BRIDGE` there). Storage's own code calls the PlainSQLite
// forms directly.
// - `AppDatabase.favoriteMatches(_:limit:in:)`: ImportTests.
// - `AppDatabase.readingListMatches(_:limit:in:)`: OmniboxPerformanceTests.
// - `TabSessionWriter.apply(_:written:archiveLimit:in:)`: ComplexityCurveTests.

extension AppDatabase {
    static func favoriteMatches(
        _ text: String, limit: Int = FixedChoices.favoriteMatchLimit, in db: GRDB.Database
    ) throws -> [PageCandidate] {
        try favoriteMatches(text, limit: limit, in: db.plain)
    }

    static func readingListMatches(_ query: HistoryQuery, limit: Int, in db: GRDB.Database) throws -> [PageCandidate] {
        try readingListMatches(query, limit: limit, in: db.plain)
    }
}

extension TabSessionWriter {
    static func apply(
        _ batch: [TabChange], written: TabSession?, archiveLimit: Int, in db: GRDB.Database
    ) throws -> WriteResult {
        try apply(batch, written: written, archiveLimit: archiveLimit, in: db.plain)
    }
}
