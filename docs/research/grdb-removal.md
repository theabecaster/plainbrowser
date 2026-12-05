# Replacing GRDB with Plain's own SQLite layer: plan

Status: done. Step 3 removed GRDB on 2026-12-04 (`own-sqlite-s3`); see docs/decisions.md, "PlainSQLite
replaces GRDB". The text below is the record as written.

Status: plan only, revision 4 (2026-12-03), against `dev` at `b428c630` (after the iCloud sync
merge). Nothing is built. GRDB 7.12.0 (`92a554cd`) is the reference. Sources: three code audits
(GRDB's source, Plain's call sites, `Sync.swift`), a platform/perf probe, and three Codex review rounds.

## Goal and bar

Drop Plain's only third-party dependency and own the database layer, with **zero behavior change**
and **file compatibility in both directions**: the new layer opens any file GRDB wrote, and a GRDB
build at or after `b428c630` opens and writes any file the new layer wrote. (Builds before the sync
merge already cannot write a migrated file; see "Found along the way".)

Value: control, no third-party code, faster clean builds, faster row decoding. Not a speed project:
the database is 1-5% of every budget (keystroke to suggestions 4.2 ms on device against 8.3; its
database call about 0.4 ms p50 at 100k pages; the tab-session read about 1.5 ms at launch). Expect
0.1-0.5 ms a keystroke and about 1 ms at launch. Measured on the Mac: decoding 100k rows by column
index 12 ms against 69 ms for GRDB's Codable `fetchAll`; 20k lookups 20 ms against 33-195 ms.

## The contract: what must stay exactly the same

### On-disk values
- **Dates:** TEXT `yyyy-MM-dd HH:mm:ss.SSS`, UTC, en_US_POSIX, as GRDB's `DateFormatter` writes them.
  SQL compares and sorts dates as text (about 30 sites, e.g. `Maintenance.swift:203`,
  `TabSessionWriter.swift:171`, upserts with `max(lastBlockedAt, excluded...)`), so a Date bound as
  REAL would silently sort before every TEXT. `localWins` compares stored dates for equality
  (`Sync.swift:913`), so **write then read must return the identical `Date` GRDB returns** (rounding
  vs truncation of sub-millisecond time is pinned by a step-0 test, not assumed). Decoding copies
  GRDB's parser (`SQLiteDateParser.swift`), including what it accepts (INTEGER/REAL as Unix seconds;
  `T` or space; more than 3 fraction digits, truncated; trigger-written `strftime('%Y-%m-%d
  %H:%M:%f','now')`) and what it rejects (a zone suffix on a date without time, time-only text,
  BLOBs). Characterized by an accept/reject table in step 0.
- **UUIDs:** uppercase `uuidString` TEXT wherever Plain writes them (`tab`, `tabWindow`, `closedTab`,
  `profile`, `downloadEntry`, sync record names, clear ids). Decoding also accepts a 16-byte BLOB
  and any-case text, as GRDB does.
- **Other values:** URL as `absoluteString` TEXT (decoded with `URL(string:)`, BLOB as UTF-8 too);
  Bool 0/1; Int raw-value enums as INTEGER; String enums as TEXT; JSON text; BLOBs (LZFSE reader
  copies, favicons, `NSKeyedArchiver` CKRecord system fields, sync JSON); Double strings in
  `setting`/`syncState`; `Date(timeIntervalSince1970: 0)` and `Date.distantPast` as bounds. Empty
  `Data` storage (NULL vs empty BLOB) pinned in step 0.
- **Migrations table** `grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY)`: same name and
  identifiers forever. Unknown applied identifiers are ignored, as today.
- **DDL:** a fresh install produces GRDB's `sqlite_master` byte for byte: declared types (`DATETIME`,
  `BOOLEAN`, `DOUBLE`), `AUTOINCREMENT` (and so `sqlite_sequence`; sync outbox revisions rely on
  never-reused ids), `<table>_on_<col>` index names, quoting, `uniqueKey(onConflict: .replace)`
  clauses, GRDB's FTS5 tables and sync triggers `__<fts>_ai/_ad/_au` (plain `AFTER UPDATE`, fires on
  any update) for `historySearch`, `tabSearch`, `readingListSearch` (production drops some by name,
  `HistorySearchIndex.swift:166,215-221`), and the 16 permanent `sync_*` triggers.

### Write semantics
- **Record `update` writes exactly the columns the record encodes**, minus the primary key, in table
  column order, never others. `HistoryPlace` does not encode `searchOrder`, which its triggers own
  (`HistorySearchIndex.swift:99,149`); writing it would corrupt the FTS mapping. The SET list
  decides which `AFTER UPDATE OF` triggers fire: the history index triggers and the sync triggers
  (`sync_tab_au`, `sync_reading_au`, ...), so it also decides what sync marks as changed. A
  changed-columns-only update would change what syncs: not allowed here.
- **Upsert** is `INSERT ... ON CONFLICT DO UPDATE SET <each encoded non-key column> =
  excluded.<col>` with no conflict target, stepped to completion; never `INSERT OR REPLACE`
  (REPLACE changes the rowid and skips delete triggers, corrupting `tabSearch`).
- **save** = update (as above), insert when no row changed. `update` on a missing row throws
  `recordNotFound` today: keep the outcome for each caller.
- **insert** lists every encoded column, NULLs included; row id from `sqlite3_last_insert_rowid`.
- **Query-builder edge cases** reproduce GRDB's SQL exactly: `== nil` is `IS NULL`; an empty
  `contains` is the always-false/always-true literal GRDB emits (so the profile cleanup
  `id NOT IN ()` keeps deleting every profile row, `TabSessionWriter.swift:238`); a NULL key in
  `deleteOne(key:)`/`filter(key:)` touches nothing; `fetchCount` with `LIMIT` wraps a subquery.
- `changesCount` (`sqlite3_changes`) drives control flow (`History.swift:129,193`, `Sync.swift:417`).
- `execute(sql:)` runs **every statement in the string** by walking SQLite's tail pointer (trigger
  scripts in `HistorySearchIndex.swift:141`); named (`:frecency`) and positional arguments are
  validated as GRDB does; a failed statement is reset and leaves nothing bound.

### Connections and transactions
- Every connection, as it opens and before any statement: `SQLITE_DBCONFIG_DQS_DDL/DML = 0`, extended
  result codes, `PRAGMA foreign_keys = ON` (the `readingListCopy` cascade), `synchronous = NORMAL`,
  and the **`plain_sync_tracking()` function** (`SQLITE_UTF8` only, not deterministic, not
  `DIRECTONLY`, returns 0/1 from the database's shared `SyncFlags`). Registered on the writer, every
  reader and in-memory connections, before migrations. Never set `trusted_schema = OFF` or
  `recursive_triggers = ON`.
- Writer: `READWRITE|CREATE`, WAL, no busy handler. Readers: up to 5, opened lazily, 10 s busy
  timeout. Opening readers read-only on a WAL file whose `-wal`/`-shm` are gone is what GRDB's
  `grdb_issue_102` create/drop works around; the replacement keeps that behavior or opens readers
  `READWRITE` with `PRAGMA query_only = 1`, decided by a step-0 test.
- Writes: `BEGIN IMMEDIATE` ... `COMMIT`, `ROLLBACK` on throw (rollback ignores cancellation), first
  error rethrown. Plain never nests a transaction (verified: no savepoint use), so no savepoints.
- Reads: a reader in `BEGIN DEFERRED` ... `COMMIT`, one snapshot per block (`addressBarCandidates`,
  `syncSnapshot`, `payload`, `localWins`, `readsFirstIndex`). Statements outside a transaction cost
  about 2x, another reason to keep this.
- `writeWithoutTransaction` for `VACUUM`, `wal_checkpoint(TRUNCATE)` (throws on BUSY, as now) and
  `PRAGMA optimize`.
- **Schema and statement caches** follow GRDB: `tableExists` and schema metadata are cached per
  connection and cleared on DDL and when a read's `schema_version` differs from the last one seen,
  so a warm reader sees the background index move finish (`HistorySearchIndex.swift:249`).
  Statements use `sqlite3_prepare_v3` (SQLite re-prepares on schema change); per-statement metadata
  (written tables, below) is recomputed when SQLite re-prepares.
- In-memory databases (tests, previews, isolated runs, profiles without a folder): one connection;
  reads under `PRAGMA query_only = 1` in a deferred transaction, as `DatabaseQueue` does.
- **Synchronous bootstrap:** `AppDatabase.inMemory()` and the initializer migrate and read
  synchronously today (`AppDatabase.swift:67,76`). The layer keeps a private synchronous path used
  only during construction, before the database is shared; no async executor is ever blocked.

### Concurrency and cancellation
- Each connection has one serial owner (Apple's SQLite is `THREADSAFE=2`; opened `NOMUTEX`). Closures
  are synchronous and run on that owner; `Database` is not Sendable and never escapes; results are
  `Sendable`.
- Cancellation, as GRDB: a task cancelled before its turn throws `CancellationError` without
  touching the database. A cancel during the closure latches a per-operation flag and calls
  `sqlite3_interrupt`; from then every statement, including `COMMIT`, throws `CancellationError`
  (except `ROLLBACK` and `query_only` toggles), and the transaction rolls back. The flag and the
  cancellation handler are scoped to the operation and removed under the owner's lock before the
  connection serves the next operation, so a late cancel never interrupts someone else's work.
  `SQLITE_INTERRUPT` maps to `CancellationError` only when the operation's flag is set; other
  `SQLITE_ABORT`s stay errors. Relied on by `BrowserImporter.swift:52-53`, `Import.swift:124`,
  `SearchIndexTests.swift:206-213`, `docs/decisions.md:4080`. Writer chains stay in unstructured
  tasks, uncancellable.
- The `applying`/`tracking` sync flags are per database and rely on one writer running one write at a
  time (`Sync.swift:192-196`); the writer stays strictly serial, `writeWithoutTransaction` included.

### Observation and callbacks
- **Change detection matches GRDB's:** an observer fires only when rows actually changed in a
  committed transaction. Per-row changes come from `sqlite3_update_hook` (triggers included; every
  observed table is a rowid table). `DELETE` without `WHERE` skips the update hook (truncate
  optimization), so the authorizer returns `SQLITE_IGNORE` on `SQLITE_DELETE` for observed tables,
  which disables it; cached statements are re-prepared when the set of observed tables changes.
- **Delivery after commit, not in the commit hook:** the commit hook only records "pending"; the
  writer runs the callbacks after `COMMIT` returns successfully and before it takes the next
  operation. A failed `COMMIT` or a rollback discards them.
- **Two kinds of callback, kept apart:** row-change observers fire only when a committed
  transaction changed rows in their tables. `afterNextTransaction` (`SiteSettings.swift:252`) fires
  on **every successful commit, including one that changed no rows**: clearing an already empty
  permissions table must still bump `permissionClears`, or a pending permission answer
  (`ShellUI/SiteStores.swift:57-64`) survives the clear.
- **No lost updates:** an observation registers with the writer first (serialized with writes), then
  fetches its initial value; a commit that lands while any fetch is in flight bumps a dirty
  generation, which schedules one more fetch after the current one. Bursts may coalesce, as today.
- `favoritesChanges()`: initial value, then a value after commits that changed `favorite`,
  duplicates removed, ends on cancel. `syncOutboxChanges()`: initial value, then after every commit
  that changed `syncOutbox` (including `INSERT OR REPLACE` that keeps the count), **no** duplicate
  removal, only counts above 0, ends on cancel.

### Memory
- On a memory warning or entering background, GRDB closes idle readers, releases SQLite memory on the
  writer and clears statement and schema caches. Storage cannot import UIKit, so `AppDatabase` gets
  `releaseMemory()`, called by the app for the main and every open profile database. Raw SQL that
  GRDB ran uncached stays uncached unless a perf test shows a gain, so cached statements do not
  grow; memory is measured after mixed workloads (the `memoryMB` gate).

## Design

All inside `Storage`, folder `Sources/Storage/SQLite/`, internal; no public type leaks.

- `SQLiteConnection` (final class, not Sendable): handle, open flags, setup, statement cache keyed by
  SQL (reset after every use: `OMIT_AUTORESET`), schema cache, authorizer, update/commit/rollback
  hooks, pending callbacks, custom function registration, cancellation flag.
- `Database`: the closure parameter, the API subset Plain uses: `execute(sql:arguments:)`,
  `cachedStatement(sql:)`, `makeStatement(sql:)`, `changesCount`, `totalChangesCount`,
  `lastInsertedRowID`, `tableExists`, `afterNextTransaction`, typed fetches (`fetchAll/One/Set` and
  cursors for Int, Int64, Double, Bool, String, Data, Date, UUID), and `Row`.
- **Failure behavior stays per site:** record decoding and typed fetches **throw** on an invalid
  non-NULL value (bad UUID, date or enum raw value) and on NULL into a non-optional, as GRDB's
  Codable path does; callers recover with `try?` (e.g. `ShellUI/EngineTabs.swift:640`). `Row`
  subscripts trap, as `row["x"]` does today. Coercion follows GRDB per path: cursor/fast-path reads
  use `sqlite3_column_*` conversions, copied-row strict reads use GRDB's stricter rules (Bool
  differs). Probed in step 0. No production code inspects `DatabaseError` codes or
  `RecordError.recordNotFound` (verified), so neither is recreated; outcomes are.
- **Row lifetimes:** `fetchAll`/`fetchOne` return owned copies (`HistoryPlace.rebuild` keeps fetched
  rows while running more statements, `History.swift:95-126`); cursor rows are borrowed, and a
  cursor resets its statement on early exit, error or destruction (address search breaks early).
  Strings bind and decode by byte length, so embedded NULs survive.
- `DatabasePool` (writer + lazy readers, each on its own serial queue) and `InMemoryDatabase` behind
  one internal `DatabaseWriter` protocol: async `read`, `write`, `writeWithoutTransaction`, plus the
  private synchronous bootstrap.
- `Migrator`: ordered `(identifier, body)`, `grdb_migrations`, per migration `foreign_keys = OFF`,
  `BEGIN IMMEDIATE`, body, record identifier, `PRAGMA foreign_key_check` (throws on a row),
  `COMMIT`, `foreign_keys = ON` in a `defer`. `migrate(upTo:)` and `appliedMigrations` for tests.
  Bodies are raw SQL equal to GRDB's output; v2 keeps calling today's `HistoryPlace.recordVisit`.
- **Records:** no Codable-based persistence and no GRDB protocols. Public `Codable` conformances
  and explicit JSON formats (window splits, custom engine, selectors) stay as they are. Each record
  has its column list as a constant, an `init(row:)` by column index, and static
  insert/update/upsert SQL generated from that list (the encoded-column rule in one place). UPDATE
  SET lists follow the table's physical column order, as GRDB's do; `SELECT` projections follow the
  record's list. Every query that produces records is inventoried and gets an explicit projection:
  no `*` or `tab.*` stays (`Tabs.swift:274`, `ReadingList.swift:120,133`), because declaration order
  and physical order differ (`ClosedTabRecord`'s split columns were appended by later migrations).
  `HistoryPlace.recordVisit`'s projection must work on a v1-era table, since migration v2 runs it.
  The GRDB conformances disappear; nothing outside Storage uses them (verified); `AppDatabase`'s
  public API is unchanged.
- **Query builder goes:** about 120 call sites (Storage plus `Sync.swift`) become SQL in statements,
  copied from what GRDB generates (captured in step 0), not rewritten by hand: `isArchived == false`
  stays `"isArchived" = 0` (index use, `Tabs.swift:224`) while raw SQL keeps its truthiness tests;
  LIMIT/OFFSET stay literals; no tie-breaker is added to `ORDER BY`s that have none
  (`Favorites.swift:24`, `Tabs.swift:256`); collations unchanged. Query plans are compared.

## How we prove no regression

The oracle is today's code, captured before anything changes: rewritten layers are never compared
only with each other.

1. **Step 0, on GRDB, lands first:**
   - **SQL capture (test-only harness, no production change):** GRDB's public
     `Database.trace(options:)` (wraps `sqlite3_trace_v2`) is attached through `database.writer`
     after `AppDatabase.inMemory()` returns, per labeled scenario; migrations are captured
     separately on a test-made `DatabaseQueue` running `AppDatabase.migrator`, one capture per
     identifier. Trace events carry SQL text and expanded SQL, not typed bindings or call sites, so
     scenarios are labeled and argument types come from the encoding probes and `typeof()` dumps.
     Step 1 copies the query builder's and records' SQL from this inventory.
   - **SQL gate for steps 1 and 2:** application statements must keep the same predicates,
     ordering, limits, encoded column sets and bindings, and the same query plans; text differences
     are allowed only from an explicit allowlist (wildcard projections expanded to column lists,
     GRDB housekeeping such as schema introspection, `grdb_issue_102`, savepoints). Schema SQL
     (`sqlite_master`) has its own exact-equality gate.
   - **Scenario transcripts:** a suite drives every public `AppDatabase`/`Storage` API from a
     coverage checklist (history, favorites, tabs and session diffs, archive, closed tabs, reading
     list, site settings, downloads, favicons, privacy report, input history, settings, import,
     maintenance, sync tracking/apply/outbox, profiles) and records return values or errors, then a
     normalized dump of the touched tables with `typeof()` per column. Normalization, decided
     before the goldens are written: generated UUIDs and SQLite-clock timestamps are mapped to
     stable placeholders and checked relationally (ordered, inside the run's window). Swift-clock
     dates the code makes itself (history clears, `History.swift:219,237`, which also reach clear
     records and the outbox, `Sync.swift:313-320`) are normalized the same way, and scenario dates
     stay away from clear boundaries. Rows whose insert order comes from Dictionary/Set iteration
     (`TabSessionWriter.swift:222-227`, `SiteSettings.swift:146`, `PrivacyReportRows.swift:16`)
     get hidden rowids and outbox revisions that differ run to run, so they compare by an identity
     map (natural key to rowid, followed through every reference and every later scenario step),
     not by rowid; outbox revisions are asserted by behavior (fresh, never reused, stale
     acknowledgements ignored, `Sync.swift:560-565`), not by value; JSON compares semantically; order is kept wherever
     behavior depends on it (closed-tab stack, favorites positions, archive order). Production
     code is not changed to make tests stable; time-dependent paths use the existing clock seams.
   - **Observations** are tested with controlled barriers (a write, then await the value), never as
     raw emission transcripts, because coalescing is allowed.
   - **Golden schema:** `sqlite_master` (type, name, tbl_name, sql) and `grdb_migrations` of a fresh
     database.
   - **Fixtures:** the current-schema `.sqlite` file is written through `AppDatabase` (every table, edge values: odd milliseconds, sub-ms times, far dates, nils, empty
     strings and Data, unicode and emoji, URLs with fragments/user info/percent escapes/IDN), and
     old schemas (v1 populated, v4, v11, v12 mid-move with `historySearch` present, v15 pre-sync),
     which `AppDatabase` cannot make (it always migrates fully): a standalone GRDB writer runs
     `AppDatabase.migrator.migrate(upTo:)` and seeds each era's own columns with raw SQL (today's
     `HistoryVisit` encodes `kind`, which v1 lacks). Mid-move needs a history larger than
     `searchIndexInlineLimit` so v12 takes its background branch. Each file is checkpointed
     (TRUNCATE) and closed before it is checked in.
   - **Migration checkpoints:** the schema after each identifier, in registration order (not
     sorted: `v16.siteHiddenItems`, `v16.trackerBlock`, `v16.historyImport`, `v16.sync`), so dropped
     objects (`darkPagesOff`, GRDB's `__historySearch_au`), v2's data loop, v12's size-dependent
     branch and GRDB's FTS `rebuild` are all compared, not only the final schema.
     These GRDB-written files stay checked in after GRDB is gone, so the GRDB-to-new direction is
     tested forever.
   - **Probes:** date write/read round trips (rounding), the date parser accept/reject table, empty
     Data, strings with embedded NULs, Double edges, UUID case, invalid non-NULL values per type
     through records, copied rows and cursors, reader open after TRUNCATE checkpoint with the WAL
     gone.
2. **Step 1, the port, still on GRDB:** an internal API shaped like the design (`Database`,
   `DatabaseWriter`, `Migrator`, hand-written records, SQL instead of the query builder) implemented
   as a thin adapter over GRDB, **including observation** (registration with a fetch closure,
   optional dedup, cancellation and error completion, backed by `ValueObservation` here) so step 2
   really changes only `SQLite/`. Every Storage file, `Sync.swift` and the tests move to it. This
   is the riskiest edit by volume; the step-0 transcripts and goldens must match.
   - **Encoding oracle:** frozen, test-only copies of today's GRDB record types (same Codable keys,
     UUID strategies, `didInsert`) live in the test target through step 2. A differential test
     writes the same values through a reference record on a separate GRDB connection and through
     the new hand-written record, then compares the encoded column sets, `typeof()` and stored
     values, and returned ids. Removed in step 3 with GRDB.
   Shippable alone.
3. **Step 2, the backend swap:** only `SQLite/` changes. Gates: the step-0 transcripts, schema
   golden and fixtures; contract tests (cancellation before, during, between statements, at
   `COMMIT`, while queued and across connection handoff; rollback on throw; failed `COMMIT`; read
   snapshot across a concurrent write; warm reader across the final index-move batch;
   `afterNextTransaction` ordering and firing on an empty commit (clear empty permissions between
   taking a mark and submitting an answer: the answer is discarded); both observations: initial, insert, `DELETE` without `WHERE`,
   count-preserving `INSERT OR REPLACE`, commit during initial fetch, commit during an in-flight
   fetch, dedup only for favorites, end on cancel; sync triggers mark only when tracking and not
   applying; a trigger write without the function fails; outbox ids never reused; multi-statement
   `execute`; schema invalidation; memory release then reuse). **Cross-open** with GRDB kept in the
   test target only (registering `plain_sync_tracking` in its `prepareDatabase`): files written by
   either side open in the other, then **write to every trigger table** and run FTS searches and
   integrity checks.
   - **FTS integrity** for every index, in its own identity: `historySearch` and
     `readingListSearch` keyed by integer primary key, `tabSearch` by the hidden rowid of a
     UUID-keyed table, `historyRanked`/`historyLead` by `searchOrder`. Checks are FTS5's
     `integrity-check` with `rank = 1` (external content compared, as
     `SearchIndexTests.swift:175` does) plus MATCH results after insert, update and delete; the
     mid-move state is its own case (the ranked index is partial by design).
   - The new-to-GRDB direction (rollback) is tested only during step 2; GRDB leaves the test target
     in step 3, after the device rollback check.
4. **Step 3, removal:** GRDB leaves `Package.swift` (Storage, StorageTests, CloudSyncTests),
   `Package.resolved` (copied by `ci_scripts/ci_post_clone.sh:25`); docs updated.
5. **Suites at every step** (and the device perf gate before every landing): StorageTests (incl. `SyncStorageTests`, `SyncTrackingCostTests`),
   CloudSyncTests, SystemIntegrationTests (`SystemSyncTests`), BrowserImportTests, and the FeatureUI/
   ShellUI/WebEngine suites that open in-memory databases.
6. **Perf at steps 1 and 2:** `OmniboxPerformanceTests` (p95 < 16 ms at 100k),
   `TabSessionPerformanceTests`, `ImportTests:306`, `SyncTrackingCostTests`, `PLAIN_CURVES=1
   ComplexityCurveTests` (query plans unchanged, file size), and the device perf gate
   (`suggestionsMs`, `launchMs`, `searchFieldMs`, `lastTabMs`, `memoryMB`).
7. **Device upgrade check at step 2:** install over the Duo's existing data with sync on; check
   history search, tabs and splits, closed tabs, archive search, favorites and widget, reading list
   offline copies, site settings, downloads, Privacy Report, profiles, and a sync push and pull.
   Then install the last GRDB build over it and repeat the writes (rollback).

## Work order (each step lands on `dev` only when green; each gets one Codex code review; the
## device perf gate runs before every landing, as AGENTS.md requires)

| Step | What | Size | Gate |
|---|---|---|---|
| 0 | Transcripts, goldens, fixtures, probes, SQL capture on GRDB | tests only | Suites in 5, device perf gate |
| 1 | Internal API (incl. observation) as an adapter over GRDB; port Storage, `Sync.swift`, tests; reference records | ~5,500 lines touched | 5, transcripts, SQL gate, encoding oracle, perf (6) |
| 2 | Hand-written SQLite backend + contract and cross-open tests | ~2,000-3,000 new lines incl. tests (not a cap) | 5, 6, contract, cross-open, SQL gate, device check (7) |
| 3 | Remove GRDB and the reference records; docs (`decisions.md` entry superseding "GRDB for storage", `architecture.md`, `plan.md`, comments) | small | Clean build, suites in 5, device perf gate |

Each step is one worktree and one implementer (Opus, medium effort), the lead runs the gates;
step 1 may split into two lanes by file (history and search; tabs, sync and the rest) after the
API lands.

## Found along the way (not part of this change)

- **Rollback to pre-sync builds is already broken.** `v16.sync` stores 16 permanent triggers that
  call `plain_sync_tracking()`; builds before `b428c630` do not register it, so on a migrated file
  they fail most writes ("no such function"): visits, history deletes, tab saves (retried forever),
  favorites, reading list. Matters if a TestFlight tester goes back to an older build. Fix option:
  create the triggers as TEMP triggers on the writer at open and drop the permanent ones in a new
  migration.
- Profile databases never run daily maintenance.
- `ProfileDatabases.remove` deletes a profile's folder while its pool is open.
- `catch is CancellationError` at `Import.swift:178` cannot fire (unstructured task).
- iOS's SQLite page cache is 128 pages (512 KiB) per connection against 2000 on the Mac where perf
  tests run; raising `cache_size` on iOS is a later perf change with device numbers.
- `PRAGMA synchronous = NORMAL` is already Apple's WAL default.
