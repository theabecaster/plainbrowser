import BrowserCore
import GRDB
import PlainSQLite

// Lane A's cross-lane forwarding overloads. Lane A owns History, HistoryRecorder, InputHistory,
// PrivacyReportRows, Import and Maintenance.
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
// What is left, now that lanes M, A and B are all ported (Sync calls `InputHistory.delete`,
// `rebuildPlaces` and `afterBufferedWrites` in their PlainSQLite forms directly):
// - `AppDatabase.historyMatches(_:limit:firstIndex:in:)`: SearchIndexTests (M's tests).

extension AppDatabase {
    /// For SearchIndexTests (lane M), which reads the address bar's query inside GRDB closures.
    static func historyMatches(
        _ query: HistoryQuery, limit: Int, firstIndex: Bool = false, in db: GRDB.Database
    ) throws -> [PageCandidate] {
        try historyMatches(query, limit: limit, firstIndex: firstIndex, in: db.plain)
    }
}
