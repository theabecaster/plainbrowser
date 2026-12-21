# Plain's own SQLite layer: design

Status: done. Step 3 removed GRDB on 2026-12-04 (`own-sqlite-s3`); see docs/decisions.md, "PlainSQLite
replaces GRDB". The text below is the record as written.

Status: revision 4 (lane C's deviations C1-C11 recorded under "Deviations from the plan"), written for `docs/research/grdb-removal.md` (plan revision 4). Revisions 2
and 3 fix the findings of review rounds 1 and 2; the review notes at the end say what changed and
why.

## Changes since revision 2

**Step 0 (S0 is already in progress; forward these):**
1. **Capture through a raw `sqlite3_trace_v2`, not GRDB's `db.trace`.** `HarnessBackend` installs
   `sqlite3_trace_v2(db.sqliteConnection, SQLITE_TRACE_STMT, …)` itself. For each statement it
   records:
   - `sql`: `sqlite3_sql`, the unexpanded text;
   - `expanded`: `sqlite3_expanded_sql`, byte for byte, with no trimming;
   - `parameterNames`: `sqlite3_bind_parameter_name` for `1…sqlite3_bind_parameter_count`, with
     nil for `?`;
   - `readonly`: `sqlite3_stmt_readonly`.

   `-- TRIGGER` lines (the `X` argument starting with `--`) are kept as trigger markers.
2. **Reconstructed arguments are supplementary.** The lexer alignment of `sql` against `expanded`
   stays, but its output is renamed `decodedArguments` and is no longer the gate's source of
   truth. Section 8 explains why GRDB-era bindings cannot be captured losslessly.
3. **Dumps are lossless witnesses.** Every dump cell stores `typeof`, plus:
   - REAL as the hex of the Swift `Double.bitPattern`;
   - TEXT as the hex of its UTF-8 bytes (read with `sqlite3_column_bytes`, so NULs survive);
   - BLOB as hex;
   - INTEGER as a decimal.

   Results recorded in transcripts use the same encoding.

4. **Ambiguous bound inputs need an exact witness** (revision 4; section 8). A value is ambiguous
   when it is a REAL whose shortest round-trip form has more than 15 significant digits, or a TEXT
   or BLOB containing a NUL byte.
   - Scenarios declare every input they pass to the API through `ScenarioInputs` (`.real`, `.text`,
     `.blob`, …).
   - An input that is ambiguous may reach a bound argument only if the scenario also declares a
     witness: a stored cell (table, row key, column) or a result path whose exact value (bits or
     bytes) equals the input.
   - `ScenarioInputCheck` enforces this and fails the scenario otherwise.
   - It also flags every captured REAL argument whose `decodedArguments` text has 15 significant
     digits (a possibly cut production-computed double) and every TEXT argument that ends at a NUL.
     A flagged position needs a witness, or an entry with a reason in
     `Goldens/lossy-positions.json`, which the lead reviews.

**Rest of the design:**
4a. Revision 4: GRDB writers are wrapped by one frozen adapter, `GRDBWriterAdapter`, built through
    two concrete initializers: `init(pool: GRDB.DatabasePool)` and `init(queue: GRDB.DatabaseQueue)`.
    Each captures the concrete writer's `releaseMemory` in a closure, because GRDB 7.12 has
    `releaseMemory()` only on the concrete types (section 7). F covers both construction paths,
    `open` and `inMemory()`.
5. Reader acquisition re-checks availability atomically when the waiter registers. A deterministic
   test covers a release between the two phases (section 2).
6. From C onward, a lossless typed binding tap in `PlainSQLite` records every binding (section 8).
   - **S0 to step 1** (revision 4): the SQL shape is validated first, against an allowlist pair
     with a declared parameter mapping.
   - Then **S0's own SQL** is re-expanded by SQLite with step 1's tapped bindings, and must equal
     S0's `expanded` byte for byte.
   - **Step 1 to step 2** compares the taps bit for bit.
7. The step 1 GRDB backend keeps its internal GRDB wrapping in `PlainSQLite/Backend/`. Close-out
   (X) removes only the cross-module bridge exposure. `Backend/**` is exempt from the step 1 grep
   gate until K replaces it (sections 7 and 9).

This document says how each part is built. The plan says what must stay the same and how it is
proven. Where the two disagree, the plan wins, except for the items in "Deviations" at the end.
Each deviation carries its evidence.

Facts marked **(probed)** come from a scratch program run against GRDB 7.12.0 (the version in
`Package.resolved`) on 2026-12-04; the program was deleted afterwards. Facts marked **(source)**
cite the GRDB 7.12.0 checkout as `G/<path>:<line>`, where `G` is
`Packages/PlainKit/.build/checkouts/GRDB.swift/GRDB`. Step 0 turns every probed or sourced fact into
a checked-in test.

## 0. Shape in one paragraph

A new internal module, `PlainSQLite`, sits below Storage. It holds the SQLite layer in two halves:
- **Frontend:** values, rows, cursors, fetching, records and the migrator. It is written once, in
  step 1.
- **Backend:** connections, statements, the writer, readers, cancellation and observation. It sits
  behind a small frozen contract. In step 1 the contract is implemented over GRDB; in step 2 it is
  reimplemented over the SQLite C API.

The spellings match the subset of GRDB that Plain uses (`Database`, `Row`, `Int.fetchOne(db, sql:)`,
`db.cachedStatement(sql:)`, `writer.read/write/writeWithoutTransaction`). So a ported call site
mostly changes its import, its query-builder calls and its record calls.

Design choices:
- **One serial `DispatchQueue` per connection.** Async callers reach it through a continuation,
  with a per-operation cancellation object.
- **Hand-written records:** a fixed column list, `init(row:)` by index, and generated SQL.
- **Table-level observation:**
  - The update hook marks changed tables.
  - The authorizer disables the truncate optimization for observed tables.
  - Delivery runs after `COMMIT`.

Because the module boundary is the contract, step 2 can be built and tested in parallel with the
step 1 port, and it never touches a step 1 file (section 9).

## 1. Modules, files and types

### Targets (`Packages/PlainKit/Package.swift`)

| Target | Depends on | Notes |
|---|---|---|
| `PlainSQLite` (new) | `GRDB` in step 1 only; system `SQLite3`, `Synchronization` | Foundation only. No UIKit or WebKit. Everything is `package` access. |
| `Storage` | `BrowserCore`, `PerfSignposts`, `PlainSQLite`; `GRDB` until step 3 | Public API unchanged |
| `PlainSQLiteTests` (new) | `PlainSQLite` | Backend contract tests; backend-agnostic |
| `StorageTests`, `CloudSyncTests` | as today; `PlainSQLite` added | `GRDB` stays until step 3 for the oracle files |

`.enableUpcomingFeature("MemberImportVisibility")` is turned on for `PlainSQLite`, `Storage`,
`StorageTests` and `CloudSyncTests`. A file then sees only the members of modules it imports itself.
Ported files import `PlainSQLite` and never `GRDB`.

### Files

```
Sources/PlainSQLite/
  Frontend/                         written in step 1; never changed by step 2
    DatabaseValue.swift             DatabaseValue
    StatementArguments.swift        StatementArguments + GRDB's binding algorithm (section 5)
    ValueConversion.swift           DatabaseValueConvertible, StatementColumnDecodable, conformances
    DateCoding.swift                storage DateFormatter, SQLiteDateParser, UTC Calendar (copied, MIT notice)
    Row.swift                       Row (owned | borrowed), RowLayout, subscripts
    RowCursor.swift                 RowCursor over the Statement stepping contract
    Fetching.swift                  fetchOne/fetchAll/fetchSet/fetchCursor for values, Row and records
    Records.swift                   RecordTable, StoredRecord, RowIDRecord, insert/update/upsert/save/delete
    Migrator.swift                  Migrator (grdb_migrations format)
    SQLHelpers.swift                databaseQuestionMarks(count:), quoted identifier
    DatabaseError.swift             DatabaseError, RecordNotFound
  Backend/                          THE CONTRACT. Step 1: over GRDB. Step 2: over the C API.
    Database.swift                  Database
    Statement.swift                 Statement (prepare, bind, step, reset, column access)
    DatabaseWriter.swift            protocol DatabaseWriter (incl. observe), CheckpointMode, TraceEvent
    DatabasePool.swift              DatabasePool
    InMemoryDatabase.swift          InMemoryDatabase
    DatabaseFunction.swift          DatabaseFunction
    GRDBAdapter.swift               step 1 only, backend-internal: GRDBWriterAdapter, Database(grdb:) (internal access)
    GRDBBridge.swift                step 1 only, cross-module exposure (`package`): db.grdb, Database.bridging(_:),
                                    makeWriter(wrapping: GRDB.DatabasePool), makeWriter(wrapping: GRDB.DatabaseQueue).
                                    Deleted at close-out X.
    (step 2 adds, all private to Backend/: Connection.swift, SerialConnection.swift,
     OperationCancellation.swift, ReaderPool.swift, ObservationRegistry.swift, StatementCache.swift)

Sources/Storage/
  Records/<Record>+Stored.swift     StoredRecord conformances for the 10 records (section 6)
  SQLiteBridge/                     step 1 only; deleted at close-out (section 9)
    GRDBRecordConformances.swift    today's GRDB conformances of the 10 records, moved verbatim
    GRDBMigrator.swift              today's GRDB migration bodies, moved verbatim (AppDatabase.grdbMigrator)
    Shims+LaneM.swift, Shims+LaneA.swift, Shims+LaneB.swift   cross-lane overloads (section 9)
```

### The frozen backend contract

These declarations are the whole surface that the frontend and Storage may use. Both backends
implement them exactly, and a change needs its own commit with both backends updated (section 9).
Everything is `package` unless marked otherwise.

```swift
// Backend/Database.swift
package final class Database {                          // not Sendable; never escapes a closure
    package func execute(sql: String, arguments: StatementArguments = []) throws      // multi-statement
    package func makeStatement(sql: String) throws -> Statement                       // exactly one statement
    package func cachedStatement(sql: String) throws -> Statement
    package func internalCachedStatement(sql: String) throws -> Statement             // records, migrator, schema
    package var changesCount: Int { get }
    package var totalChangesCount: Int { get }
    package var lastInsertedRowID: Int64 { get }
    package var isInsideTransaction: Bool { get }
    package func tableExists(_ name: String) throws -> Bool
    package func afterNextTransaction(
        onCommit: @escaping @Sendable (Database) -> Void,
        onRollback: @escaping @Sendable (Database) -> Void = { _ in })
    package func add(function: DatabaseFunction)
    package func checkpoint(_ mode: CheckpointMode) throws
    package func trace(_ body: (@Sendable (TraceEvent) -> Void)?)                     // tests only
    package var sqliteConnection: OpaquePointer                                       // harness only (F, after S0)
}

// Backend/Statement.swift
package final class Statement {                         // not Sendable
    package let sql: String
    package var columnCount: Int32 { get }
    package func columnName(_ index: Int32) -> String
    package var isReadonly: Bool { get }
    package func execute(arguments: StatementArguments = []) throws

    // Stepping. RowCursor, Fetching and Records use these; call sites do not.
    package func start(arguments: StatementArguments) throws   // reset, then bind with section 5's algorithm
    package func step() throws -> Bool                          // true: positioned on a row; false: done (auto-reset)
    package func reset()                                        // idempotent; ends any iteration
    package var rowGeneration: UInt32 { get }                   // +1 per step; borrowed-row checks
    // Column access. Valid only while positioned on a row.
    package var sqliteStatement: OpaquePointer { get }          // fast-path decoders read sqlite3_column_*
    package func columnType(_ index: Int32) -> Int32
}

// Backend/DatabaseWriter.swift
package protocol DatabaseWriter: AnyObject, Sendable {
    func read<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T
    func write<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T
    func writeWithoutTransaction<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T
    func bootstrapWrite<T>(_ body: (Database) throws -> T) throws -> T     // construction only, section 2
    func bootstrapRead<T>(_ body: (Database) throws -> T) throws -> T
    func observe<Value: Sendable & Equatable>(
        tracking tables: Set<String>, removeDuplicates: Bool,
        fetch: @escaping @Sendable (Database) throws -> Value
    ) -> DatabaseObservation<Value>                                           // C10
    func releaseMemory() async
    func close() throws
}
package enum CheckpointMode: Sendable { case passive, full, restart, truncate }
package struct TraceEvent: Sendable { package var sql: String; package var expandedSQL: String }

// Backend/DatabasePool.swift, InMemoryDatabase.swift
package final class DatabasePool: DatabaseWriter {
    package init(path: String, label: String, prepare: @escaping @Sendable (Database) throws -> Void) throws
}
package final class InMemoryDatabase: DatabaseWriter {
    package init(label: String = "Plain.AppDatabase", prepare: @escaping @Sendable (Database) throws -> Void = { _ in }) throws
}

// Backend/DatabaseFunction.swift
package final class DatabaseFunction: Sendable {
    package init(_ name: String, argumentCount: Int32, pure: Bool = false,
                 function: @escaping @Sendable ([DatabaseValue]) throws -> (any DatabaseValueConvertible)?)
}
```

The frontend depends only on this list. `RowCursor` is frontend: it calls `start`, `step` and
`reset`, and its decoders read `sqliteStatement` while the cursor is positioned. No frontend file
imports GRDB. `GRDBBridge.swift` is the only file with GRDB-specific `package` API, and nothing but
`Storage/SQLiteBridge/` and `AppDatabase.swift` may call it during step 1. The step 1 backend's own
GRDB wrapping (`GRDBAdapter.swift` and the contract files) is `internal` to `PlainSQLite`, so
deleting `GRDBBridge.swift` at X leaves the step 1 backend intact.

### Frontend signatures

```swift
package enum DatabaseValue: Hashable, Sendable { case null, integer(Int64), real(Double), text(String), blob(Data) }

package struct StatementArguments: Sendable, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    package var values: [DatabaseValue]                 // positional, consumed front to back
    package var namedValues: [String: DatabaseValue]    // keys without ":", "@" or "$"
    package init(_ values: some Sequence<(any DatabaseValueConvertible)?>)
    package static func += (lhs: inout Self, rhs: Self)  // a repeated name traps, as GRDB's precondition
    package mutating func extractBindings(forParameterNames names: [String?], sql: String,
                                          allowingRemainingValues: Bool) throws -> [DatabaseValue]
}

package protocol DatabaseValueConvertible: Sendable {
    var databaseValue: DatabaseValue { get }
    static func fromDatabaseValue(_ value: DatabaseValue) -> Self?      // strict path
}
package protocol StatementColumnDecodable {
    init?(sqliteStatement: OpaquePointer, index: Int32)                 // fast path; column is not NULL
}

package struct Row {                                     // not Sendable
    package subscript<T: DatabaseValueConvertible>(_ index: Int) -> T { get }        // traps on NULL or bad value
    package subscript<T: DatabaseValueConvertible>(_ index: Int) -> T? { get }       // nil on NULL; traps on bad value
    package subscript<T: DatabaseValueConvertible>(_ name: String) -> T { get }
    package subscript<T: DatabaseValueConvertible>(_ name: String) -> T? { get }     // missing column: nil
    package func decode<T: DatabaseValueConvertible>(_: T.Type, at index: Int) throws -> T
    package func decodeIfPresent<T: DatabaseValueConvertible>(_: T.Type, at index: Int) throws -> T?
    package var columnNames: [String] { get }
    package func copy() -> Row
}
package final class RowCursor { package func next() throws -> Row? }   // borrowed rows; resets on end, error, deinit

// Fetching: the spellings Plain uses (section 9 inventory)
extension DatabaseValueConvertible where Self: StatementColumnDecodable {
    package static func fetchOne(_ db: Database, sql: String, arguments: StatementArguments = []) throws -> Self?
    package static func fetchAll(_ db: Database, sql: String, arguments: StatementArguments = []) throws -> [Self]
    package static func fetchOne(_ statement: Statement, arguments: StatementArguments = []) throws -> Self?
    package static func fetchAll(_ statement: Statement, arguments: StatementArguments = []) throws -> [Self]
}
extension DatabaseValueConvertible where Self: StatementColumnDecodable & Hashable {
    package static func fetchSet(_ db: Database, sql: String, arguments: StatementArguments = []) throws -> Set<Self>
}
extension Row {
    package static func fetchOne(_ db: Database, sql: String, arguments: StatementArguments = []) throws -> Row?   // owned
    package static func fetchAll(_ db: Database, sql: String, arguments: StatementArguments = []) throws -> [Row]  // owned
    package static func fetchAll(_ statement: Statement, arguments: StatementArguments = []) throws -> [Row]
    package static func fetchCursor(_ db: Database, sql: String, arguments: StatementArguments = []) throws -> RowCursor
    package static func fetchCursor(_ statement: Statement, arguments: StatementArguments = []) throws -> RowCursor
}

package struct Migrator {
    package mutating func registerMigration(_ identifier: String, _ body: @escaping @Sendable (Database) throws -> Void)
    package func migrate(_ writer: any DatabaseWriter) throws
    package func migrate(_ writer: any DatabaseWriter, upTo target: String) throws
    package func appliedMigrations(_ db: Database) throws -> [String]
}

package struct DatabaseError: Error, CustomStringConvertible {
    package var resultCode: Int32; package var extendedResultCode: Int32
    package var message: String?; package var sql: String?
    package init(message: String)            // tests' plainFailOnce throws this
}
package struct RecordNotFound: Error { package var table: String; package var key: [DatabaseValue] }
```

`AppDatabase` keeps a property named `writer`, whose type becomes `any PlainSQLite.DatabaseWriter`.
During step 1 it also has the bridge `grdbWriter` (section 9). `prepareDatabase` becomes the
`prepare` closure, which registers `plain_sync_tracking`; the pool runs every other setup statement
itself (section 2).

## 2. Threading, executors and Sendable

Sections 2 to 5 describe the step 2 backend. The step 1 backend gets the same behavior from GRDB
(section 7).

**One owner per connection:** each connection is owned by a `SerialConnection` (private to
`Backend/`), which pairs one connection with one serial
`DispatchQueue(label:, qos: .userInitiated)`. The labels are `Plain.AppDatabase.writer` and
`Plain.AppDatabase.reader.N`. The connection is touched only on its queue; in debug builds,
`dispatchPrecondition(.onQueue)` guards every `Database` entry point.

```swift
final class SerialConnection: @unchecked Sendable {      // invariant: `connection` only on `queue`
    let queue: DispatchQueue
    private let connection: NativeConnection

    func run<T: Sendable>(_ kind: OperationKind, _ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        let cancellation = OperationCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { continuation.resume(with: Result { try self.perform(kind, cancellation, body) }) }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }
    func runSync<T>(_ kind: OperationKind, _ body: (Database) throws -> T) throws -> T {
        dispatchPrecondition(condition: .notOnQueue(queue))
        return try queue.sync { try perform(kind, .never, body) }
    }
}
enum OperationKind { case read, write, writeWithoutTransaction, readInMemory }
```

**Why a queue, not an actor:**
- The closures are synchronous, so actor isolation adds nothing over a serial queue.
- `queue.sync` gives the bootstrap path on the same owner.
- FIFO order is explicit and matches GRDB's `DispatchQueueActor`, so hop costs are unchanged.

**Sendable:**
- `Database`, `Statement`, `Row` and `RowCursor` are not `Sendable`. They are created on the queue
  and reach closures only as parameters.
- In debug builds, `Database` has an `isLive` flag that is cleared when the operation ends. Any
  later use traps, which catches a `db` captured into a stored closure.
- Closures are `@Sendable` and results are `Sendable`. No call site returns a `Row` today.
- `afterNextTransaction` callbacks are `@Sendable (Database) -> Void`. The callback receives the
  `Database` for the delivering connection as a parameter and never captures one (review item 2).
- `SerialConnection`, `DatabasePool`, `InMemoryDatabase` and `ReaderPool` are
  `@unchecked Sendable`, each with one written invariant. All of their cross-thread state is in a
  `Mutex`.

### Reader pool

The writer opens in `init`. Readers open lazily, up to `FixedChoices.databaseReaderCount = 5`
(GRDB's default; the most concurrent reads seen is 3).

All state is in one `Mutex`. Every continuation is resumed **outside** the lock, and only after its
entry was removed under the lock, so each one is resumed exactly once.

```swift
private struct PoolState {
    var idle: [SerialConnection] = []
    var opened = 0                     // open readers, idle or in use
    var opening = 0                    // slots reserved by an open in progress
    var waiters: [UInt64: Waiter] = [:]
    var order: Deque<UInt64> = []      // FIFO of ids whose waiter is .waiting
    var nextID: UInt64 = 0
}
private enum Waiter {
    case pending                       // id issued; continuation not stored yet
    case cancelledEarly                // onCancel ran before the continuation was stored
    case waiting(CheckedContinuation<SerialConnection, any Error>)
}
```

**`acquire()`:**
1. Under the lock: if the pool is closed, throw. If a reader is idle, pop it and return it.
   Otherwise, if `opened + opening < 5`, set `opening += 1`, unlock, open a new reader on its own
   queue, then go to "open finished" below. Otherwise issue an `id`, set `waiters[id] = .pending`,
   and go to step 2.
2. Use `withTaskCancellationHandler` around `withCheckedThrowingContinuation`. In the
   continuation, take the lock and **re-check everything in this one critical section**, because a
   reader may have been released or a slot freed since step 1 (review round 2, item 7). Switch on
   `waiters[id]`:
   - `.cancelledEarly`: remove the entry; resume `c` with `CancellationError` after unlocking.
   - `.pending`, pool closed: remove the entry; resume `c` with `CancellationError` after
     unlocking.
   - `.pending`, a reader idle: pop it, remove the entry; resume `c` with it after unlocking.
   - `.pending`, `opened + opening < 5`: `opening += 1`, remove the entry; after unlocking, open a
     reader for this caller and resume `c` with the result ("open finished" applies).
   - `.pending`, otherwise: store `.waiting(c)` and append `id` to `order`. Only from here can a
     `release` hand it a reader.

   No reader or slot can appear unseen between the re-check and the parking, because both happen
   under the same lock that `release` and "open finished" take.
3. **`onCancel`:** take the lock and switch on `waiters[id]`:
   - `.pending`: set `.cancelledEarly`.
   - `.waiting(c)`: remove the entry and remove `id` from `order`; resume `c` with
     `CancellationError` after unlocking.
   - absent (already served): do nothing.
4. **Open finished:**
   - Success: under the lock, `opening -= 1` and `opened += 1`. Return the reader to the caller
     who opened it.
   - Failure: under the lock, `opening -= 1`. If `order` is non-empty, reserve a slot for its first
     waiter (`opening += 1`), remove that waiter, and open for it outside the lock; on that
     waiter's failure, the error resumes the waiter. Then rethrow to the caller.

**`release(_ reader:)`:** runs after the reader's operation finished on its queue.
1. If `reader.needsMemoryRelease` is set (both fields below live under the pool lock), clear it and
   run the reader's memory release on its queue first.
2. Under the lock, decide one of three outcomes:
   - `reader.isRetired` (set only by `close()`): `opened -= 1`, and the reader is closed outside
     the lock.
   - Else, if `order` is non-empty: pop the first `id`, remove its `.waiting(c)`, and resume `c`
     with the reader outside the lock.
   - Else: append the reader to `idle`.

**`releaseMemory()` (readers):**
1. Under the lock, detach `idle` (set `idle = []` and `opened -= detached.count`). Mark every
   reader in use with `needsMemoryRelease = true`.
2. Outside the lock, close each detached reader on its own queue.
3. A reader in use is never closed or touched mid-operation. When it is next released, `release`
   sees `needsMemoryRelease`, clears it, and runs `sqlite3_db_release_memory` plus the cache
   clears on the reader's queue before the reader goes idle or to a waiter.

**Deterministic test** (`PlainSQLiteTests/ReaderPoolTests`):
- `ReaderPool` takes an internal test hook,
  `afterPendingIssued: (@Sendable (UInt64) async -> Void)?`. It runs between step 1 and step 2,
  outside the lock.
- With `readerCount: 1`, task T1 holds the only reader. Task T2 calls `acquire()`; its hook
  releases T1's reader, then returns.
- T2 must get that reader without any further release: assert completion within 1 s.
- Variants: the hook frees a slot instead, by failing an open; the hook closes the pool; the hook
  cancels T2. Each must resume T2 exactly once, with the right outcome.

A reader in use is never closed by memory release, so a release racing a handoff cannot close a
reader that someone holds. Close (`DatabasePool.close()`) marks every reader retired, detaches the
idle ones, removes every waiter and resumes each with `CancellationError` outside the lock, and
closes the remaining readers as they are released. A retired connection is never handed out again,
and `acquire()` after close throws.

### Bootstrap

- `bootstrapWrite` and `bootstrapRead` call `runSync`, the same `queue.sync` hop that GRDB's
  synchronous `barrierWriteWithoutTransaction` and `read` make today.
- Only `AppDatabase.init` and `inMemory()` use them, before the instance is shared.
- **Acknowledged exception** (review item 11): `AppDatabase.open` and `openWithoutBackgroundWork`
  are `@concurrent` (`AppDatabase.swift:37-62`). They construct the database synchronously, so
  `queue.sync` blocks one global-executor thread for open plus migrate. GRDB does exactly the same
  today. Removing it needs an async `AppDatabase` initializer, which is out of scope.
- `inMemory()` may run on main (previews, `SceneDelegate`'s in-memory mode), as it does today.

### Connection setup

The same order applies to every connection, before any other statement. Each step throws on
failure.

| # | Writer | Reader | In-memory |
|---|---|---|---|
| 1 | `sqlite3_open_v2(path, READWRITE\|CREATE\|NOMUTEX\|EXRESCODE)` | `READONLY\|NOMUTEX\|EXRESCODE` (R6) | `":memory:"`, `READWRITE\|CREATE\|NOMUTEX\|EXRESCODE` |
| 2 | `sqlite3_busy_timeout(5_000)` (2026-12-08, `writerBusyTimeoutMilliseconds`: a reader holds the WAL write lock for a moment when it re-reads a torn WAL index header); lifted around checkpoints | `sqlite3_busy_timeout(10_000)` | no busy handler |
| 3 | `sqlite3_db_config(DQS_DDL, 0)`, `(DQS_DML, 0)` | same | same |
| 4 | `PRAGMA foreign_keys = ON` | same | same |
| 5 | authorizer; commit, rollback and update hooks (section 4) | authorizer (metadata only) | authorizer and hooks |
| 6 | `prepare` closure (`synchronous = NORMAL`, `plain_sync_tracking`) | same | same |
| 7 | `SELECT * FROM sqlite_master LIMIT 1` | same | same |
| 8 | `PRAGMA journal_mode = WAL`, `PRAGMA synchronous = NORMAL`, then the `grdb_issue_102` dance if `-wal` is missing or empty | none | none |

The `grdb_issue_102` dance is
`BEGIN IMMEDIATE TRANSACTION; CREATE TABLE grdb_issue_102 (id INTEGER PRIMARY KEY); DROP TABLE grdb_issue_102; COMMIT TRANSACTION`.
It is copied from GRDB's pool.

Never set `trusted_schema = OFF`, `recursive_triggers = ON` or `cache_size`.

`close()` uses `sqlite3_close`, not `_v2`, so a leaked statement shows up as `SQLITE_BUSY`, which is
asserted in debug builds.

## 3. Transactions and cancellation

### OperationCancellation

```swift
final class OperationCancellation: Sendable {
    private struct State {
        var cancelled = false          // the latch; never cleared during the operation
        var handle: UInt?              // sqlite3* bit pattern while installed
        var suppressed = 0             // > 0: no interrupts and no statement checks
    }
    private let state = Mutex(State())
    static let never = OperationCancellation()

    func cancel() {                                    // onCancel, any thread
        state.withLock {
            $0.cancelled = true
            if $0.suppressed == 0, let h = $0.handle { sqlite3_interrupt(OpaquePointer(bitPattern: h)) }
        }
    }
    func install(_ db: OpaquePointer) throws {         // on the queue, before the database is touched
        try state.withLock {
            if $0.cancelled { throw CancellationError() }
            $0.handle = UInt(bitPattern: db)
        }
    }
    func uninstall() { state.withLock { $0.handle = nil } }
    /// Statement checks ask this: cancelled and not suppressed.
    var interruptsNow: Bool { state.withLock { $0.cancelled && $0.suppressed == 0 } }
    var isCancelled: Bool { state.withLock { $0.cancelled } }
    /// GRDB's `ignoringCancellation` (source: G/Core/Database.swift:1282): the latch stays set, but
    /// no interrupt fires and no statement check throws inside `body`.
    func suppressingInterrupts<T>(_ body: () throws -> T) rethrows -> T {
        state.withLock { $0.suppressed += 1 }
        defer { state.withLock { $0.suppressed -= 1 } }
        return try body()
    }
}
```

**Interrupt placement:** `sqlite3_interrupt` runs under the same lock as `install`, `uninstall` and
the suppression counter.
- Once `uninstall` returns, no cancel reaches the connection.
- While suppressed, no interrupt fires at all. GRDB checks the same flag under its mutex, but calls
  `sqlite3_interrupt` after unlocking (source: `G/Core/Database.swift:1255-1269`); calling it under
  the lock closes that window.
- The connection outlives every operation, so the handle never dangles.

**A late interrupt is harmless.** An interrupt can land between the last statement and
`uninstall`. SQLite clears `isInterrupted` when a statement starts while no other statement is
active, and every operation ends with all of its statements reset.

### perform

```swift
func perform<T>(_ kind: OperationKind, _ c: OperationCancellation, _ body: (Database) throws -> T) throws -> T {
    try c.install(handle)                        // cancelled before its turn: throws, database untouched
    db.cancellation = c
    defer { db.endOperation(); c.uninstall() }   // endOperation: reset active statements, clear isLive
    switch kind {
    case .write:                   return try inTransaction(.immediate, body)
    case .read:                    return try inTransaction(.deferred, body, schemaCheck: true)
    case .readInMemory:            return try readOnlyInMemory(body)
    case .writeWithoutTransaction: return try body(db)
    }
}

func inTransaction<T>(_ mode: BeginMode, _ body: (Database) throws -> T, schemaCheck: Bool = false) throws -> T {
    try db.execute(sql: mode == .immediate ? "BEGIN IMMEDIATE TRANSACTION" : "BEGIN DEFERRED TRANSACTION")
    var firstError: (any Error)?
    var value: T?
    do {
        if schemaCheck { try db.clearSchemaCacheIfNeeded() }
        value = try body(db)
    } catch { firstError = error }
    if firstError == nil {
        do { try db.execute(sql: "COMMIT TRANSACTION") } catch { firstError = error }
    }
    if let firstError {
        if db.isInsideTransaction { try? db.ignoringInterruption { try db.execute(sql: "ROLLBACK TRANSACTION") } }
        throw firstError
    }
    return value!
}
```

The transaction SQL is GRDB's text, byte for byte.
- **Read `COMMIT`:** exempt from the statement check, as in GRDB. A read cancelled mid-body still
  throws, because the interrupted statement or the next one throws `CancellationError`.
- **In-memory read:** `PRAGMA query_only = 1`, `BEGIN DEFERRED TRANSACTION`, body, `COMMIT`, then
  `PRAGMA query_only = 0` in a `defer` through `ignoringInterruption`.

### Per-statement check

The check runs at a statement's first `sqlite3_step` after a reset, unless the statement is exempt
(source: `G/Core/Database.swift:1358-1396`).

```swift
if let c = db.cancellation, c.interruptsNow, !statement.isCancellationExempt(readOnlyConnection: isReadOnly) {
    throw CancellationError()
}
```

Exempt statements:
- `ROLLBACK`.
- `COMMIT` on a read-only connection: readers, and the in-memory connection while `query_only`.
- `query_only` pragmas.

**Result mapping:**
- `SQLITE_INTERRUPT` with `isCancelled` maps to `CancellationError`. Otherwise it stays a
  `DatabaseError`; `SQLITE_ABORT` always stays a `DatabaseError`.

**`ignoringInterruption`** (GRDB's rule): run the closure. On `CancellationError`,
`SQLITE_INTERRUPT` or `SQLITE_ABORT`, reset the active statements, then retry once inside
`c.suppressingInterrupts`.

**Callbacks after commit** run inside `c.suppressingInterrupts`, as GRDB's do (source:
`G/Core/TransactionObserver.swift:510,579`). A cancel that arrives during callback SQL latches the
flag but neither interrupts nor fails the callback. The latch still makes the operation's next
unsuppressed statement throw. Contract test: cancel inside an `afterNextTransaction` callback that
runs SQL. The callback's SQL succeeds, and the committed data stays.

**Active-statement tracking** (review item 11):
- `Database` keeps `active: [Statement]`. A statement is added on its first step after a reset and
  removed by `reset()`.
- `endOperation()` resets only `active`. Its cost is O(statements stepped in the operation), never
  O(cache size).
- Debug builds also assert with `sqlite3_next_stmt` plus `sqlite3_stmt_busy` that nothing else is
  busy.

**Writer chains** (`HistoryRecorder`, `TabSessionWriter`) stay in unstructured tasks and are never
cancelled.

| Contract case | Path |
|---|---|
| Before its turn | `install` throws |
| While queued for a reader | the waiter state machine (section 2) |
| During a statement | interrupt; `SQLITE_INTERRUPT` + latch; `CancellationError`; rollback |
| Between statements | the per-statement check throws |
| At `COMMIT` | a write's `COMMIT` is not exempt: it throws, then rollback |
| During callback SQL | suppressed: no interrupt, no throw |
| Across a handoff | `uninstall` under the lock before the queue takes the next block |

## 4. Change tracking and observation

All of this is backend (`ObservationRegistry`, writer queue only). The frontend sees only
`DatabaseWriter.observe`.

```swift
final class ObservationRegistry {
    struct ObservedTable { let name: ContiguousArray<CChar>; var observers: Set<ObserverID> }  // declared case kept
    var tables: [ObservedTable]
    var observers: [ObserverID: ObserverBox]           // ObserverBox: tables, generation state (below)
    var dirty: Set<Int> = []                           // indexes into `tables`, current transaction
    var commitHookFired = false
    var rollbackHookFired = false
    var pending: [(onCommit: @Sendable (Database) -> Void, onRollback: @Sendable (Database) -> Void)] = []
    var delivering = false
}
```

**Table names compare case-insensitively** (review item 1). SQLite identifiers are
case-insensitive, and the update hook reports the name as stored in the schema (`syncOutbox`).
- The registry keeps each declared name as a NUL-terminated `ContiguousArray<CChar>` built at
  registration.
- The hook compares with `sqlite3_stricmp(zTable, name.baseAddress)`, SQLite's own ASCII
  case-insensitive compare. There is no allocation per hook call.
- The authorizer uses the same compare.
- Contract tests on the real tables, with the names spelled differently from the schema: a trigger
  insert into `syncOutbox`, `DELETE FROM syncOutbox` without `WHERE`, and a count-preserving
  `INSERT OR REPLACE`.

**Hooks** are installed once at open on the writer and the in-memory connection.
- **Update hook:** returns at once when `tables` is empty. Otherwise it does a linear
  `sqlite3_stricmp` scan (Plain observes 2 tables) and inserts hits into `dirty`. Trigger writes
  reach the hook too.
- **Commit hook:** sets `commitHookFired` and returns 0. Nothing runs inside it.
- **Rollback hook:** sets `rollbackHookFired`.
- **Authorizer:**
  - Returns `SQLITE_IGNORE` for `SQLITE_DELETE` on a table in `tables`, unless the name starts with
    `sqlite_`. This disables the truncate optimization for observed tables only, as GRDB does.
  - Records statement metadata (section 5).
  - `tables` changes only on the writer queue, between operations. When it changes, both statement
    caches are cleared.

**Delivery** runs in `Statement.step`'s epilogue, after every statement that completes (`DONE` or
an error). `wasInTransaction` is `!autocommit` before the step.

```
if autocommit == 1 && (wasInTransaction || commitHookFired || rollbackHookFired) && !delivering:
    // Detach first: the finished transaction's state leaves the registry before any callback runs.
    let committed = !rollbackHookFired
    let dirtySnapshot = dirty; let callbacks = pending
    dirty = []; pending = []; commitHookFired = false; rollbackHookFired = false
    delivering = true; defer { delivering = false }
    db.cancellation.suppressingInterrupts {
        if committed:
            for each observer whose tables intersect dirtySnapshot: bump(observer)   // section below
            for cb in callbacks: cb.onCommit(db)
        else:
            for cb in callbacks: cb.onRollback(db)
    }
```

**Reentrancy rules** (review item 10):
- State is detached before callbacks run. A callback that writes starts a new transaction, whose
  changes accumulate in the fresh `dirty` and `pending`.
- `delivering` stops nested delivery inside the callback loop. The nested transaction's delivery
  runs at the end of the next statement that completes after `delivering` is cleared.
- If no statement follows, `deliverDeferred()` runs at `endOperation()`. That function repeats the
  same check once, so callback writes are always delivered before the queue takes the next
  operation.
- A callback registered during delivery (`afterNextTransaction` inside a callback) belongs to the
  next transaction. It is never run or dropped by the current one.

**Outcome:** a failed `COMMIT` leaves autocommit at 0, so nothing is delivered. The rollback that
follows delivers `onRollback` and drops the dirty set. An empty explicit `COMMIT` delivers
`onCommit`, because `wasInTransaction` is true. That is the `afterNextTransaction` contract for an
empty commit.

### Observation loop (`observe`, backend)

```swift
final class ObserverBox: Sendable {
    private struct S { var generation: UInt64 = 0; var waiter: CheckedContinuation<Void, any Error>?; var cancelled = false }
    private let s = Mutex(S())
    func current() -> UInt64 { s.withLock { $0.generation } }
    func bump() {                                         // writer queue
        let w = s.withLock { $0.generation &+= 1; defer { $0.waiter = nil }; return $0.waiter }
        w?.resume()
    }
    func wait(after seen: UInt64) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                enum Now { case go, stop, park }
                let now: Now = s.withLock {
                    if $0.cancelled { return .stop }
                    if $0.generation != seen { return .go }
                    $0.waiter = c; return .park
                }
                switch now { case .go: c.resume(); case .stop: c.resume(throwing: CancellationError()); case .park: break }
            }
        } onCancel: {
            let w = s.withLock { $0.cancelled = true; defer { $0.waiter = nil }; return $0.waiter }
            w?.resume(throwing: CancellationError())
        }
    }
}
```

Each continuation is taken out of the state under the lock and resumed outside it, so it is
resumed exactly once. The generation check and the waiter registration are one critical section,
so a bump cannot fall between them.

```swift
func observe<Value>(tracking tables: Set<String>, removeDuplicates: Bool,
                    fetch: @escaping @Sendable (Database) throws -> Value) -> DatabaseObservation<Value> {
    DatabaseObservation {                                       // runs once per iterator (C10)
        let (values, continuation) = AsyncThrowingStream<Value, any Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            let box = ObserverBox()
            do {
                try await writer.run(.writeWithoutTransaction) { _ in registry.add(box, tables) }  // serialized with writes
                defer { writer.enqueue { registry.remove(box) } }     // async, uncancellable
                var last: Value?
                while true {
                    let seen = box.current()                            // read before the fetch
                    let value = try await read(fetch)                   // snapshot after registration
                    if !(removeDuplicates && value == last) { continuation.yield(value) }
                    last = value
                    try await box.wait(after: seen)                     // returns at once if bumped meanwhile
                }
            } catch is CancellationError { continuation.finish() }
            catch { continuation.finish(throwing: error) }
        }
        continuation.onTermination = { _ in task.cancel() }
        return (values, { task.cancel(); continuation.finish() })
    }
}
```

**Why no update is lost:** registration finishes on the writer queue before the first read starts.
- A commit after registration bumps the generation after `COMMIT` returns.
- A commit before the fetch's snapshot is already in the value.
- A commit after the snapshot leaves the generation past `seen`, so the loop fetches again.
- Bursts coalesce, which the plan allows.

**One value per commit on one connection (2026-12-09, flaky-two lane).** In memory the reads run
on the writer's connection, so the loop reads the generation inside the fetch's turn of the queue:
every earlier commit has bumped it and no later one can have. A commit already in the value then
never fetches again. A pool's reader cannot do that, because its snapshot starts apart from the
writer's bump: a commit between the generation read and the snapshot is in the value and still
fetches once more, so the same value may come twice (never a lost commit). Before this, the in-memory
loop read the generation before it queued the read, and a commit queued in between gave the same
count twice (`syncOutboxChangesSendsEveryChangeButNeverAnEmptyOutbox` failed under load).

**Equivalence with GRDB:** table-level tracking equals GRDB's regions for Plain's two observations.
`favoritesChanges` reads whole `favorite` rows with no `WHERE`; `syncOutboxChanges` is `COUNT(*)`
over `syncOutbox`. The step 1 backend asserts in debug that GRDB's tracked region covers exactly
the declared tables.

The public streams after the port:
- `favoritesChanges()` = `observe(tracking: ["favorite"], removeDuplicates: true)` wrapped in
  today's `AsyncStream`.
- `syncOutboxChanges()` = `observe(tracking: ["syncOutbox"], removeDuplicates: false)` filtered to
  `count > 0`.

## 5. Statements, arguments and caches

### Statement metadata

The authorizer fills `connection.preparing: StatementMetadata?`, which is non-nil only inside
Plain's own `sqlite3_prepare_v3`. Re-prepares inside a step record nothing.

```swift
struct StatementMetadata {
    var invalidatesSchemaCache = false            // SQLITE_CREATE_*, SQLITE_DROP_*, SQLITE_ALTER_TABLE, vtable create/drop
    var transactionEffect: TransactionEffect?     // SQLITE_TRANSACTION: BEGIN / COMMIT / ROLLBACK
    var isQueryOnlyPragma = false                 // SQLITE_PRAGMA arg1 == "query_only" (case-insensitive)
}
```

`isReadonly` comes from `sqlite3_stmt_readonly`. A schema change cannot alter any of these, because
they depend on the statement text.

### Argument binding (review item 8): GRDB's algorithm exactly

Source: `G/Core/Statement.swift:1342-1385`.

```swift
mutating func extractBindings(forParameterNames names: [String?], sql: String,
                              allowingRemainingValues: Bool) throws -> [DatabaseValue] {
    var iterator = values.makeIterator()
    var consumed = 0
    let bindings = try names.map { name -> DatabaseValue in       // one entry per parameter index
        if let name {                                              // name without its prefix
            if let value = namedValues[name] { return value }
            if let value = iterator.next() { consumed += 1; return value }
            throw DatabaseError(SQLITE_MISUSE, "missing statement argument: \(name)", sql)
        }
        if let value = iterator.next() { consumed += 1; return value }
        throw DatabaseError(SQLITE_MISUSE, "wrong number of statement arguments: \(values.count)", sql)
    }
    if !allowingRemainingValues && iterator.next() != nil {
        throw DatabaseError(SQLITE_MISUSE, "wrong number of statement arguments: \(values.count)", sql)
    }
    values.removeFirst(consumed)                                   // only what was used
    return bindings
}
```

**Rules:**
- `names[i]` is `sqlite3_bind_parameter_name(i + 1)` with its first character dropped, or `nil` for
  `?`. A name used twice in the SQL is one parameter index in SQLite, so it binds once.
- A named parameter takes its named value first. Without one, it takes the next positional value.
- `Statement.execute(arguments:)` and `start(arguments:)` call this with
  `allowingRemainingValues: false`.
- `Database.execute(sql:arguments:)` walks the SQL with the tail pointer:
  1. Each statement calls this with `allowingRemainingValues: true`, so it consumes only the
     positional values it used.
  2. After the last statement, any positional value left throws "wrong number of statement
     arguments".
  3. A comment-only tail is skipped.
- `makeStatement` throws `SQLITE_MISUSE` "Multiple statements found..." when the tail holds more
  than whitespace and comments.
- Probes (`PlainSQLiteTests/ArgumentTests` and step 0): mixed named and positional; one name used
  twice; a missing name; leftover values; positional values consumed across a multi-statement
  `execute`; `?NNN`. Each checks the error text and the bound values against GRDB.

### Statement cache

There are two `[String: Statement]` per connection, keyed by exact SQL text. `public` is filled by
`cachedStatement(sql:)`. `internal` holds record SQL, migrator SQL, `PRAGMA schema_version` and the
`tableExists` query.
- Statements are prepared with `sqlite3_prepare_v3(..., SQLITE_PREPARE_PERSISTENT, ...)`.
- A statement is reset when its use ends (`execute` returns, a cursor ends, errors or deinits,
  `fetchOne` returns) and at `endOperation` (active statements only). Every use rebinds every
  parameter.
- Statements are not invalidated on schema change, because SQLite re-prepares them.
- Both caches are cleared when the observed set changes and by `releaseMemory()`.
- **What is cached** follows the plan:
  - `cachedStatement` sites stay cached.
  - Ported query-builder sites use `makeStatement`, as GRDB's builder does (**probed**: GRDB's
    builder calls `makeStatement`). A site moves to the cache only with numbers (section 10, P2).
  - Record SQL is cached internally, as GRDB caches its own.

### Schema cache

```swift
struct SchemaCache { var lastSchemaVersion: Int32?; var main: Set<String>?; var temp: Set<String>? }  // lowercased names
```

**`tableExists(name)`:**
- Fills `main` lazily from `SELECT type, name FROM sqlite_master WHERE type IN ('table', 'view')`,
  then `temp` from `sqlite_temp_master`.
- Matches case-insensitively, as GRDB does. Tables only, in any schema: views and `sqlite_master` do not count (C2).

**Invalidation:**
- On the writer, a statement with `invalidatesSchemaCache` clears the cache after it runs. Any
  rollback clears it too.
- On readers, `read` runs `PRAGMA schema_version` inside its transaction and clears the cache when
  the version changed. A warm reader therefore sees `finishIfDone`'s `DROP TABLE`
  (`HistorySearchIndex.swift:249`).

**`releaseMemory()`:** on the writer queue it runs `sqlite3_db_release_memory`, clears both
statement caches and clears the schema cache. Readers are handled as in section 2.

## 6. Values, rows and records

### Value conversions (GRDB 7.12, per path)

| Swift | Binds as | Fast path (cursor or typed fetch; column not NULL) | Strict path (owned row) |
|---|---|---|---|
| `Int` | integer | `Int(exactly: column_int64)`; SQLite's conversion, never throws on a non-NULL value (`'abc'` gives 0, `'2024-01-02'` 2024, `1e308` `Int.max`) | integer; real in range, rounded toward zero (C1) |
| `Int64` | integer | `column_int64` (as `Int`) | integer; real in range, rounded toward zero (`0.5` gives 0; C1) |
| `Double` | real; NaN binds NULL **(probed)** | `column_double` | integer or real |
| `Bool` | integer 0/1 | `column_int64 != 0`; SQLite's conversion, so text `'1'` gives true, `'abc'` and real `0.5` give false (**source**: `G/Core/Support/StandardLibrary/StandardLibrary.swift:25`) | integer or real only (`!= 0`); text and blob give nil (**source**: `StandardLibrary.swift:97-103`) |
| `String` | text, by byte count (NULs kept, **probed**) | `column_text` + `column_bytes`; SQLite converts any type (`SELECT 5` gives "5", **probed**) | text; blob as UTF-8; integer and real give nil (**probed**) |
| `Data` | blob; empty `Data` binds a zero-length blob, `typeof` = `blob` **(probed)** | `column_blob` + `column_bytes` | blob; text as UTF-8 |
| `Date` | text `yyyy-MM-dd HH:mm:ss.SSS`, UTC, en_US_POSIX `DateFormatter` | integer or real: seconds since 1970 (`column_double`); text: `SQLiteDateParser`, then UTC Gregorian `Calendar.date(from:)`; blob: nil | the same rules |
| `UUID` | a 16-byte blob, as GRDB binds a raw `UUID` (C1); Plain's tables bind `uuidString` explicitly | text via `UUID(uuidString:)`, any case (**probed**); 16-byte blob | the same |
| `URL` | text `absoluteString` | via `String`, then `URL(string:)` | the same |
| `RawRepresentable` | the raw value | the raw value's path, then `init(rawValue:)` | the same |

**Oracle (C1):** S0's `values.json` and `date-parser.json` (34 stored values × 9 types × 7 read
paths, 29 bindings, 33 date texts, all recorded on GRDB 7.12) are the exact contract for this
table. `PlainSQLiteTests/Values/` holds a copy and `ValueGoldenTests` checks every cell on the
PlainSQLite API. Where this table and the oracle disagree, the oracle wins; the rows above are
corrected to it.

**Correction from revision 1:** the round-1 probe read text `'1'` as `true` on both paths. Its
column was declared `BOOLEAN`, whose NUMERIC affinity had already stored the value as integer 1.
Step 0's value probes use an untyped column (`CREATE TABLE p (v)`) and check each path separately.
Plain's boolean columns have NUMERIC affinity, so stored text never reaches either path in
practice. The probes pin it anyway.

**NULL and failure rules:**
- **Scalar `fetchOne` returns `nil`** both for no row and for a row whose value is NULL (**source**:
  `G/Core/DatabaseValueConvertible.swift:349`).
- `fetchAll` and `fetchSet` of a non-optional type **throw** on a NULL value.
- Every typed fetch, and every record decode, **throws** on a non-NULL value that fails conversion,
  and on NULL into a non-optional record property.
- `Row` subscripts **trap** where GRDB's do. A missing column is `nil` through an optional
  subscript and a trap through a non-optional one.

**Paths:**
- Records and typed fetches use the fast path.
- A borrowed `Row` uses the fast path; an owned one uses the strict path, as GRDB's cursor rows and
  copied rows do.

**Dates:** the identity required is "a date read from the database, then written and read again,
is the same `Date`". `localWins` (`Sync.swift:913`) relies on it.
- Writes round to the nearest millisecond through `DateFormatter` (**probed**: 1.0015 s is stored
  as `.002`, 1.9996 s as `02.000`).
- Reads give the `Calendar` result, which is not the nearest double (**probed**: `.002` reads back
  as 1.0019999742507935).
- Both halves are copied, not reimplemented (section 11, Q2).

**Parser** (copied):
- Accepts `YYYY-MM-DD`, then optionally ` ` or `T` followed by `HH:MM[:SS[.S+]]`. Fraction digits
  after the third are truncated (**probed**).
- Then an optional zone: `Z` or `±HH:MM` (not `±HHMM`, C1), only after a time (**probed**: `2024-01-02Z` is
  rejected).
- Time-only text is rejected for `Date`.

**Row name lookup:** case-insensitive, first match. An owned row shares one `RowLayout` per
statement (`names`, plus `index` keyed by lowercased name, first index kept).

```swift
enum RowStorage {
    case borrowed(unowned Statement, generation: UInt32)   // debug: trap if statement.rowGeneration moved on
    case owned(RowLayout, ContiguousArray<DatabaseValue>)
}
```

### Records

```swift
package struct RecordTable: Sendable {
    package let name: String
    package let columns: [String]          // encoding order = SELECT projection = INSERT column list
    package let primaryKey: [String]
    package let updateColumns: [String]    // physical order (PRAGMA table_xinfo) minus the PK; fixed, test-verified
    package let insertSQL, updateSQL, upsertSQL, deleteByKeySQL, selectByKeySQL: String
    package let projection: String
    package func projection(alias: String) -> String
    package init(name: String, columns: [String], primaryKey: [String], updateColumns: [String])
}
package protocol StoredRecord {
    static var table: RecordTable { get }
    init(row: Row) throws                                            // decode(…, at:) in `columns` order
    func encode(into values: inout ContiguousArray<DatabaseValue>)   // `columns` order
}
package protocol RowIDRecord: StoredRecord { mutating func didInsert(rowID: Int64) }

extension StoredRecord {
    package func insert(_ db: Database) throws
    package func update(_ db: Database) throws                       // RecordNotFound when changesCount == 0
    package func upsert(_ db: Database) throws
    package func save(_ db: Database) throws                         // PK all NULL: insert; else update, insert on RecordNotFound
    package static func deleteOne(_ db: Database, key: some DatabaseValueConvertible) throws -> Bool
    package static func fetchOne(_ db: Database, key: some DatabaseValueConvertible) throws -> Self?
    package static func fetchOne(_ db: Database, sql: String, arguments: StatementArguments = []) throws -> Self?
    package static func fetchAll(_ db: Database, sql: String, arguments: StatementArguments = []) throws -> [Self]
    package static func fetchAll(_ statement: Statement, arguments: StatementArguments = []) throws -> [Self]
}
extension RowIDRecord {
    package mutating func insert(_ db: Database) throws              // then didInsert(rowID: db.lastInsertedRowID)
    package mutating func save(_ db: Database) throws
}
```

**SQL shapes**, with GRDB's exact quoting and spacing (**probed**):

```
insert: INSERT INTO "t" ("a", "b", "c") VALUES (?,?,?)
update: UPDATE "t" SET "b"=?, "c"=? WHERE "a"=?          (SET in physical order; PK columns joined with " AND ")
upsert: INSERT INTO "t" ("a", "b", "c") VALUES (?,?,?) ON CONFLICT DO UPDATE SET "b" = "excluded"."b", "c" = "excluded"."c"
delete: DELETE FROM "t" WHERE "a" = ?
select: SELECT <projection> FROM "t" WHERE "a" = ?
```

**Guards:**
- **Projection:** in debug builds, each record fetch from caller SQL checks once per statement that
  the column names equal `table.columns`, case-insensitively.
- **Physical order:** `RecordTableTests` migrates a fresh database and asserts that `updateColumns`
  equals `PRAGMA table_xinfo` order, restricted to `columns` minus the PK. For `HistoryPlace` it
  also asserts that `searchOrder` is absent.

**The 10 records** (encoding order; `*` marks the PK):

| Record | Table | Columns | Kind | Writes | Notes |
|---|---|---|---|---|---|
| `HistoryVisit` | `historyVisit` | id\*, url, title, visitedAt, kind | RowID | insert | `kind` added in v3 |
| `HistoryPlace` | `historyPlace` | id\*, url, address, title, visitCount, lastVisitedAt, frecency | RowID | insert, update | never `searchOrder`; `recordVisit` runs inside migration v2 |
| `Favorite` | `favorite` | id\*, url, title, position | RowID | insert | |
| `ReadingListItem` | `readingListItem` | id\*, url, address, title, siteName, excerpt, addedAt, readAt, copyLength | RowID | save, insert, update | |
| `ClosedTabRecord` | `closedTab` | rowID\*, batchID, tabPosition, closedAt, id, windowID, windowIndex, previousTabID, pane, wasFocused, splitID, splitSide, splitFocused, url, title, openerID, isPinned, createdAt, lastActiveAt, thumbnailFile, thumbnailRevision, profileID | plain (rowID NULL on insert) | insert | physical order ends …thumbnailRevision, profileID, splitID, splitSide, splitFocused |
| `TabRecord` | `tab` | id\*, url, title, position, lastActiveAt, isArchived, archivedAt, windowID, openerID, isPinned, createdAt, thumbnailFile, thumbnailRevision, profileID | plain | upsert | encoding order = physical order |
| `ProfileRecord` | `profile` | id\*, name, position | plain | none (cached raw upsert) | |
| `TabWindowRecord` | `tabWindow` | id\*, position, panes, focusedPane, profileID, splits | plain | insert | |
| `Favicon` | `favicon` | host\*, data, updatedAt | plain | upsert | |
| `DownloadEntry` | `download` | id\*, fileName, sourceURL, bytes, finishedAt | plain | save (UUID PK: update first) | |

The column lists come from today's stored properties, in declaration order, which is the order a
synthesized `Codable` encodes and GRDB keeps. The encoding oracle (plan, step 1) proves each list
against a frozen GRDB copy of the record.

The public records keep `Codable`, `Hashable`, `Sendable` and `Identifiable`. Their GRDB
conformances move to `SQLiteBridge/GRDBRecordConformances.swift` in step 1 and are deleted at
close-out. No code outside Storage uses them (verified by grep).

## 7. Step 1 backend over GRDB, and the step 2 swap

### Step 1: the contract over GRDB (`Backend/*.swift`, `import GRDB`)

| Contract | Step 1 implementation |
|---|---|
| `GRDBWriterAdapter` (`GRDBAdapter.swift`, internal) | **one adapter for both GRDB writers**, frozen with two concrete initializers: `convenience init(pool: GRDB.DatabasePool) { self.init(pool, releaseMemory: { pool.releaseMemory() }) }`, `convenience init(queue: GRDB.DatabaseQueue) { self.init(queue, releaseMemory: { queue.releaseMemory() }) }`, and the private designated `init(_ writer: any GRDB.DatabaseWriter, releaseMemory: @escaping @Sendable () -> Void)`. GRDB 7.12 declares `releaseMemory()` only on the concrete `DatabasePool` (`G/Core/DatabasePool.swift:164`) and `DatabaseQueue` (`G/Core/DatabaseQueue.swift:136`), not on its writer protocol, so the closure is captured where the concrete type is known. The pool serves file databases, and the queue serves in-memory ones (`AppDatabase.swift:73`). `read`, `write` and `writeWithoutTransaction` forward with `{ try body(Database(grdb: $0)) }`; GRDB keeps its cancellation. `bootstrapWrite` maps to `barrierWriteWithoutTransaction`, and `bootstrapRead` to the synchronous `read`; both are on GRDB's writer and reader protocols, so both kinds work. `releaseMemory()` calls the captured closure. `observe` is described below. A `DatabaseQueue` gives the in-memory semantics (reads under `query_only`) by itself. |
| `Database` | wraps `unowned let grdb: GRDB.Database`, created per closure call. `execute(sql:arguments:)` forwards; GRDB runs the same binding algorithm (source, section 5). `changesCount`, `totalChangesCount`, `lastInsertedRowID`, `isInsideTransaction`, `tableExists` and `checkpoint` forward. `afterNextTransaction(onCommit:onRollback:)` forwards as `grdb.afterNextTransaction(onCommit: { g in onCommit(Database(grdb: g)) }, onRollback: { g in onRollback(Database(grdb: g)) })`: both closures are `@Sendable` and capture only the `@Sendable` callbacks, never a wrapper (source: `G/Core/TransactionObserver.swift:115-125`). `trace` maps `TraceEvent.statement`. |
| `Statement` | wraps `GRDB.Statement`. `execute` forwards. `start(arguments:)` resolves the bindings with Plain's `extractBindings`, then creates `GRDB.Row.fetchCursor(grdbStatement, arguments: StatementArguments(resolvedPositional))`. Positional values in parameter-index order bind the same in GRDB. `step()` is `try cursor.next() != nil`, then `rowGeneration += 1`. `reset()` drops the cursor; GRDB's `RowCursor.deinit` resets the statement (source: `G/Core/Row.swift:1695-1699`). `sqliteStatement` is `grdbStatement.sqliteStatement`, which is public. So decoding is Plain's code from step 1 on, and GRDB still runs its cancellation checks and observation bookkeeping on every step. |
| `DatabasePool` | the contract initializer builds a `GRDB.DatabasePool` with today's configuration (`Configuration.label`, `prepareDatabase` running `prepare(Database(grdb:))`, default QoS) and forwards everything to an internal `GRDBWriterAdapter`. |
| `InMemoryDatabase` | the same, over `GRDB.DatabaseQueue(configuration:)`. |
| `observe` | `ValueObservation.tracking { try fetch(Database(grdb: $0)) }`, plus `.removeDuplicates()` when asked, consumed with `.values(in:)` into the stream that `DatabaseObservation` starts per iterator (C10). Debug builds assert, through `handleEvents(willTrackRegion:)`, that the region's tables equal `tracking`. |
| `DatabaseFunction` | a `GRDB.DatabaseFunction` with `pure: false`, converting arguments both ways. |
| `GRDBBridge.swift` (`package`, step 1 only, deleted at X) | `package static func bridging(_ db: GRDB.Database) -> Database`, `package var grdb: GRDB.Database`, `package func makeWriter(wrapping pool: GRDB.DatabasePool) -> any DatabaseWriter` and `package func makeWriter(wrapping queue: GRDB.DatabaseQueue) -> any DatabaseWriter`, which call the matching adapter initializer. These are thin `package` doors onto the internal adapter, used only by `Storage/SQLiteBridge/` and `AppDatabase.swift`. |

**Construction paths during step 1:**

| Phase | `AppDatabase.open` | `AppDatabase.inMemory()` |
|---|---|---|
| F to X | builds `GRDB.DatabasePool` as today; `grdbWriter = pool`; `writer = makeWriter(wrapping: pool)` | builds `GRDB.DatabaseQueue(configuration:)` as today; `grdbWriter = queue`; `writer = makeWriter(wrapping: queue)` |
| from X | `writer = DatabasePool(path:label:prepare:)` | `writer = InMemoryDatabase(label:prepare:)` |

In both phases there is exactly one connection set per database. `writer` and `grdbWriter` share it,
so state never splits. The private `AppDatabase.init` takes `(writer: any PlainSQLite.DatabaseWriter,
grdbWriter: any GRDB.DatabaseWriter)` from F to X, and only `writer` from X on.

In step 1, GRDB owns connections, queues, hooks, cancellation, caches and observation. Plain owns
the SQL, value coding, records, the migrator and the API.

### Step 2: the swap

Step 2 changes only `Sources/PlainSQLite/Backend/` and `Tests/PlainSQLiteTests/`:
- It rewrites the six contract files over the C API and adds the private files listed in
  section 1.
- It deletes `GRDBAdapter.swift` and the GRDB code in the contract files, which it rewrites. It
  also deletes `GRDBBridge.swift`, which X also deletes. A delete on both sides merges cleanly.
- It drops `GRDB` from `PlainSQLite`'s dependencies.

A step 2 diff that touches anything else fails review, unless it only adds tests.

`DatabaseFunction` in step 2:
- Registered with
  `sqlite3_create_function_v2(db, name, nArg, SQLITE_UTF8 | (pure ? SQLITE_DETERMINISTIC : 0), box, xFunc, nil, nil, destroy)`.
- The box is a retained `Unmanaged<DatabaseFunction>`, released in `destroy`.
- Errors go to `sqlite3_result_error`.

## 8. Step 0 harness

The harness lives in `Tests/StorageTests/Harness/`.
- It is written against the API subset, which has the same spelling on GRDB and on `PlainSQLite`.
  In step 1 its files swap `import GRDB` for `import PlainSQLite`.
- `HarnessBackend.swift` holds the two spots that differ between backends: attaching a trace and
  registering a test function.
- The encoding oracle and cross-open files live in `Tests/StorageTests/Oracle/`. They import both
  modules with qualified names until step 3.

### SQL capture (review items 9, round 1 and round 2)

**What can be captured losslessly, and where:**
- **S0 (GRDB):** neither SQLite nor GRDB can return a bound value.
  - SQLite has no getter for a parameter's value: only `sqlite3_bind_*` setters,
    `sqlite3_bind_parameter_count`, `sqlite3_bind_parameter_name` and `sqlite3_expanded_sql`.
  - GRDB's `TraceEvent` exposes only SQL text.
  - GRDB's query builder prepares transient statements (`makeStatement`) that no API can reach.
  - The plan forbids production changes in S0.

  So the S0 oracle stores what is observable. `sqlite3_expanded_sql` is lossy: it renders REAL
  with `%!.15g` and cuts TEXT at the first NUL. The review verified this: `a\0b` and `a\0c` both
  render as `'a'`, and `1.0000000000000002` renders as `1.0`. S0 therefore pairs the expansion
  with lossless witnesses in the dumps and results.
- **C onward (`PlainSQLite`, both backends):** a typed binding tap. Every statement start and every
  `execute` passes its resolved bindings, the output of `extractBindings`, to
  the listeners tests add with `BindingTap.addListener(_:) -> ListenerToken` and remove with
  `removeListener(_:)` (amended at X: one owner for the whole `swift test` process, so no test
  replaces or clears another's listener). Production has none; the cost then is one load and one
  branch.
  `BindingRecord { sql: String; values: [DatabaseValue] }` keeps TEXT bytes and `Double` bits
  exactly. In step 1 the GRDB backend receives exactly these values, because Plain resolves them
  before handing them to GRDB (section 7). So the tap is the real binding on both backends.

```swift
struct CapturedStatement: Codable, Equatable {
    var index: Int                       // order inside the step, kept
    var sql: String                      // sqlite3_sql, normalized
    var expanded: String                 // sqlite3_expanded_sql, byte for byte, then normalized
    var parameterNames: [String?]        // per parameter index
    var readonly: Bool
    var decodedArguments: [CapturedValue]   // S0: decoded from `expanded`; supplementary only
    var typedArguments: [TypedValue]?       // C onward: from the tap; nil in S0 goldens
}
enum TypedValue: Codable, Equatable {    // lossless
    case null, integer(Int64), realBits(UInt64), text(hexUTF8: String), blob(hex: String)
}
```

**S0 input rule** (revision 4, lead decision): S0 itself cannot record exact bindings, so
ambiguity is kept out of the S0 goldens instead.
- **Ambiguous** means a REAL whose shortest round-trip form has more than 15 significant digits,
  or a TEXT or BLOB containing a NUL byte. These are exactly the values `sqlite3_expanded_sql`
  can collapse.
- Scenarios pass every API input through `ScenarioInputs`, which records each value exactly.
- An ambiguous input may reach a bound argument only if the scenario declares a witness: a stored
  cell or a result path whose recorded exact value (bits or bytes, change 3) equals the input.
- `ScenarioInputCheck` runs after every scenario and fails it on an ambiguous input that has no
  matching witness.
- The same check flags **captured** positions that may hide a production-computed ambiguous
  value: a REAL whose decoded text has 15 significant digits, or a TEXT literal that ends at a NUL
  boundary. These are matched by statement index and parameter index.
- Each flagged position needs a witness, or an entry with its reason in
  `Goldens/lossy-positions.json`. The lead reviews that file when S0 lands.

**Gate, S0 to step 1** (every lane and X), per statement at the same index:
1. **Shape.** If the step 1 `sql` equals S0's `sql`, the parameter mapping is the identity.
   Otherwise the pair `(S0 sql, step 1 sql)` must match one allowlist entry exactly, and that
   entry's shape rule is validated on its own:

   | Allowlist kind | Shape rule checked | Parameter mapping |
   |---|---|---|
   | Projection expansion (`SELECT *`, `SELECT t.*`, key select via `RecordTable.selectByKeySQL`) | Only the result-column list differs; with it removed, both texts are byte-identical. The new list names exactly the record's `RecordTable.columns`, with the alias if any. | identity: the replaced projection contains no parameters |
   | `RETURNING "rowid"` removed from a record upsert | The S0 text equals the step 1 text plus ` RETURNING "rowid"` | identity: the removed clause contains no parameters |

   Every allowlist entry carries `kind` and `mapping`: an array where `ours[i]` binds
   `s0[mapping[i]]`. An entry without both is rejected. A new kind needs a design change.
2. **Bindings.** Prepare **S0's** `sql` on a scratch connection with the migrated schema. Bind step
   1's tapped `typedArguments` through the mapping, then call `sqlite3_expanded_sql`. The result,
   normalized, must equal S0's `expanded` byte for byte. SQLite renders both sides, so no
   reimplemented expansion rules can drift.
3. `parameterNames` (mapped) and `readonly` must be equal.
4. Witnesses: the S0 input rule makes every ambiguous S0 binding visible in an exact dump cell or
   result. A step 1 value that differs only where the expansion collapses therefore fails as a
   dump or result difference.

**Residual risk:** a change confined to the digits after the 15th of a production-computed double,
or to the bytes after a NUL, at a read-only position listed in `lossy-positions.json`, passes the
S0 to step 1 gate. The step 1 to step 2 gate is exact.

**Gate, step 1 to step 2** (K, after rebasing): `typedArguments` are compared exactly, bit for bit
and byte for byte, against step 1 goldens recorded at X. Step 1 has then passed the S0 gate, so
step 2 has a lossless oracle with no exceptions.

**Normalization:**
- One `Normalizer` maps UUIDs, SQLite-clock and Swift-clock timestamps, and rowids to placeholders,
  as the plan says.
- It applies the same mapping token by token to `sql`, `expanded`, the decoded and typed arguments,
  and the dumps. So relations between arguments and rows hold.
- Statement order inside a step is kept and compared.
- Allowlist entries (`sql-allowlist.json`) are `{grdb, ours, kind, mapping, reason}` over
  normalized `sql`. They are validated and their bindings checked as in "Gate, S0 to step 1".

**Query plans:**
- For each distinct application `SELECT`, the replay prepares the unexpanded `sql` and binds that
  statement's arguments as parameters, not literals, so plans match production. Step 1 and step 2
  bind `typedArguments`. S0 binds `decodedArguments`: a 15-digit REAL or a NUL-cut TEXT cannot
  change a plan, because no index or `WHERE` term in Plain's schema depends on those digits or
  bytes.
- It runs `EXPLAIN QUERY PLAN` on the plan fixture: a copy of `current.sqlite`, seeded by the
  scenario. Neither side runs `ANALYZE`, so both plan without statistics, as production does today.
- The source of each argument is the first capture of that statement. Plans are compared with `id`
  and `parent` dropped.

**Housekeeping filter**, dropped before comparing (**probed** on GRDB):
- `PRAGMA database_list`
- `SELECT type, name, tbl_name, sql FROM sqlite_master`
- `PRAGMA main.table_xinfo(…)`, `PRAGMA main.table_list(…)`, `PRAGMA main.index_list(…)` and
  `PRAGMA main.index_info(…)`
- `PRAGMA schema_version`
- Plain's own `SELECT type, name FROM sqlite_master …`
- the `grdb_issue_102` statements

### Files

```
Tests/StorageTests/
  Harness/   Transcript.swift, Normalizer.swift, SQLLexer.swift, SQLRecorder.swift, Goldens.swift, HarnessBackend.swift
  Scenarios/ History, Favorites, Tabs, ClosedTabs, ReadingList, SiteSettings, DownloadsFavicons, PrivacyReport,
             InputHistory, Settings, Import, Maintenance, Sync, Profiles  (one *Scenarios.swift each)
  Contract/  ValueProbeTests, DateParserTests, ArgumentProbeTests, SchemaGoldenTests, MigrationCheckpointTests,
             FixtureOpenTests, QueryPlanTests, ReaderOpenTests
  Goldens/   transcripts/*.json, schema.json, migrations/<identifier>.json, plans/*.json, sql-allowlist.json,
             values.json (the section 6 table as data)
  Fixtures/  current.sqlite, v1.sqlite, v4.sqlite, v11.sqlite, v12-mid-move.sqlite, v15.sqlite, manifest.json
Tests/PlainSQLiteTests/   (step 1 creates; step 2 adds)
  ContractTests (values from a copy of values.json, arguments, cursors, transactions, cancellation, callbacks,
  observation, reader pool, memory release, functions, tableExists, checkpoint)
```

**Package and fixture rules:**
- `StorageTests` gets `resources: [.copy("Goldens"), .copy("Fixtures")]`. `PlainSQLiteTests` gets
  `.copy("Values")` (a copy of `values.json`; a test asserts the two copies are equal).
- `PLAIN_REGENERATE_GOLDENS=1` writes the goldens, then fails, so the diff is reviewed.
- Fixtures are generated once in step 0 (`PLAIN_REGENERATE_FIXTURES=1`) and never again. A guard
  test checks their SHA-256 against `manifest.json`.
- Tests copy fixtures to a temp directory and delete it in `tearDown`.

**Reader open** (`ReaderOpenTests`) decides plan item "READONLY vs `grdb_issue_102`":
1. Write a WAL database.
2. Checkpoint with TRUNCATE.
3. Close it and delete `-wal` and `-shm`.
4. Open a pool and read from 5 concurrent readers, first while the writer is idle, then while it
   writes.
5. Assert that no `SQLITE_CANTOPEN` and no `SQLITE_READONLY_*` occurs.

## 9. Work order, inventory and lanes (review item 11)

The plan's order holds: step 0 lands first, step 1 lanes run in parallel only after the API lands,
and step 2 changes only the backend. The module split turns "only the backend" into a compiler
fact. Step 2 builds and tests `PlainSQLite` alone, so it can run in parallel with the step 1 lanes
from the moment the contract exists.

### Execution order

Every unit below is one implementer in one worktree, created with `wt switch --create <branch>`
(`wt` is worktrunk) and removed with `wt remove` after it merges. Step 1 units merge into an
integration branch, `own-sqlite-step1`. Nothing reaches `dev` until a whole step is green and has
had its Codex review and device perf gate.

```
dev ──► S0 ─────────────────────────────────────────► (dev) ─► S1 lands ─► S2 lands ─► S3
          own-sqlite-step1: C ─► F ─┬─► M ─┐
                                    ├─► A ─┼─► X ──────► (dev)
                                    └─► B ─┘
          own-sqlite-backend:  (from C) K ─────────────────── rebase on dev after S1 ─► (dev)
```

| # | Unit (branch) | Base | Touches | Must be green to merge |
|---|---|---|---|---|
| S0 | **Step 0** (`own-sqlite-step0`) | `dev` | `Tests/StorageTests/{Harness,Scenarios,Contract,Goldens,Fixtures}`, `Package.swift` (test resources) | suites (plan 5), device perf gate, one Codex review; **lands on `dev` first** |
| C | **Contract** (`own-sqlite-contract`): the small first commit | `own-sqlite-step1` (= `dev` after S0) | new `Sources/PlainSQLite/**` (frontend + backend over GRDB), new `Tests/PlainSQLiteTests/**`, `Package.swift` (target, `MemberImportVisibility`). **No Storage file.** | `swift build --target PlainSQLite`; `PlainSQLiteTests`; all existing suites unchanged |
| F | **Freeze** (`own-sqlite-freeze`): Storage scaffolding, mechanical only | C merged | see "F in detail" | full suites, transcripts, SQL gate, schema golden, encoding oracle |
| M | **Lane M**, migrations (`own-sqlite-lane-m`) | F merged | `Schema.swift`, `HistorySearchIndex.swift`, `SyncSchema.swift`, `HistoryRecords.swift`, `SQLiteBridge/GRDBMigrator.swift` (bridge calls only), `Shims+LaneM.swift`; tests: `SearchIndexTests`, `MigrationCheckpointTests`, `SchemaGoldenTests`, `FixtureOpenTests` | suites, transcripts, migration checkpoints byte for byte, fixtures |
| A | **Lane A**, history and search (`own-sqlite-lane-a`) | F merged | `History.swift`, `HistoryRecorder.swift`, `InputHistory.swift`, `PrivacyReportRows.swift`, `Import.swift`, `Maintenance.swift`, `Shims+LaneA.swift`; tests: `HistoryTests`, `HistoryScreenTests`, `OmniboxPerformanceTests`, `RankingStoreTests`, `SuggestionRankingTests`, `ImportTests`, `PrivacyReportTests`, `MaintenanceTests`, `ComplexityCurveTests` | suites, transcripts, SQL gate, plans, perf tests (plan 6, macOS) |
| B | **Lane B**, tabs, sync and the rest (`own-sqlite-lane-b`) | F merged | `Tabs.swift`, `TabSessionWriter.swift`, `Favorites.swift`, `ReadingList.swift`, `Favicons.swift`, `Downloads.swift`, `SiteSettings.swift`, `SettingsStore.swift`, `Sync.swift`, `Shims+LaneB.swift`; tests: `SiteSettingsTests`, `ProfileStorageTests`, `SyncStorageTests`, `TabSessionTests`, `TabSessionPerformanceTests`, `ReadingListTests`, `OpenTabParityTests`, `CloudSyncTests/FakeCloud.swift` | the same |
| X | **Close-out** (`own-sqlite-closeout`) | M, A, B merged | delete `Storage/SQLiteBridge/`, `PlainSQLite/Backend/GRDBBridge.swift` (cross-module exposure only; `GRDBAdapter.swift` and the GRDB-backed contract files stay until K), `AppDatabase.grdbWriter`, `grdbMigrator`, `StorageWriters.grdb`; switch `AppDatabase` to `DatabasePool(path:label:prepare:)` and `InMemoryDatabase(label:prepare:)`; record the step 1 typed-binding goldens | grep gate (below), full suites, transcripts, perf (plan 6), device perf gate, Codex review; then **`own-sqlite-step1` lands on `dev`** |
| K | **Step 2 backend** (`own-sqlite-backend`) | C's commit | only `Sources/PlainSQLite/Backend/**`, `Tests/PlainSQLiteTests/**`, and `PlainSQLite`'s dependency line in `Package.swift` | while S1 is open: `swift build --target PlainSQLite` + `PlainSQLiteTests`. After S1 lands: rebase on `dev`, then every plan step 2 gate (transcripts, SQL gate, contract, cross-open, FTS integrity, perf A/B against step 1, device upgrade check), Codex review, then land on `dev` |
| S3 | **Step 3** (`own-sqlite-step3`) | S2 on `dev` | `Package.swift`, `Package.resolved`, `Tests/StorageTests/Oracle/`, docs | plan step 3 |

**Merge order:** S0 to `dev`. Then C, F, then M, A and B in any order, into `own-sqlite-step1`.
Each lane rebases on the integration branch before it merges. M should go first because it is the
smallest. Then X, then `own-sqlite-step1` to `dev`. Then K, rebased, to `dev`. Then S3. K runs from
the moment C merges until S1 lands, without waiting.

**Contract changes:** if K or a lane needs a contract change, it lands as its own commit on
`own-sqlite-step1`, with the GRDB backend and the contract tests updated. K then rebases on that
commit (it is still a descendant of C). There are no silent edits to `Backend/` from step 1 units,
and none to frontend files from K.

### F in detail (mechanical; makes the lanes independent)

1. **Moves, verbatim:**
   - `SyncSchema` and `SyncFlags` move out of `Sync.swift` into `SyncSchema.swift` (lane M owns
     it).
   - `HistoryVisit`, `HistoryPlace` and `HistoryPlace.recordVisit` move out of `History.swift` into
     `HistoryRecords.swift` (lane M).
   - The 10 records' GRDB conformances (`FetchableRecord`, `…PersistableRecord`,
     `databaseTableName`, UUID strategies, `didInsert(_: InsertionSuccess)`) move into
     `SQLiteBridge/GRDBRecordConformances.swift`.
   - Today's GRDB migration bodies move into `SQLiteBridge/GRDBMigrator.swift` as
     `AppDatabase.grdbMigrator`.
2. **Renames, sources and tests:**
   - `writer` becomes `grdbWriter`, and `AppDatabase.migrator` becomes `AppDatabase.grdbMigrator`.
   - The new `writer: any PlainSQLite.DatabaseWriter` wraps the same GRDB writer through
     `makeWriter(wrapping:)`, on both construction paths (section 7). Both see one database.
   - Production still migrates with `grdbMigrator` until lane M lands.
3. **Records:** add `Records/<Record>+Stored.swift` for all 10, plus `RecordTableTests` and the
   encoding oracle (`Tests/StorageTests/Oracle/`). Both conformances coexist. Their overloads
   differ by the `Database` parameter type, and `didInsert` differs by label.
4. **Writer-owning helpers:**
   - `HistoryRecorder`, `TabSessionWriter` and `DatabaseMaintenance` take
     `StorageWriters { let plain: any PlainSQLite.DatabaseWriter; let grdb: any GRDB.DatabaseWriter }`.
   - That changes only their initializer and `AppDatabase.swift:83-85`. Lanes then change helper
     internals only, never `AppDatabase.swift`.
5. **Memory:** add `AppDatabase.releaseMemory()` (it calls `writer.releaseMemory()`). Wire it in
   `ShellUI` for the main database and every `ProfileDatabases` entry, on
   `didReceiveMemoryWarningNotification` and `didEnterBackgroundNotification`. Add the `ShellUI`
   test.
6. **Harness:** the harness switches to `PlainSQLite` (`database.writer`, `HarnessBackend.swift`).
   It is the gate for every later unit.
7. **Bridges:**
   - `extension GRDB.Database { var plain: PlainSQLite.Database { .bridging(self) } }` in
     `SQLiteBridge/`, plus `PlainSQLite.Database.grdb` from `GRDBBridge.swift`.
   - Empty `Shims+LaneM/A/B.swift`.

### Bridge lifecycle (cross-lane calls)

A function defined in one lane's file and called from another lane's file is a cross-lane function.
Known instances, from a grep of the `db`-taking functions:
- `HistoryPlace.recordVisit` (M), called by `Schema` (M), `GRDBMigrator` and `Sync` (B).
- `HistoryPlace.rebuildPlaces` (A), called by `Sync` (B).
- `readingListMatches` (B), called by `History` (A).
- `HistorySearchIndex.create`, `readsFirstIndex` and `isMoving` (M), called by `Sync` (B),
  `History` (A) and `AppDatabase`.
- `recordHistoryClear` and `historyClears` (B), called by `History` (A).
- `InputHistory.*` (A), called by `Tabs` and `TabSessionWriter` (B).
- `PrivacyReportRows.*` (A), called by `Tabs`, `TabSessionWriter` and `Sync` (B).
- `SyncFlags.register` and `readSyncTracking` (M), called by `AppDatabase`.

The lane that starts at F re-runs the grep and completes the list in its `Shims` file header.

**Rules:**
- **Porting a cross-lane function:** the porting lane changes it to take `PlainSQLite.Database`.
  It then adds, in its own `Shims+Lane?.swift`, a forwarding overload that takes `GRDB.Database`
  and calls the new one with `db.plain`. Unported callers keep compiling unchanged.
- **Calling an unported function from ported code:** write `f(…, db.grdb)` with a `// BRIDGE`
  comment on the line.
- **Ownership:** each lane edits only its own `Shims` file and its own source files. M is the only
  lane that edits `GRDBMigrator.swift`; it does so only to call ported migration helpers through
  `db.plain`.
- **Close-out deletes:** every `Shims` file, both bridge extensions, `GRDBRecordConformances.swift`,
  `GRDBMigrator.swift`, `grdbWriter`, `StorageWriters.grdb` and `GRDBBridge.swift`. It keeps
  `GRDBAdapter.swift` and the GRDB-backed contract files, which K replaces.
- **Close-out grep gate:**
  - `import GRDB` appears only in `Sources/PlainSQLite/Backend/**` (the step 1 backend,
    **exempt until K replaces it**), `Tests/StorageTests/Oracle/` and `CloudSyncTests` oracle
    files.
  - No `package` declaration in `PlainSQLite` mentions a GRDB type.
  - There are zero `BRIDGE` markers, zero `.grdb` and `Database.bridging` uses outside
    `PlainSQLite/Backend/`, and no reference to `grdbWriter` or `grdbMigrator`.
  - After K lands, the gate tightens: `import GRDB` only in test oracle files, and step 3 removes
    those.

### Inventory (Storage, 2026-12-04; counts approximate)

| File | Query builder | Records | Raw execute | Typed fetch | Row fetch | Writer access | Unit |
|---|---|---|---|---|---|---|---|
| AppDatabase | 0 | 0 | 1 | 0 | 0 | 4 | F, X |
| Schema | 0 | 1 | 2 | 1 | 1 | 0 | M |
| HistorySearchIndex | 0 | 1 | 14 | 2 | 1 | 1 | M |
| SyncSchema (moved from Sync) | | | | | | | M |
| HistoryRecords (moved from History) | | | | | | | M |
| History (rest) | 10 | 6 | 15 | 2 | 8 | 11 | A |
| HistoryRecorder | 0 | 0 | 0 | 0 | 0 | 5 | A |
| InputHistory | 0 | 0 | 5 | 0 | 1 | 0 | A |
| PrivacyReportRows | 0 | 2 | 4 | 0 | 2 | 1 | A |
| Import | 3 | 3 | 7 | 3 | 2 | 5 | A |
| Maintenance | 0 | 0 | 14 | 4 | 0 | 8 | A |
| Tabs | 9 | 0 | 0 | 1 | 0 | 5 | B |
| TabSessionWriter | 4 | 6 | 3 | 5 | 0 | 4 | B |
| Favorites | 7 | 2 | 2 | 3 | 1 | 8 | B |
| ReadingList | 9 | 2 | 2 | 2 | 1 | 11 | B |
| Favicons | 4 | 1 | 0 | 0 | 0 | 5 | B |
| Downloads | 3 | 1 | 0 | 0 | 0 | 4 | B |
| SiteSettings | 0 | 6 | 16 | 3 | 5 | 16 | B |
| SettingsStore | 0 | 1 | 2 | 1 | 1 | 4 | B |
| Sync (rest) | 12 | 9 | 47 | 26 | 13 | 29 | B |

Typed fetches in use today: `Int.fetchOne` 31, `Row.fetchAll` 30, `String.fetchAll` 21,
`Row.fetchOne` 12, `String.fetchOne` 9, `Data.fetchOne` 7, `Bool.fetchOne` 6, `Int64.fetchAll` 4,
`Date.fetchOne` 3, `UUID.fetchSet` 2, `Row.fetchCursor` 2, and `Int.fetchAll`, `Double.fetchOne`
and `Date.fetchAll` once each.

| Test idiom today | After the owning lane ports it |
|---|---|
| `DatabaseQueue()` + `AppDatabase.grdbMigrator.migrate(queue, upTo:)` (after F) | `InMemoryDatabase()` + `AppDatabase.migrator.migrate(_, upTo:)` |
| `db.create(virtualTable:)` (SearchIndexTests:15) | raw SQL |
| `plainFailOnce` (TabSessionTests:299,325) | `DatabaseFunction` + `DatabaseError(message:)` |
| `DatabasePool(path:)` (SearchIndexTests:221,297) | `DatabasePool(path:label:prepare:)` |

Every ported query-builder site takes its SQL and argument shape verbatim from the step 0 capture of
the scenario that exercises it. A builder site that no scenario reaches is a coverage gap: add the
scenario first, in the same lane.

## 10. Performance

| Budget | Path | Effect of this design |
|---|---|---|
| `suggestionsMs` (target 8.3, fail 50) | `addressBarCandidates`: one reader snapshot, cached statements, cursor early break | decoding by index; `endOperation` resets only the statements it stepped; same SQL and plans; one queue hop |
| `launchMs`, `searchFieldMs`, `lastTabMs` (target 150) | `AppDatabase.init` (open, WAL, migration check, 2 bootstrap reads), `readTabSession` | same statement count at open; migrator reads `grdb_migrations` once; generated projections |
| `memoryMB` (target 60) | statement and schema caches, reader count | GRDB's caching policy; `releaseMemory()` on warning and background |

**Rules:**
- **P1. Main thread:** every entry point is `async` except bootstrap (section 2). Debug builds
  assert `.notOnQueue(.main)` in `DatabasePool`'s `runSync`. `InMemoryDatabase` skips the
  assertion, because previews and the in-memory mode run on main today.
- **P2. Caching needs numbers.** A builder site moves to `cachedStatement` only when an existing
  perf test improves by more than 10% (the ratchet tolerance). It is recorded in `decisions.md`.
  Candidates: `ReadingList.marks(for:)` and the `Tabs.swift` session reads.
- **P3. Signposts:** keep `PerfSignposts`' maintenance and compaction intervals. Add debug-only
  `storage.read` and `storage.write` intervals in `SerialConnection`, with the queue wait as an
  event.
- **P4. Allocations and hops:**
  - `PlainSQLiteTests` adds `measure` benchmarks: 10k-row cursor decode, record `fetchAll`, and a
    1k-statement write transaction.
  - They report `XCTClockMetric`, `XCTCPUMetric` and `XCTMemoryMetric`.
  - Step 2 must match or beat step 1 on each. The queue hop count per operation is asserted: 1 per
    read or write (2 when a reader is opened).
- **Gates at steps 1 and 2** (plan 6): `OmniboxPerformanceTests` (p95 < 16 ms at 100k),
  `TabSessionPerformanceTests`, `ImportTests:306`, `SyncTrackingCostTests`, and
  `PLAIN_CURVES=1 ComplexityCurveTests`. Then the device perf gate. Step 2 is also compared with
  step 1: interleaved A/B, 5 runs each on the same machine, medians within 10%.

## 11. Risks and open questions

| # | Risk | Mitigation |
|---|---|---|
| R1 | Date decode differs from GRDB's in the last bit | Copy the `Calendar` route; differential test; `localWins` sync scenario |
| R2 | A late cancel interrupts the next operation | Interrupt, `uninstall` and suppression share one lock; 10k-iteration cancel-at-end test |
| R3 | A truncate plan cached before an observation registered misses a `DELETE` without `WHERE` | Clear the caches on observed-set change; contract test |
| R4 | DDL text drifts from GRDB's | Migrations copied from captures; schema golden; per-identifier checkpoints |
| R5 | Name shadowing picks a GRDB member silently | Separate module; `MemberImportVisibility`; only `Backend/` and bridges import GRDB; close-out grep |
| R6 | READONLY readers fail on a WAL file without `-wal`/`-shm` | The `grdb_issue_102` dance; `ReaderOpenTests` decides; fallback `READWRITE` + `query_only = 1` (plan) |
| R7 | A connection lacks `plain_sync_tracking()` | Registered in `prepare` on every connection; the cross-open test registers it in GRDB |
| R8 | The app forgets `releaseMemory()` | Wired in F, while GRDB still runs its own; `ShellUI` test; `memoryMB` gate |
| R9 | A borrowed `Row` used past its cursor | Debug `rowGeneration` check |
| R10 | GRDB behavior no transcript covers | Coverage checklist; uncaptured builder sites block the port |
| R11 | The step 1 contract hides a GRDB behavior that step 2 must reproduce | `PlainSQLiteTests` are written in C against the GRDB backend and must pass on both backends |
| R12 | A step 1 unit edits a step 2 file, or the reverse | Path ownership table; review rejects; the module boundary makes most violations compile errors |

**Open questions:**
- **Q1.** READONLY readers versus `query_only`: decided by `ReaderOpenTests` in step 0.
- **Q2.** A faster date decoder: only with bit equality proven on sampled milliseconds from 1970 to
  2100 plus every fixture. Decide after step 2's numbers.
- **Q3.** P2 cache candidates: decide with numbers in step 1.
- **Q4.** Closing idle readers in the background: measure the next foreground read on device in
  step 2.

## Deviations from the plan

1. **Builder constants stay bound parameters, not literals.** The plan says `isArchived == false`
   "stays `"isArchived" = 0`".
   - **Evidence:** GRDB 7.12 emits `WHERE "isArchived" = ?` with 0 bound (**probed**; source:
     `G/QueryInterface/SQL/SQLExpression.swift:1288-1294`). An empty `contains` is `WHERE ?` with 0
     or 1 bound (source: `SQLCollection.swift:104`).
   - **Change:** copy the unexpanded SQL and keep the parameter. `tab_on_isArchived_position` is not
     a partial index, so the plan is unchanged.
2. **Statement metadata has no written-table sets.**
   - **Evidence:** the update hook reports every changed row's table at run time, triggers
     included. Nothing else would read written-table metadata.
   - **Change:** metadata is the transaction effect, the `query_only` flag and DDL-ness, none of
     which a schema change can alter.
3. **"OMIT_AUTORESET" becomes explicit resets.**
   - **Evidence:** `SQLITE_OMIT_AUTORESET` is a compile-time option, and Plain uses the system
     SQLite.
   - **Change:** reset at end of use and at operation end (active statements only).
4. **The SQLite layer is its own module, `PlainSQLite`, not a folder inside Storage.**
   - **Evidence:** the plan's step 2 "changes only `SQLite/`", and its work order runs lanes once
     "the API lands". With the layer inside Storage, the step 2 backend cannot compile or run a
     test while Storage is half ported: it would share a module with files that still need
     GRDB-only bridges. A module lets step 2 build and test `PlainSQLite` alone, makes the backend
     boundary a compiler-checked surface, and keeps every type out of Storage's public API through
     `package` access.
   - **Layer rule:** `PlainSQLite` is below Storage, Foundation and SQLite only, with no UIKit or
     WebKit, and depends on GRDB only during step 1. It is Plain's own code, not a dependency. It
     gets one `decisions.md` line, written in C.

### Deviations recorded by lane C (the contract as built)

Each was checked against GRDB 7.12, which is what Storage observes today; the backend-agnostic
`PlainSQLiteTests` pin it, so lane K's backend must match.

- **C1. Value conversions follow S0's oracle, not section 6's first draft.**
  - Evidence: S0's `values.json`, recorded on GRDB 7.12; `StandardLibrary.swift:293-305`; `UUID.swift`.
  - Fast-path typed reads (typed fetches, cursor rows, record decoding) never throw on a non-NULL
    value for `Int`, `Int64`, `Double`, `Bool`, `String` and `Data`: SQLite converts (`'abc'` reads as
    0 and `false`, `'2024-01-02'` as 2024). Only `Date`, `UUID` and `URL` can throw there.
  - Strict `Int`/`Int64` round a REAL in range toward zero (`0.5` gives 0); they do not require exactness.
  - A raw `UUID` binds as a 16-byte BLOB, as in GRDB; it does not bind as text. Records and call
    sites that store text bind `uuidString`, as Storage does today.
  - The date parser takes `±HH:MM` zones only; `±HHMM` throws. The strict path also parses date
    text held in a BLOB.
  - Date text containing a NUL: GRDB hits a debug assert in its parser (`SQLiteDateParser.swift:18`);
    PlainSQLite drops the assert and **throws** on every path: TEXT or BLOB, owned or borrowed
    row, typed fetch or record. The parser reads the value's full UTF-8 byte count, never
    `strlen`, so a valid date followed by a NUL (`'2024-01-02' || char(0) || 'x'`) fails too. This is the one recorded difference
    from the oracle; `ValueGoldenTests` checks it explicitly.
  - `URL` has no fast path, as in GRDB, so `URL.fetchOne` does not exist; rows decode it.
  - NaN binds NULL; ±infinity bind as REAL and SQLite expands them as `Inf`/`-Inf`. The binding tap
    records the exact bits.
  - The design's "a test asserts the two copies are equal" waits until S0's goldens and
    `PlainSQLite` share a branch; until then the copy is byte-identical to `own-sqlite-s0`.
- **C2. `tableExists` counts tables only**, in any schema (main, temp, attached). Views and
  `sqlite_master` do not count. Evidence: `G/Core/Database+Schema.swift:218-226` (`type: .table`).
- **C3. `Statement.sql` is trimmed**: `sqlite3_sql` without leading or trailing whitespace and `;`,
  as GRDB's `Statement.sql` (`G/Core/Statement.swift:73-78`). `BindingRecord.sql` and
  `TraceEvent.sql` use it, so the tap matches across backends.
- **C4. Step 1 observation tracks explicit regions.** The GRDB backend uses
  `ValueObservation.tracking(regions: tables.map(Table.init), fetch:)`; it does not use
  `tracking { }` with a debug region assert. GRDB then tracks exactly the declared tables,
  case-insensitively, as step 2's registry does, and no region description needs parsing.
- **C5. A borrowed `Row` keeps strong references** to its statement and its cursor. The design
  said `unowned`. Evidence: Swift may release a cursor after its last use, which would reset the
  statement under a live row (a probe crashed on exactly that). The `rowGeneration` check still
  catches a row used after its cursor moved on.
- **C6. Empty arguments are checked.** `db.execute(sql:)` on SQL with parameters and no
  arguments throws "wrong number of statement arguments". GRDB skips binding then, so the
  parameters read as NULL. No Storage call relies on unbound parameters.
- **C7. Additive API** (not in section 1's list; both backends get it for free because it is
  frontend): GRDB's other `StatementArguments` initializers, `Optional: DatabaseValueConvertible`,
  `DatabaseError.init(resultCode:message:sql:)`, `RecordNotFound.init`, `Row.databaseValue(at:)`,
  `Row.index(forColumn:)`, `Row.count`, `Row(columns:)`, `Migrator.identifiers`,
  `Migrator.migrate(_: Database, upTo:)`, `Migrator.appliedIdentifiers`,
  `StatementArguments.parameterNames(of:)`, and `BindingTap`. `BindingTap` keeps
  its listeners behind an atomic flag and a `Mutex`, so the cost with no listener is one relaxed
  atomic load and a branch (no lock, no allocation), with no data race.
- **C8. Bindings tap contract** (frozen; amended at X): every backend calls
  `BindingTap.record(sql:values:statement:)` once per statement execution, with `extractBindings`'
  output, the statement's own `sql` and the `sqlite3_stmt` about to run (`BindingRecord.statementID`,
  identity only, ignored by `==`). The calls happen in `start`, in `execute`, and per statement of a
  multi-statement `Database.execute`. Lane K's backend passes its own statement handle.
- **C9. Not in C:**
  - `ReaderPoolTests` and the queue-hop assertions are step 2, because the reader pool is K's.
  - The P1 debug `.notOnQueue(.main)` assert waits for K's `runSync`; GRDB has no such check.
  - `MemberImportVisibility` on Storage, StorageTests and CloudSyncTests waits for F, because C
    changes no Storage file.
  - Step 1's `internalCachedStatement` shares GRDB's public cache, because GRDB's internal cache
    is not public.
  - The migrator's foreign-key failure message uses `ForeignKeyViolation.description`, with no
    extra lookup query.
- **C10. `observe` returns `DatabaseObservation<Value>`**, not `AsyncThrowingStream`
  (the frozen signature changed; review r1).
  - Why: a stream whose producer task holds the continuation, with `onTermination` holding the
    task, depends on the stream iterator's deinit to stop. GRDB's `AsyncValueObservation` makes the
    iterator own a cancellation token instead; PlainSQLite does the same.
  - `DatabaseObservation` is an `AsyncSequence` (`Element == Value`, `Failure == any Error`),
    `Sendable`. Its `init(start:)` takes a backend closure that begins observing and returns
    `(values: AsyncThrowingStream<Value, any Error>, stop: @Sendable () -> Void)`.
  - Observing starts in `makeAsyncIterator()`, once per iterator. It stops when the iterator is
    dropped (a loop that breaks, returns or throws), when its task is cancelled, or when `fetch`
    throws. After that no `fetch` runs. `ObservationTests.earlyExitStopsFetching` counts fetches
    after each kind of early exit.
  - Call sites that iterate with `for try await` need no change. Code that stored the result as
    `AsyncThrowingStream` stores `DatabaseObservation` instead.
- **C11. Step 1 caches statement metadata per connection.** `cachedStatement` keeps each GRDB
  statement's trimmed SQL and parameter names, keyed by SQL, with a weak link to GRDB's statement.
  A hit reuses them while GRDB returns the same statement, so GRDB's cache clears (schema change,
  `releaseMemory`, close) invalidate the entry. The cache never retains a statement, because an
  unfinalized one makes `sqlite3_close` fail with `SQLITE_BUSY`. `extractBindings` returns the
  positional values directly when there are no named values and the counts match (same result).
  Measured (debug, 20k cached writes on an in-memory queue, median of 7): insert 144 ms to 119 ms,
  update 151 ms to 126 ms; raw GRDB `cachedStatement().execute(arguments:)` is 54 ms for both.
  The rest of the gap is step 1's double binding (PlainSQLite resolves the arguments, then GRDB
  re-validates and binds them); step 2's backend binds once.

**Clarifications** (the plan is silent on these):
- Upsert drops `RETURNING "rowid"`, which no caller reads. It is an allowlist entry.
- The upsert `SET` follows encoding order (**probed**), which is also the physical order for
  `TabRecord` and `Favicon`.
- Empty `Data` binds a zero-length blob (**probed**).
- Copied GRDB code (the date parser, parts of the conversions and the binding algorithm) carries
  GRDB's MIT notice. MIT is compatible with AGPL-3.0, and it gets a `decisions.md` entry.

### Deviations recorded by lane K (the step 2 backend as built)

Checked against GRDB 7.12 with the differential tests in `PlainSQLiteTests` (both backends run the
whole suite: `PLAIN_SQLITE_BACKEND=grdb|native`, default native).

- **K1. A C shim target, `PlainSQLiteShim`.** `sqlite3_db_config` is variadic, so Swift cannot
  call it to turn off double-quoted string literals (DQS). The shim lives in
  `Sources/PlainSQLite/Backend/Shim` and is a separate target in `Package.swift` (excluded from
  `PlainSQLite`), which also links `sqlite3`.
- **K2. Both backends compile side by side and are chosen at run time.** An internal
  `BackendKind` (`.native` by default) picks the backend in `DatabasePool` and
  `InMemoryDatabase`; the `package` contract is unchanged. Step 3 deletes the GRDB branch.
- **K3. A rollback clears the writer's schema cache.** Section 5 says any rollback clears it.
  GRDB 7.12 keeps a cache filled inside the rolled-back transaction, so after `CREATE TABLE`
  then `ROLLBACK` it still reports the table as existing. The step 2 backend follows the design
  (test `theWritersSchemaCacheFollowsDDLAndRollbacks`).
- **K4. `SQLITE_INTERRUPT` and `SQLITE_ABORT` both map to `CancellationError` when the operation
  was cancelled.** Section 3 names only `INTERRUPT`; GRDB maps both, because an interrupted
  statement inside a transaction can surface as `ABORT`.
- **K5. A pool read's `COMMIT` failure is swallowed after a rollback, as in GRDB.** The read's
  value or error stands.
- **K6. Closing with a busy statement throws `SQLITE_BUSY` and keeps the connection open.** There
  is no debug assertion; step 2's own statements are finalized on `deinit`.
- **K7. After `close()`, every native entry point throws.** GRDB 7.12 does not throw for
  `writeWithoutTransaction`, or `bootstrapWrite` on an in-memory queue, when the body runs no
  SQL; with SQL, both backends throw.
- **K8. Read-only transactions deliver no observation callbacks.** Their callbacks wait for the
  next write transaction, as with GRDB's `query_only` read transactions.
- **K9. Transaction control and setup SQL are not kept prepared.** `BEGIN`, `COMMIT`, `ROLLBACK`,
  `PRAGMA query_only` and the setup `PRAGMA`s are prepared per use, as in GRDB. Keeping them
  prepared on every connection held 12 more statements than GRDB after a mixed workload, for a
  gain under a microsecond per read. `PRAGMA schema_version` stays cached (as in GRDB).
- **K10. Frontend changes for speed from other modules (lane C's files).** Swift 6.3 neither
  specializes nor inlines `package` `@inlinable` code in another module (checked with a two-module
  probe; `public` does both). Storage therefore ran `Row`'s generic decoders unspecialized, 3 to
  4 times slower than raw GRDB. Changes, behavior unchanged:
  - `RowConcreteDecoding.swift`: non-generic `decode`, `decodeIfPresent` and subscripts for the
    eight fast-path types.
  - A borrowed `Row` holds an unmanaged statement, its raw handle and its column count (read
    once per cursor), plus one strong `owner` (the cursor, else the statement). Matching
    `.borrowed` no longer retains on every value.
  - `StoredRecord.fetchAll` fills a raw buffer instead of unspecialized `Array.append`, which
    instantiated `Array<Self>` metadata on every row.
  - `Statement` holds its connection `Unmanaged`, and its per-step state is
    `@exclusivity(unchecked)` (one owner, the connection's queue).
- **K12. Review round 1 fixes (Codex).** `releaseMemory` is a no-op on a closed connection (it
  runs on the connection queue, as `close` does). Every borrowed-row access (decode, copy, column
  names, index lookup, SQL) runs inside `withExtendedLifetime(owner)`. `tableExists` reads every
  schema from `PRAGMA database_list`, attached ones included (C2); ATTACH and DETACH clear the
  schema cache. Tests: sequential and racing close/release, a row from a temporary cursor (run
  with `-Xswiftc -O`), attached schemas. The fence costs nothing measurable on cursor decode
  (0.634 ms before, 0.638 ms after, GRDB 0.693 ms).
- **K11. Perf gate: `PlainSQLiteBench`.** An executable target (sources in
  `Tests/PlainSQLiteTests/Bench`) runs the same workloads on raw GRDB and on step 2 in a release
  build: `swift run -c release PlainSQLiteBench [rounds]`. Deleted with GRDB at step 3. Release
  numbers (M-series Mac, 11 rounds, median [min-max]):

  | metric | GRDB 7.12 | step 2 | ratio |
  |---|---|---|---|
  | cursor decode, 10k rows (ms) | 0.688 [0.668-0.722] | 0.634 [0.627-0.683] | 0.92 |
  | record fetchAll, 10k (ms) | 1.353 [1.310-1.370] | 1.132 [1.104-1.197] | 0.84 |
  | 20k cached inserts, 1 tx (ms) | 11.34 [10.92-11.54] | 8.51 [8.40-8.65] | 0.75 |
  | 20k cached updates, 1 tx (ms) | 14.17 [13.73-14.86] | 11.70 [11.50-12.06] | 0.83 |
  | 1k-statement write tx (ms) | 0.632 [0.615-0.666] | 0.538 [0.523-0.560] | 0.85 |
  | 20k lookups by id, 1 read (ms) | 18.05 [17.50-19.35] | 12.76 [12.20-14.00] | 0.71 |
  | 8 readers x 250 reads (ms) | 20.13 [18.67-22.85] | 11.35 [10.03-14.80] | 0.56 |
  | open + migrate, 12 migrations (ms) | 2.021 [1.725-2.696] | 1.883 [1.609-2.411] | 0.93 |
  | awaited trivial read p50 (µs) | 20.21 [19.67-20.67] | 8.21 [7.00-8.79] | 0.41 |
  | awaited trivial read p95 (µs) | 23.50 [22.92-26.00] | 9.75 [8.96-10.54] | 0.41 |
  | observation delivery p50 (µs) | 19.58 [19.25-19.83] | 12.33 [12.17-13.04] | 0.63 |
  | observation delivery p95 (µs) | 22.54 [21.08-22.96] | 14.67 [13.75-15.67] | 0.65 |
  | live heap, pool open after mixed workload (KB, 5 runs) | 1,175.1 [1,174.8-1,175.9] | 1,159.6 [1,156.8-1,161.2] | 0.99 |
  | footprint growth, mixed workload (MB, 30 runs) | 4.578 [4.406-5.250] | 4.563 [4.266-4.969] | 1.00 |

  Footprint growth is a tie within noise: it tracks malloc keeping freed regions after the
  workload's concurrency peak, not live memory.
- **K13. Fuzz findings fixed (lane Z's differential fuzzer).** Each reproducer in
  `Fuzz/FuzzFindingsTests.swift` is now a plain test that passes on both backends.
  - Z3: the commit and rollback hooks set one completion and the last hook wins (GRDB's
    `transactionCompletion`). A cached statement that SQLite prepares again outside a transaction
    rolls its first attempt back and commits the second: a commit.
  - Z1: a statement that fails and takes its transaction with it (a constraint error outside a
    transaction, `INSERT OR ROLLBACK`, `RAISE(ROLLBACK)`) is not reported, as on GRDB;
    `afterNextTransaction` callbacks wait for the next transaction. One exception, on purpose: a
    statement that a cancel interrupts reports its rollback, so a cancelled write never has its
    callbacks run by a later write's commit (GRDB does that about once in ten thousand cancelled
    writes; lane Z's stress test asserts the strict rule on step 2).
  - Z4: `Row.fetchAll` reads the column layout after the first step, where SQLite re-prepares a
    cached `SELECT *` after a schema change.
  - Z6, Z5: GRDB's statement-cache rules. A statement whose step fails leaves the cache (a flag
    pragma such as `foreign_keys` takes effect when it is prepared, so a cached statement compiled
    before it kept enforcing foreign keys). A schema change clears both statement caches with the
    schema cache (GRDB's `clearSchemaCache`), also on a reader whose `schema_version` moved.
  - Callbacks registered from another callback: a delivery hands out only the callbacks that
    were pending when the transaction's hook fired; one registered later waits for the next
    transaction, as on GRDB. A transaction that a callback's own statement ends is queued with its
    outcome and reported, by the same rules, once the callbacks being delivered have run (it was
    reported at the end of the operation, where a later failing statement could overwrite it).
  - Error SQL: with failed statements leaving the cache, an error's SQL matches GRDB's text again
    (seeds 5995, 293494); the fuzzer compares it untrimmed.
  - Z8: `DatabasePool.close()` returns once every reader is closed: idle ones at once, one in use
    after its read (its serial queue runs the close next), one still opening once it opened. GRDB's
    pool barrier does the same. Closing from inside a read waits for itself; Storage never closes.
  - Found on the way: the binding tap kept its closure in a `Mutex`, and every `withLock` read
    re-wrapped it in two reabstraction thunks; while a test held the tap, statements of suites
    running alongside built a chain thousands deep that overflowed the stack on release (SIGBUS in
    the native suite). The tap now keeps a class box (lane C's file).
- **K14. Not fixed: callbacks that write (Z2).** Step 2 runs the pending `afterNextTransaction`
  callbacks one after another once the transaction ended. GRDB delivers the ones still pending
  from inside the first callback's own write, as that write's commit: after a rollback (a
  `ROLLBACK`, or a COMMIT that fails on a deferred foreign key) the later callbacks hear "commit"
  of the first callback's write, and the log order differs. Step 2 keeps one rule: each callback
  hears of the transaction it was registered in. Storage registers no writing callback. Unless
  strict, the fuzzer compares callbacks as a set and keeps callbacks out of transactions ended by
  hand or by a deferred foreign key.
- **K15. The schema cache also clears on rollback.** GRDB keeps it, so after a rolled-back
  `CREATE TABLE` it answers `tableExists` true from the cache. Step 2 asks SQLite again, so its
  trace can hold one more schema query after a rollback than GRDB's, and a checkpoint inside the
  next transaction can find the schema table locked where GRDB's does not (seeds 114468, 116800).
- **K16. Gates after the fuzz fixes and the merge of close-out X.** The connection class is
  `NativeConnection` (`SQLiteConnection` is a GRDB type name; X's gate reviews collisions). X's
  gate also allows GRDB in the step 2 bench and `BackendKind.grdb` in PlainSQLiteTests (the
  step 1 oracle, no bridge). TSan: 15 to 21 reports a run, each an `UnsafeContinuation` resume on a
  serial queue paired with the awaiting task's frame; a 25-line program without PlainSQLite shows
  the same report, so they come from Swift 6.3's runtime under TSan. One real report is fixed: an
  empty `StoredRecord.fetchAll` wrote into the shared empty-array storage. ASan: no error. Under
  either sanitizer, `aStatementWithNoListenerRecordsNothing` (an exit test) fails because its
  child process aborts; it passes without one. Release bench after K13 to K16 (11 rounds,
  median, GRDB then step 2, ratio): cursor decode 0.716/0.671 ms 0.94; record fetchAll 1.433/1.216
  ms 0.85; 20k inserts 11.24/9.677 ms 0.86; 20k updates 14.98/12.88 ms 0.86; 1k-statement tx
  0.752/0.659 ms 0.88; 20k lookups 20.64/15.10 ms 0.73; 8 readers 23.38/13.01 ms 0.56; open +
  migrate 2.355/2.150 ms 0.91; trivial read p50 20.04/8.709 µs 0.43, p95 36.67/14.29 µs 0.39;
  observation p50 23.46/15.08 µs 0.64, p95 41.50/29.67 µs 0.71; footprint growth 4.625/4.453 MB
  0.96.
- **K17. Close joins every retiring handle (Z8).** A reader that leaves `idle` and `inUse`
  without being closed yet (detached by `close()` or `releaseMemory()`, released after close, or
  still opening) stays counted in one `DispatchGroup` until `sqlite3_close_v2` returned (or its
  open failed). Every `close()` waits on that group after closing what it detached, so concurrent
  closes, a close racing a memory release, and a close racing a late opener all return only once
  no handle is open. Tests pause between detach and close and check that no file descriptor into
  the database folder is left when `close()` returns. Reentrant close (from inside a read or a
  write) is unsupported, as in GRDB, and has no precondition: Storage never closes. The exit test
  `aStatementWithNoListenerRecordsNothing` is disabled under TSan and ASan (see K16).

### Deviations recorded by lane F (the freeze as built)

F changes no behavior: Storage still runs on GRDB through the same calls, and every suite passes
unchanged apart from the renames.

- **F1. Moves keep each function with its owning lane.**
  - `SyncSchema.recordHistoryClear` stays in `Sync.swift` (lane B) as an `extension SyncSchema`;
    the rest of `SyncSchema` and `SyncFlags` move to `SyncSchema.swift` (M).
    `AppDatabase.readSyncTracking` moves with them (M), as the cross-lane list says.
  - Only `HistoryPlace`'s stored properties and `recordVisit` move to `HistoryRecords.swift` (M).
    `rebuild` and `searchableAddress` stay in `History.swift` (A) as an `extension HistoryPlace`.
  - The migration bodies become `Schema.registerGRDB(in:)` in `SQLiteBridge/GRDBMigrator.swift`,
    verbatim, behind `AppDatabase.grdbMigrator`. `Schema.swift` keeps the table names for lane M's
    new migrator.
- **F2. The cross-lane list, re-grepped** (each `Shims` file's header has it):
  - M: `HistoryPlace.recordVisit` (from History, Sync, GRDBMigrator), `HistoryIndexState.readsFirstIndex`
    (History), and from `AppDatabase`: `HistorySearchIndex.isMoving`, `SyncFlags.register`,
    `readSyncTracking`.
  - A: `InputHistory.delete` and `AppDatabase.rebuildPlaces` (from Sync);
    `HistoryRecorder.afterBufferedWrites` (from Sync), whose closure takes a writer, so lane A
    keeps a GRDB-writer form until B ports Sync's call; `HistoryPlace.searchableAddress` (no
    database, never shimmed).
  - B: `favoriteMatches`, `readingListMatches`, `SyncSchema.recordHistoryClear` and
    `historyClears` (from History).
  - Not cross-lane today: `HistorySearchIndex.create` from Sync, `InputHistory.*` and
    `PrivacyReportRows.*` from Tabs or TabSessionWriter.
- **F3. Helpers keep their `writer` field.** `HistoryRecorder`, `TabSessionWriter` and
  `DatabaseMaintenance` take `StorageWriters` and set their existing `writer` to `writers.grdb`;
  a lane that ports one changes only that helper. `AppDatabase.writers` hands both handles out,
  so tests and `HistoryRecorder(database:)` never name `grdbWriter`.
- **F4. Record decoding assigns each stored property** in `init(row:)`, as the synthesized
  `Decodable` init does. Calling the type's initializer would run its logic on stored rows
  (`Favicon.init` lowercases the host).
- **F5. The encoding oracle compares records through JSON.** One sample serves both sides because
  the frozen copies and the app's records share their `Codable` keys; JSON also carries records
  into the `@Sendable` closures. It needs the app's records to stay `Codable` until step 3.
  Cells are compared exactly (storage class, `Int64`, `Double` bits, or TEXT/BLOB bytes), and
  rows GRDB never wrote (dates as numbers, lowercase or blob UUIDs, out-of-range enums, text in
  numeric columns) must decode the same, or fail on both sides.
- **F6. Memory release is wired once per app, not per scene.** `AppStores` (one per app) observes
  `didReceiveMemoryWarningNotification` and `didEnterBackgroundNotification` through
  `DatabaseMemoryRelease`; events during a release fold into one more. `ProfileDatabases.releaseMemory`
  covers the main database and every profile database already open, never opens one, and runs
  inside a `storage.releaseMemory` signpost interval. In step 1, GRDB's own automatic memory
  management still runs as well.
- **F7. `MemberImportVisibility`** made `Maintenance`, `Tabs` and `TabSessionWriter` import `os`
  (signposter methods), `SiteSettings` import `Synchronization`, and `StoreTests` and `SyncTests`
  import GRDB.
- **F8. The harness switch landed after S0 merged**, as its own commit.
  - Contract addition (own commit): `package var sqliteConnection: OpaquePointer` on `Database`,
    valid only inside the closure, for the harness's raw `sqlite3_trace_v2` and exact cell reads.
    Lane K implements it on the native backend.
  - The harness attaches and detaches its trace with `bootstrapWrite`, and dumps with
    `bootstrapRead`, so a step stays synchronous.
  - Files that probe GRDB itself (`ValueProbeTests`, `ArgumentProbeTests`, `SQLGateTests`) and the
    GRDB migrator's tests (`MigrationCheckpointTests`, `FixtureOpenTests`, lane M's) keep their
    GRDB queues. They reach the harness through `SQLRecorder(grdb:)` and `db.plain`
    (`Harness/HarnessGRDB.swift`, step 1 only; lane M removes it with the GRDB migrator).
  - Found while porting: `Row`'s two subscripts (`T` and `T?`) are ambiguous for an
    `Optional<DatabaseValue>` result, because `Optional` is `DatabaseValueConvertible` in PlainSQLite
    (C7) and not in GRDB. `SyncScenarios` spells the type; ported call sites may need the same.

### Deviations recorded by close-out X (the step 1 close-out as built)

- **X1. What keeps GRDB in step 1, and why.**
  - `Sources/PlainSQLite/Backend/` (the step 1 backend, internal): K replaces it.
  - `Tests/StorageTests/Oracle/`: the encoding oracle (plan, step 1: through step 2; F5 keeps
    the app's records `Codable`), and `ValueProbeTests` with `DateParserTests`, moved there from
    `Contract/`. They run GRDB 7.12 itself and pin `values.json` and `date-parser.json`, which
    `PlainSQLiteTests` copy to gate both backends. Step 3 deletes the folder.
  - Package: `PlainSQLite` and `StorageTests` keep the GRDB product; `Storage` and
    `CloudSyncTests` drop it.
- **X2. The probes that only used GRDB as a connection run on PlainSQLite.** `ArgumentProbeTests`
  and `SQLGateTests`' capture test check the harness against SQLite's own expansion, not GRDB's
  behavior. On `InMemoryDatabase` they also gate K. `ReaderOpenTests` runs on `DatabasePool`, so
  K's reader open must pass it too. `HarnessGRDB.swift` is gone. The harness traces and reads a
  raw connection (`HarnessBackend.attachTrace(connection:)`, `rawRows(connection:)`,
  `SQLRecorder(onConnection:)`), which the GRDB value probes use.
- **X3. The encoding oracle's GRDB side is its own connection** (`OracleDatabase`): an
  `AppDatabase` file made by Plain's migrator, plus a `GRDB.DatabaseQueue` on the same file that
  registers `plain_sync_tracking` returning false (tracking off, as on a fresh database). Both
  sides are files now, not in-memory queues. That changes no cell a record writes.
- **X4. The grep gate is a test**, `Contract/GRDBGateTests` (section 9's rules over the package's
  Swift files), so it runs with every `swift test`. Imports match in every form (`@_exported`,
  `@preconcurrency`, `import struct GRDB.X`). Comments and string literals are blanked before any
  scan. The package-API rule reads each `package` declaration whole, across lines and typealiases
  included, and checks it against GRDB's top-level public type names from the checkout. The only
  exceptions are a reviewed list of PlainSQLite's own top-level types that share a GRDB name
  (`Database`, `Statement`, `Row`, `DatabaseValue`, …); a test fails when that set drifts, and a
  nested or local declaration hides nothing. The gate also fails on any `sqlite3_stmt_status`
  call with a nonzero reset flag (Sources, Tests, GRDB's sources), the invariant X5's join needs.
  Negative fixtures cover each form. The gate only has to hold until step 3 deletes GRDB; then
  the compiler is the gate.
- **X5. The step 1 typed-binding goldens** (section 8, "Gate, step 1 to step 2") are
  `Goldens/step1-bindings/<scenario>.json`, one per scenario, recorded on the GRDB backend.
  - Each holds, per step, every application statement's normalized SQL and its tapped bindings
    bit for bit (REAL bits, TEXT and BLOB bytes). TEXT and BLOB pass through the same normalizer
    as the transcript, after it, so no S0 placeholder moves. In an unordered step the values of
    each `IN (?, …)` list are sorted, as the expanded text is.
  - The harness joins tap and trace by execution (`Harness/TypedBindings.swift`): the traced
    connection, the `sqlite3_stmt` (C8), and `SQLITE_STMTSTATUS_VM_STEP`, which SQLite updates
    only when a step call returns, so it is the same at the tap and at every trace inside that
    step (S0 holds a DELETE that SQLite traces twice) and larger at the next execution. An
    execution the tap did not see gets no bindings, and an application statement with parameters
    and no bindings is an issue (`TypedTapTests`). Invariant: nothing resets the VM_STEP
    counter (a nonzero `sqlite3_stmt_status` reset flag would let a later execution trace at an
    old count); X4's gate enforces it.
  - `BindingTap` owns the listeners for the whole `swift test` process (C8): the harness and
    `BindingTapTests` only add and remove their own, and no code sets a raw hook.
  - Every `swift test` compares and fails on any difference; no allowlist applies. Only
    `PLAIN_RECORD_STEP1_BINDINGS=1` writes them, and then fails so the diff is reviewed. The S0
    transcripts, plans and goldens still see `typedArguments` as nil.
  - Found while recording: a binding tap left set overflowed the stack, because each read through
    `Mutex.withLock`'s `inout` wrapped the closure in one more thunk. `BindingTap` now keeps it in
    a class box (frontend, own commit, with a regression test).

## Step 2 gate audit

Lane G, 2026-12-04, on `own-sqlite` at 55b42e73 (native backend the default). Every gate in the
plan's step 2 (`grdb-removal.md`, "Step 2, the backend swap"), the test that covers it on the
native backend, and whether it was there or added by this audit. Paths are relative to
`Packages/PlainKit/Tests/`; `PlainSQLiteTests` run on `PLAIN_SQLITE_BACKEND` (native by default;
the added ones also pass with `grdb`), `StorageTests` always run native. Result: 31 gates covered,
9 of them by tests this audit added, none missing, no gate failed.

| Gate | Test (file:line) | Status |
|---|---|---|
| Cancel before its turn (while queued, writer) | `PlainSQLiteTests/TransactionTests.swift:81` `cancelledBeforeItsTurnNeverTouchesTheDatabase` | covered |
| Cancel while queued (parked reader waiter) | `PlainSQLiteTests/ReaderPoolTests.swift:167` `cancellingAParkedWaiter`, `:126`, `:149` | covered |
| Cancel during a statement | `PlainSQLiteTests/TransactionTests.swift:109`, `:126` | covered |
| Cancel between statements | `PlainSQLiteTests/TransactionTests.swift:144` | covered |
| Cancel at COMMIT (write rolls back, read returns) | `PlainSQLiteTests/TransactionTests.swift:169`, `:190` | covered |
| Cancel across connection handoff | `PlainSQLiteTests/NativeBackendTests.swift:16` `lateCancelsNeverReachTheNextOperation`, `:35`; `Fuzz/FuzzStressTests.swift:191` | covered |
| Rollback on throw | `PlainSQLiteTests/TransactionTests.swift:21` `writeCommitsAndAnErrorRollsBack` | covered |
| Failed COMMIT (deferred foreign key): throws, rolls back, `onRollback`, connection usable | `PlainSQLiteTests/TransactionTests.swift:212` `aFailedCommitRollsBackAndReportsTheRollback` | **added** |
| Read snapshot across a concurrent write | `PlainSQLiteTests/TransactionTests.swift:59`; `Fuzz/FuzzStressTests.swift:98` `readsSeeWholeTransactions` | covered |
| Warm reader across the final index-move batch | `StorageTests/SearchIndexTests.swift:241` (reads before and after `moveHistoryIntoOrderedIndex` drops `historySearch`); `PlainSQLiteTests/NativeBackendTests.swift:108` | covered |
| `afterNextTransaction` commit/rollback | `PlainSQLiteTests/TransactionTests.swift:244` | covered |
| `afterNextTransaction` ordering (registration order, before the writer's next operation) | `PlainSQLiteTests/TransactionTests.swift:265` `callbacksRunInOrderBeforeTheNextOperation` | **added** |
| `afterNextTransaction` on an empty commit | `PlainSQLiteTests/TransactionTests.swift:281` | covered |
| Permissions case (clear empty permissions between mark and answer: answer discarded) | `StorageTests/SiteSettingsTests.swift:147` `anAnswerGivenBeforeAClearNeverLandsAfterItsDelete` | covered |
| Observation: initial value, insert | `StorageTests/Contract/ObservationTests.swift:10`; `StorageTests/SyncStorageTests.swift:251`, `:266` | covered |
| Observation: `DELETE` without `WHERE`, count-preserving `INSERT OR REPLACE` | `PlainSQLiteTests/ObservationTests.swift:55`; `StorageTests/SyncStorageTests.swift:266` (rename keeps count 2, sent again; emptied outbox) | covered |
| Observation: commit during the initial fetch (both shapes, both writers) | `PlainSQLiteTests/ObservationTests.swift:171` `aCommitDuringTheInitialFetchIsDelivered` | **added** |
| Observation: commit during an in-flight fetch (both shapes, both writers) | `PlainSQLiteTests/ObservationTests.swift:185` `aCommitDuringAnInFlightFetchIsDelivered` | **added** |
| Observation: dedup only for favorites | `StorageTests/SyncStorageTests.swift:251` (equal list skipped), `:266` (equal count sent) | covered |
| Observation: ends on cancel | `StorageTests/SyncStorageTests.swift:251`, `:266`; `PlainSQLiteTests/ObservationTests.swift:98` | covered |
| Sync triggers mark only when tracking and not applying | `StorageTests/SyncStorageTests.swift:12`, `:21`, `:53`; per trigger: `StorageTests/Contract/CrossOpenTests.swift:13` (through `Contract/TriggerWrites.swift`), `Oracle/RollbackOpenTests.swift:39` (tracking off marks nothing) | covered, per-trigger **added** |
| A trigger write without `plain_sync_tracking` fails | `StorageTests/SyncStorageTests.swift:129` `aTriggerWriteWithoutTheFunctionFails` (all 5 trigger tables) | **added** |
| Outbox ids never reused | `StorageTests/Scenarios/SyncScenarios.swift:163`; `StorageTests/SyncStorageTests.swift:37` | covered |
| Multi-statement `execute` | `PlainSQLiteTests/ArgumentTests.swift:100`, `:112` | covered |
| Schema invalidation | `PlainSQLiteTests/BackendTests.swift:170`; `NativeBackendTests.swift:108`, `:125`; `Fuzz/FuzzFindingsTests.swift:66`, `:88`, `:109` | covered |
| Memory release then reuse | `PlainSQLiteTests/ReaderPoolTests.swift:385`; `BackendTests.swift:155`; `Fuzz/FuzzStressTests.swift:408` | covered |
| FTS integrity per index in its own identity (insert, update, delete; MATCH by its key; `integrity-check` rank 1) | `StorageTests/Contract/FTSIdentityTests.swift:96` `everyIndexInItsOwnIdentity`; also `SearchIndexTests.swift:153` (`historyRanked`), `Contract/SchemaGoldenTests.swift:48` | **added** (only `historyRanked` had update/delete MATCH before) |
| FTS integrity, mid-move state (`historySearch` by page id, ordered indexes partial, then the move ends) | `StorageTests/Contract/FTSIdentityTests.swift:111` `midMoveEveryIndexInItsOwnIdentity`; `Contract/FixtureOpenTests.swift:134` | **added** (integrity only before) |
| Cross-open GRDB to native, write to every trigger table, FTS searches, integrity | `StorageTests/Contract/CrossOpenTests.swift:13` `aFileGRDBWroteTakesEveryTriggerWrite` (6 fixtures, every trigger, mid-move writes); `Contract/FixtureOpenTests.swift:134` (insert-only writes, no profile or open tab) | **added** |
| Cross-open native to GRDB (rollback): `grdb_migrations` recognized, nothing re-run, every trigger, FTS searches, `integrity_check`, FTS5 `integrity-check` per index, then native again | `StorageTests/Oracle/RollbackOpenTests.swift:39` `aFileNativeWroteOpensInGRDBAndTakesEveryTriggerWrite` | **added** |
| Perf | `PlainSQLiteTests/Benchmarks.swift` and `swift run -c release PlainSQLiteBench` (K11, K16); `StorageTests/OmniboxPerformanceTests.swift:10`; `TabSessionPerformanceTests.swift:11`; `ImportTests.swift:302`; `SyncStorageTests.swift:189`; `ComplexityCurveTests.swift:12` (`PLAIN_CURVES=1`) | covered (device perf gate is the lead's) |

Notes:
- The rollback test writes through GRDB with raw SQL in the old app's shapes (it cannot run the
  last GRDB build's Storage code), registers the old migrator's identifiers with bodies that throw
  if run, and opens a file with no mid-move state (a fresh native file moves inline). The device
  rollback check (plan item 7) still covers the real old build.
- `aCommitDuringTheInitialFetchIsDelivered` checks on the native pool that the write commits while
  the fetch is held. In memory, and on GRDB's pool (which holds its writer while it starts an
  observation), the write runs right after the held fetch instead.

## Review notes (round 1, Codex)

Every finding was checked against Plain's code and the GRDB 7.12 source. All 11 hold.

| # | Finding | Verdict | Where fixed |
|---|---|---|---|
| 1 | Lowercased names compared with `strcmp` miss `syncOutbox` | correct | §4: declared case kept, `sqlite3_stricmp`, camel-case tests |
| 2 | Callbacks must be `@Sendable`; the step 1 wrapper must come from GRDB's callback parameter | correct (`TransactionObserver.swift:115-125`) | §1 contract, §2, §7 |
| 3 | Clearing `db.cancellation` does not stop `sqlite3_interrupt` | correct (`Database.swift:1282,1394`) | §3: `suppressingInterrupts` under the same lock; callback test |
| 4 | Bool text `'1'` claim false; NULL `fetchOne` returns nil | correct: the round-1 probe column had NUMERIC affinity | §6 table and rules |
| 5 | Frontend/backend boundary not compilable as written | correct | §1: the frozen contract incl. stepping, column access and `observe`; `RowCursor` is frontend |
| 6 | Lane 0 not buildable; helpers own writers | correct (`Import.swift:137,233`; `AppDatabase.swift:83-85`) | §9: F moves the GRDB conformances to a bridge file, adds `StorageWriters`, shims, renames |
| 7 | Reader-pool races | correct | §2: waiter state machine, reserved slots, retire/detach; §4: atomic generation wait |
| 8 | Argument consumption differs from GRDB | correct (`Statement.swift:1348-1380`) | §5: GRDB's algorithm verbatim |
| 9 | Proof cannot check bindings | correct | §8: expanded SQL + replayable arguments per statement; plans bind the captured arguments |
| 10 | Callback reentrancy | correct (not a present regression) | §4: detach-then-deliver, `delivering` guard, ownership rule |
| 11 | Per-operation statement scan; bootstrap claim; work order | correct (`AppDatabase.swift:46-62`) | §3 active tracking; §2 acknowledged exception; §9 execution order |

## Review notes (round 2, Codex)

8 of 11 round-1 findings were marked fixed. Each remaining item was checked against the code.

| # | Finding | Verdict | Where fixed |
|---|---|---|---|
| 6 | The bridge cannot wrap the in-memory `GRDB.DatabaseQueue` | correct (`AppDatabase.swift:73`) | §7: one `GRDBWriterAdapter` over `any GRDB.DatabaseWriter`, frozen; construction-path table for `open` and `inMemory()` |
| 7 | Lost wakeup between `.pending` and parking | correct | §2: an atomic re-check at registration (closed, idle, capacity), plus the hook-driven deterministic test |
| 9 | Arguments reconstructed from `expanded` are lossy | correct, but a lossless capture on GRDB is impossible without production changes, which the plan forbids in S0 | §8: lossless typed tap from C on. The S0 to step 1 gate is re-expansion equality plus explicitly listed lossy positions, each needing a lossless witness. Step 1 to step 2 is exact. S0 change list at the top |
| new | X deletes the API the step 1 backend needs | correct | §1 and §7: internal `GRDBAdapter.swift` stays until K, and X deletes only the `package` bridge. §9: `Backend/**` exempt from the grep gate until K |

## Review notes (round 3, Codex; final)

| # | Finding | Verdict | Where fixed |
|---|---|---|---|
| 9 | The loss check looked only at the new value: `1.0000000000000002` changed to `1.0` passes | correct | §8: S0 input rule with witnesses and `ScenarioInputCheck` (lead decision); re-expansion of S0's SQL with step 1's taps; exact taps from step 1 to step 2; residual risk stated |
| B1 | `releaseMemory()` is not on GRDB's writer protocol | correct (`DatabasePool.swift:164`, `DatabaseQueue.swift:136`) | §7: concrete `init(pool:)` and `init(queue:)` capture a release closure; two `makeWriter(wrapping:)` overloads |
| B2 | Re-expanding step 1 SQL rejects allowlisted shape changes | correct | §8: shape validated per allowlist kind with a parameter mapping (both current kinds: identity, no parameters), then S0's SQL is re-expanded with step 1's bindings |
