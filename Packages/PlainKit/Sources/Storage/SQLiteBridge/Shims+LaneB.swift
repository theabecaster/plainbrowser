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
// Lane B's functions called from another lane's file (grep of the `db`-taking functions, 2026-12-04):
// - `AppDatabase.favoriteMatches(_:limit:in:)` (Favorites): History (A).
// - `AppDatabase.readingListMatches(_:limit:in:)` (ReadingList): History (A).
// - `SyncSchema.recordHistoryClear(url:from:to:in:)` (Sync; kept there as an extension when
//   `SyncSchema` moved to lane M's file): History (A).
// - `AppDatabase.historyClears(in:)` (Sync): History (A).
//
// Also here until the other lanes land:
// - `HistoryRecorder.afterBufferedWrites(on:_:)`: Sync's caller is ported and hands a PlainSQLite
//   writer's closure, while lane A's `afterBufferedWrites` still takes a GRDB-writer closure.
// - `TabSessionWriter.apply(_:written:archiveLimit:in:)`: ComplexityCurveTests (A) calls it.

extension AppDatabase {
    static func favoriteMatches(
        _ text: String, limit: Int = FixedChoices.favoriteMatchLimit, in db: GRDB.Database
    ) throws -> [PageCandidate] {
        try favoriteMatches(text, limit: limit, in: db.plain)
    }

    static func readingListMatches(_ query: HistoryQuery, limit: Int, in db: GRDB.Database) throws -> [PageCandidate] {
        try readingListMatches(query, limit: limit, in: db.plain)
    }

    static func historyClears(in db: GRDB.Database) throws -> [SyncedHistoryClear] {
        try historyClears(in: db.plain)
    }
}

extension SyncSchema {
    static func recordHistoryClear(url: String?, from: Date?, to: Date, in db: GRDB.Database) throws {
        try recordHistoryClear(url: url, from: from, to: to, in: db.plain)
    }
}

extension TabSessionWriter {
    static func apply(
        _ batch: [TabChange], written: TabSession?, archiveLimit: Int, in db: GRDB.Database
    ) throws -> WriteResult {
        try apply(batch, written: written, archiveLimit: archiveLimit, in: db.plain)
    }
}

extension HistoryRecorder {
    /// `afterBufferedWrites` for a ported caller: `operation` runs on `writer`, the PlainSQLite
    /// handle on the same database, at the same place in the history writer's chain. Lane A's
    /// ported `afterBufferedWrites` replaces this at close-out.
    func afterBufferedWrites(
        on writer: any PlainSQLite.DatabaseWriter,
        _ operation: @escaping @Sendable (any PlainSQLite.DatabaseWriter) async throws -> Void
    ) async throws {
        try await afterBufferedWrites { (_: any GRDB.DatabaseWriter) in try await operation(writer) }
    }
}
