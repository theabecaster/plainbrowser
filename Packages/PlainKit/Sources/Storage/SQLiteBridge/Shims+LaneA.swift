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
// Lane A's functions called from another lane's file (grep of the `db`-taking functions, 2026-12-04):
// - `InputHistory.delete(url:in:)` (InputHistory): Sync (B).
// - `AppDatabase.rebuildPlaces(_:in:)` (History): Sync (B).
// - `HistoryRecorder.afterBufferedWrites(_:)` (HistoryRecorder): Sync (B). Its closure takes a
//   writer, not a `Database`: porting it keeps a `GRDB.DatabaseWriter` form here (the recorder
//   holds both through `StorageWriters`) until lane B has ported Sync's caller.
// - `HistoryPlace.searchableAddress(_:)` (History): HistoryRecords (M), Favorites, ReadingList and
//   Sync (B). No database parameter, so porting never changes it.
// Not cross-lane today, though the design listed them: `InputHistory.*` and `PrivacyReportRows.*`
// from Tabs, TabSessionWriter or Sync (only `InputHistory.delete` from Sync, above).
