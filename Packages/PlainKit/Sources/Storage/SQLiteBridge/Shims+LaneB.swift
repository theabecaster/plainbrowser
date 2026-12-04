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
