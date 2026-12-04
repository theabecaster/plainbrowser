import Foundation
import GRDB
import PlainSQLite

// Lane M's cross-lane forwarding overloads. Lane M owns Schema, HistorySearchIndex, SyncSchema,
// HistoryRecords and GRDBMigrator (bridge calls only).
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
// Lane M's functions called from another lane's file (grep of the `db`-taking functions, 2026-12-04):
// - `HistoryPlace.recordVisit(url:title:at:weight:in:)` (HistoryRecords): History (A), Sync (B),
//   GRDBMigrator (M).
// - `HistoryIndexState.readsFirstIndex(_:)` (HistorySearchIndex): History (A).
// - `HistorySearchIndex.isMoving(in:)` (HistorySearchIndex): AppDatabase (F/X).
// - `SyncFlags.register(in:)` (SyncSchema): AppDatabase's `prepareDatabase` (F/X).
// - `AppDatabase.readSyncTracking(_:)` (SyncSchema): AppDatabase (F/X).
// Called from GRDBMigrator only (M): `HistorySearchIndex.create/assignOrder/finishIfDone`,
// `SyncSchema.create`. Not a cross-lane call today, though the design listed it:
// `HistorySearchIndex.create` from Sync.
//
// Lane M calls in other lanes (no database parameter, so no shim): `HistoryPlace.searchableAddress`
// (History, A).

extension HistoryPlace {
    static func recordVisit(url: URL, title: String?, at date: Date, weight: Double = 1, in db: GRDB.Database) throws {
        try recordVisit(url: url, title: title, at: date, weight: weight, in: db.plain)
    }
}

extension HistoryIndexState {
    func readsFirstIndex(_ db: GRDB.Database) throws -> Bool {
        try readsFirstIndex(db.plain)
    }
}

extension HistorySearchIndex {
    static func isMoving(in db: GRDB.Database) throws -> Bool {
        try isMoving(in: db.plain)
    }
}

extension SyncFlags {
    func register(in db: GRDB.Database) {
        register(in: db.plain)
    }
}

extension AppDatabase {
    static func readSyncTracking(_ db: GRDB.Database) throws -> Bool {
        try readSyncTracking(db.plain)
    }
}
