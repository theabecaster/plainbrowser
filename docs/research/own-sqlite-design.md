# Plain's own SQLite layer: design

Status: design for `docs/research/grdb-removal.md` (plan revision 4). This document says how each
part is built. The plan says what must stay the same and how it is proven. Where the two disagree,
the plan wins, except for the items in "Deviations" at the end. Each of those carries its evidence.

Facts marked **(probed)** come from a scratch program run against GRDB 7.12.0 (the version in
`Package.resolved`) on 2026-12-04. The program was deleted afterwards. Step 0 turns each fact into a
checked-in test.

## 0. Shape in one paragraph

Storage gets a small internal SQLite layer under `Sources/Storage/SQLite/`. Its spellings are the
subset of GRDB's that Plain uses: `Database`, `Statement`, `Row`, `StatementArguments`,
`DatabaseValueConvertible`, `Int.fetchOne(db, sql:)`, `db.cachedStatement(sql:)`,
`writer.read/write/writeWithoutTransaction`. So the port is mostly deleting `import GRDB` and
rewriting the query builder and records. Each connection has one serial `DispatchQueue`. Async
callers reach it through a continuation, wrapped in a per-operation cancellation object. Records are
hand-written: a column list, `init(row:)` by index, and generated SQL. Observation uses table-level
dirty tracking: the update hook records changes, the authorizer disables the truncate optimization,
and delivery happens after the commit. In step 1, the "backend" files implement this API over GRDB.
In step 2, the same files are rewritten over the SQLite C API. Nothing outside `SQLite/Backend/`
changes in step 2.

## 1. File layout and types

All types are `internal`. No public type leaks; `AppDatabase`'s public API is unchanged.

```
Sources/Storage/SQLite/
  Frontend/                         written in step 1, unchanged in step 2
    DatabaseValue.swift             DatabaseValue enum
    StatementArguments.swift        StatementArguments, argument validation
    ValueConversion.swift           DatabaseValueConvertible, StatementColumnDecodable, the
                                    conformances for Int, Int64, Double, Bool, String, Data, URL, UUID,
                                    RawRepresentable
    DateCoding.swift                storage formatter, SQLiteDateParser (copied from GRDB, MIT notice)
    Row.swift                       Row (owned | borrowed), subscripts
    Fetching.swift                  fetchOne/fetchAll/fetchSet/fetchCursor for values and Row; RowCursor
    Records.swift                   StoredRecord, RowIDRecord, RecordTable, insert/update/upsert/save/delete
    Migrator.swift                  Migrator (grdb_migrations format)
    DatabaseError.swift             DatabaseError, RecordNotFound
    SQLHelpers.swift                databaseQuestionMarks(count:), quoted(_:) identifier quoting
    Observation.swift               DatabaseWriter.observe(...) built on the backend's register/unregister
  Backend/                          GRDB adapter in step 1; SQLite C API in step 2
    Database.swift                  Database: execute, statements, changes, tableExists, afterNextTransaction,
                                    add(function:), trace, checkpoint
    Statement.swift                 Statement: prepare, bind, step, reset, metadata
    Connection.swift                (step 2 only) SQLiteConnection: open, setup, hooks, authorizer, caches
    SerialConnection.swift          one connection + its DispatchQueue + run/runSync + cancellation
    OperationCancellation.swift     per-operation flag + interrupt handle under a Mutex
    DatabaseWriter.swift            protocol DatabaseWriter
    DatabasePool.swift              writer + up to 5 lazy readers
    InMemoryDatabase.swift          one connection, reads under query_only
    ObservationRegistry.swift       observers, dirty generations, delivery after commit
    DatabaseFunction.swift          DatabaseFunction (custom SQL functions)
```

Step 1 also turns on `.enableUpcomingFeature("MemberImportVisibility")` for `Storage`,
`StorageTests` and `CloudSyncTests`. Only `Backend/*.swift` say `import GRDB`. A frontend or
call-site file therefore cannot reach a GRDB member by accident. The Storage module's own names
shadow GRDB's top-level names; backend files write `GRDB.Database` explicitly.

### Types and signatures

```swift
// DatabaseValue.swift
enum DatabaseValue: Hashable, Sendable {
    case null, integer(Int64), real(Double), text(String), blob(Data)
}

// StatementArguments.swift
struct StatementArguments: Sendable, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    var positional: [DatabaseValue]
    var named: [String: DatabaseValue]          // keys without the ":", "@" or "$" prefix
    init(arrayLiteral: (any DatabaseValueConvertible)?...)
    init(dictionaryLiteral: (String, (any DatabaseValueConvertible)?)...)
    init(_ values: some Sequence<(any DatabaseValueConvertible)?>)
    static func += (lhs: inout Self, rhs: Self)
}

// ValueConversion.swift
protocol DatabaseValueConvertible: Sendable {
    var databaseValue: DatabaseValue { get }                  // binding
    static func fromDatabaseValue(_ value: DatabaseValue) -> Self?   // strict path (owned rows)
}
/// Fast path: read straight from a positioned statement. Called only when the column is not NULL.
protocol StatementColumnDecodable {
    init?(statement: OpaquePointer, column: Int32)
}
// Conformances: Int, Int64, Double, Bool, String, Data, Date, UUID, URL
// Both protocols for RawRepresentable where RawValue conforms (VisitKind).

// Row.swift
struct Row {                                  // not Sendable; never leaves a closure
    var count: Int { get }
    subscript<T: DatabaseValueConvertible>(_ index: Int) -> T { get }        // traps on failure
    subscript<T: DatabaseValueConvertible>(_ index: Int) -> T? { get }       // nil on NULL, traps on bad value
    subscript<T: DatabaseValueConvertible>(_ name: String) -> T { get }
    subscript<T: DatabaseValueConvertible>(_ name: String) -> T? { get }     // missing column: nil
    func decode<T: DatabaseValueConvertible>(_: T.Type, at index: Int) throws -> T     // records use this
    func decodeIfPresent<T: DatabaseValueConvertible>(_: T.Type, at index: Int) throws -> T?
    var columnNames: [String] { get }
    func copy() -> Row                         // borrowed -> owned
}

// Fetching.swift (spelled like GRDB; `db` or a Statement as the first argument)
extension DatabaseValueConvertible where Self: StatementColumnDecodable {
    static func fetchOne(_ db: Database, sql: String, arguments: StatementArguments = []) throws -> Self?
    static func fetchAll(_ db: Database, sql: String, arguments: StatementArguments = []) throws -> [Self]
    static func fetchOne(_ statement: Statement, arguments: StatementArguments = []) throws -> Self?
    static func fetchAll(_ statement: Statement, arguments: StatementArguments = []) throws -> [Self]
}
extension DatabaseValueConvertible where Self: StatementColumnDecodable & Hashable {
    static func fetchSet(_ db: Database, sql: String, arguments: StatementArguments = []) throws -> Set<Self>
}
extension Row {
    static func fetchOne(_ db: Database, sql: String, arguments: StatementArguments = []) throws -> Row?  // owned
    static func fetchAll(_ db: Database, sql: String, arguments: StatementArguments = []) throws -> [Row] // owned
    static func fetchAll(_ statement: Statement, arguments: StatementArguments = []) throws -> [Row]
    static func fetchCursor(_ statement: Statement, arguments: StatementArguments = []) throws -> RowCursor
    static func fetchCursor(_ db: Database, sql: String, arguments: StatementArguments = []) throws -> RowCursor
}
final class RowCursor {                         // borrowed rows; resets its statement on end, error or deinit
    func next() throws -> Row?
}

// Records.swift: section 6.

// Migrator.swift
struct Migrator {
    mutating func registerMigration(_ identifier: String, _ body: @escaping @Sendable (Database) throws -> Void)
    func migrate(_ writer: any DatabaseWriter) throws                 // synchronous bootstrap path
    func migrate(_ writer: any DatabaseWriter, upTo target: String) throws
    func appliedMigrations(_ db: Database) throws -> [String]        // registration order
    func appliedIdentifiers(_ db: Database) throws -> Set<String>
}

// DatabaseError.swift
struct DatabaseError: Error, CustomStringConvertible {
    var resultCode: Int32          // primary code (extendedResultCode & 0xFF)
    var extendedResultCode: Int32
    var message: String?
    var sql: String?
    init(message: String)          // tests' plainFailOnce throws this; becomes SQLITE_ERROR text
}
struct RecordNotFound: Error { var table: String; var key: [DatabaseValue] }

// Database.swift (backend; one instance per connection, handed to closures)
final class Database {                      // not Sendable
    func execute(sql: String, arguments: StatementArguments = []) throws         // multi-statement
    func makeStatement(sql: String) throws -> Statement                          // one statement only
    func cachedStatement(sql: String) throws -> Statement
    var changesCount: Int { get }                // sqlite3_changes64
    var totalChangesCount: Int { get }           // sqlite3_total_changes64
    var lastInsertedRowID: Int64 { get }
    var isInsideTransaction: Bool { get }        // !sqlite3_get_autocommit
    func tableExists(_ name: String) throws -> Bool
    func afterNextTransaction(onCommit: @escaping (Database) -> Void,
                              onRollback: @escaping (Database) -> Void = { _ in })
    func add(function: DatabaseFunction)
    func checkpoint(_ mode: CheckpointMode) throws          // .passive, .full, .restart, .truncate
    func trace(_ body: ((TraceEvent) -> Void)?)             // tests and the SQL gate only
}
struct TraceEvent { var sql: String; var expandedSQL: String }   // GRDB's trimming rules

final class Statement {                    // not Sendable
    let sql: String
    var columnCount: Int { get }
    var columnNames: [String] { get }
    var isReadonly: Bool { get }
    func execute(arguments: StatementArguments = []) throws
}

final class DatabaseFunction: Sendable {
    init(_ name: String, argumentCount: Int32, pure: Bool = false,
         function: @escaping @Sendable ([DatabaseValue]) throws -> (any DatabaseValueConvertible)?)
}

// DatabaseWriter.swift
protocol DatabaseWriter: AnyObject, Sendable {
    func read<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T
    func write<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T
    func writeWithoutTransaction<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T
    /// Construction only (section 2, "Bootstrap").
    func bootstrapWrite<T>(_ body: (Database) throws -> T) throws -> T
    func bootstrapRead<T>(_ body: (Database) throws -> T) throws -> T
    func releaseMemory() async
    // Observation plumbing, used by Observation.swift only:
    func registerObserver(tables: Set<String>) async throws -> ObserverToken
    func unregisterObserver(_ token: ObserverToken)
}

// DatabasePool.swift / InMemoryDatabase.swift
final class DatabasePool: DatabaseWriter {
    init(path: String, label: String = "Plain.AppDatabase",
         prepare: @escaping @Sendable (Database) throws -> Void) throws
}
final class InMemoryDatabase: DatabaseWriter {
    init(label: String = "Plain.AppDatabase", prepare: @escaping @Sendable (Database) throws -> Void = { _ in }) throws
}

// Observation.swift
extension DatabaseWriter {
    func observe<Value: Sendable & Equatable>(
        tracking tables: Set<String>, removeDuplicates: Bool,
        fetch: @escaping @Sendable (Database) throws -> Value
    ) -> AsyncThrowingStream<Value, any Error>
}
```

Names are kept where Plain already uses them (`Database`, `Row`, `Statement`,
`DatabaseValueConvertible`, `DatabaseFunction`, `DatabasePool`). That way a call-site diff is the
import line, the query builder and the records. `DatabaseQueue()` in tests becomes
`InMemoryDatabase()`. This is a mechanical rename because the type is test-only.

`AppDatabase` keeps `writer: any DatabaseWriter`, now our protocol. `prepareDatabase` becomes the
`prepare` closure; it registers `plain_sync_tracking`. The pool runs every other setup statement
itself (section 2).

## 2. Threading, executors and Sendable

**One owner per connection:** a `SerialConnection` holds one connection and one serial
`DispatchQueue(label:, qos: .userInitiated)`. The labels are `Plain.AppDatabase.writer` and
`Plain.AppDatabase.reader.N`. The connection is touched only on that queue. In debug builds,
`dispatchPrecondition(.onQueue)` guards every `Database` entry point.

```swift
final class SerialConnection: @unchecked Sendable {   // invariant: `connection` only on `queue`
    let queue: DispatchQueue
    private let connection: SQLiteConnection      // step 1: GRDB's serialized database instead

    func run<T: Sendable>(_ kind: OperationKind,
                          _ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        let cancellation = OperationCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    continuation.resume(with: Result { try self.perform(kind, cancellation, body) })
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    func runSync<T>(_ kind: OperationKind, _ body: (Database) throws -> T) throws -> T {
        dispatchPrecondition(condition: .notOnQueue(queue))
        return try queue.sync { try perform(kind, OperationCancellation.never, body) }
    }
}
enum OperationKind { case read, write, writeWithoutTransaction, readInMemory }
```

**Why a queue, not an actor:**
- The closures are synchronous; an actor's isolation adds nothing over a serial queue.
- `queue.sync` gives the bootstrap path on the same owner with no second mechanism.
- FIFO order is explicit and matches GRDB's `DispatchQueueActor`, so the thread hops cost the same
  as today.

The async caller suspends on the continuation. No cooperative-pool thread is ever blocked.

**Sendable story:**
- `Database`, `Statement`, `Row` and `RowCursor` are not `Sendable`. They are created on the queue
  and passed into a closure as a parameter.
- In debug builds, `Database` carries an `isLive` flag that `perform` clears on exit. Any later use
  traps, which catches a captured `db` escaping into a stored closure.
- Closures are `@Sendable` and results are `Sendable`. Today no call site returns a `Row` (GRDB's
  `Row` is not Sendable either), so this costs nothing.
- `SerialConnection`, `DatabasePool` and `InMemoryDatabase` are `@unchecked Sendable` with one
  invariant each, written above the type. Their mutable cross-thread state is in `Mutex`.
- `SyncFlags` stays as it is (a `Mutex`). The function body reads it from whichever queue runs the
  statement.

**Pool:**
- The writer `SerialConnection` opens eagerly, in `init`.
- Readers open lazily, up to `FixedChoices.databaseReaderCount = 5`. The reason, recorded in the
  file: it is GRDB's default, and the most concurrent reads seen is 3 (launch plus suggestions).
- `ReaderPool` keeps, under a `Mutex`, `idle: [SerialConnection]`, `opened: Int` and
  `waiters: Deque<CheckedContinuation<SerialConnection, any Error>>`.
- `acquire()`: take an idle reader, else open one if `opened < 5`, else enqueue a waiter (FIFO).
- A waiter cancelled while queued is removed under the lock and resumed with `CancellationError`,
  without touching a database.
- `release(_:)` hands the reader to the first waiter, else returns it to `idle`.
- Opening a reader runs on the new reader's queue, not under the lock.

**Bootstrap:**
- `bootstrapWrite` and `bootstrapRead` call `runSync`, the same `queue.sync` hop GRDB's synchronous
  `barrierWriteWithoutTransaction` and `read` make today.
- They are used only by `AppDatabase.init` and `inMemory()`, before the instance is shared.
- Calling thread: unchanged from today. `AppDatabase.open` is `@concurrent`, so pools bootstrap off
  main. `inMemory()` may run on main (previews, `SceneDelegate`'s in-memory mode), as it does today.
- No async executor waits on them: `queue.sync` blocks only the thread that is constructing the
  database, as today.
- `bootstrapWrite` runs without a transaction, like `migrate`. It uses `OperationCancellation.never`.

**Connection setup:** the same order on every connection, before any other statement. Each step
throws on failure.

| # | Writer | Reader | In-memory |
|---|---|---|---|
| 1 | `sqlite3_open_v2(path, READWRITE\|CREATE\|NOMUTEX\|EXRESCODE)` | `READONLY\|NOMUTEX\|EXRESCODE` (see 11, R6) | `":memory:"`, `READWRITE\|CREATE\|NOMUTEX\|EXRESCODE` |
| 2 | no busy handler | `sqlite3_busy_timeout(10_000)` | no busy handler |
| 3 | `sqlite3_db_config(DQS_DDL, 0)`, `(DQS_DML, 0)` | same | same |
| 4 | `PRAGMA foreign_keys = ON` | same | same |
| 5 | authorizer; commit, rollback and update hooks (section 4) | authorizer only | authorizer and hooks |
| 6 | `prepare` closure (`synchronous = NORMAL`, `plain_sync_tracking`) | same | same |
| 7 | `SELECT * FROM sqlite_master LIMIT 1` (validates the file is a database) | same | same |
| 8 | `PRAGMA journal_mode = WAL`; then `PRAGMA synchronous = NORMAL`; then the `grdb_issue_102` dance if `-wal` is missing or empty | none | none |

`EXRESCODE` is `SQLITE_OPEN_EXRESCODE` (0x02000000). It is equivalent to
`sqlite3_extended_result_codes(db, 1)`; use whichever works on the system SQLite.

The `grdb_issue_102` dance is
`BEGIN IMMEDIATE TRANSACTION; CREATE TABLE grdb_issue_102 (id INTEGER PRIMARY KEY); DROP TABLE grdb_issue_102; COMMIT TRANSACTION`.
It is copied from GRDB's pool, so step 0 can check that it is invisible.

Never set: `trusted_schema = OFF`, `recursive_triggers = ON`, `cache_size` (plan, "Found along the
way").

**Close:** `DatabasePool.close()` closes the readers, then the writer, using `sqlite3_close`, not
`_v2`. That way a leaked statement shows up as `SQLITE_BUSY`, which is asserted in debug builds.
`ProfileDatabases.remove` keeps its current order; its bug is out of scope (plan).

## 3. Transactions and cancellation

### OperationCancellation

```swift
final class OperationCancellation: Sendable {
    private struct State { var cancelled = false; var handle: UInt? }   // sqlite3* as bit pattern
    private let state = Mutex(State())
    static let never = OperationCancellation()

    /// onCancel, any thread.
    func cancel() {
        state.withLock {
            $0.cancelled = true
            if let handle = $0.handle { sqlite3_interrupt(OpaquePointer(bitPattern: handle)) }
        }
    }
    /// On the queue, before the database is touched.
    func install(_ db: OpaquePointer) throws {
        try state.withLock {
            if $0.cancelled { throw CancellationError() }
            $0.handle = UInt(bitPattern: db)
        }
    }
    /// On the queue, after the operation's last statement and before the next operation starts.
    func uninstall() { state.withLock { $0.handle = nil } }
    var isCancelled: Bool { state.withLock { $0.cancelled } }
}
```

`sqlite3_interrupt` is called under the lock. `uninstall` takes the same lock. So once `uninstall`
returns, no cancel can reach this connection. The connection outlives every operation (the pool owns
it), so the handle is never dangling.

A late interrupt can land after the last statement but before `uninstall`. It is harmless:
- SQLite clears `isInterrupted` when a statement starts while no other statement is active
  (`sqlite3Step`: `if( db->nVdbeActive==0 ) isInterrupted = 0`).
- Every operation ends with all of its statements reset (see "Statement hygiene" below).

### perform

```swift
func perform<T>(_ kind: OperationKind, _ c: OperationCancellation, _ body: (Database) throws -> T) throws -> T {
    try c.install(handle)                        // cancelled before its turn: throws, database untouched
    defer { c.uninstall(); db.endOperation() }   // endOperation: resets cursors, clears isLive (debug)
    db.cancellation = c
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
        if schemaCheck { try db.clearSchemaCacheIfNeeded() }   // PRAGMA schema_version (section 5)
        value = try body(db)
    } catch { firstError = error }
    if firstError == nil {
        do { try db.execute(sql: "COMMIT TRANSACTION") }       // throws CancellationError if flagged
        catch { firstError = error }
    }
    if let firstError {
        if db.isInsideTransaction { try? db.ignoringInterruption { try db.execute(sql: "ROLLBACK TRANSACTION") } }
        throw firstError
    }
    return value!
}
```

The transaction SQL text is GRDB's, byte for byte (`BEGIN IMMEDIATE TRANSACTION`,
`COMMIT TRANSACTION`, `ROLLBACK TRANSACTION`). The SQL gate then needs no allowlist entry for it.

**Read COMMIT:** a read's `COMMIT` is exempt from the cancellation check, as in GRDB, so a read
always ends its transaction. A read cancelled mid-body still throws: the next statement, or the
interrupted one, throws `CancellationError`, and `inTransaction` takes the rollback path.

**In-memory read:** `PRAGMA query_only = 1`, `BEGIN DEFERRED TRANSACTION`, body, `COMMIT`, then
`PRAGMA query_only = 0` in a `defer` through `ignoringInterruption`.

### Per-statement check

The check runs at a statement's first `sqlite3_step` after a reset.

```swift
if let c = db.cancellation, c.isCancelled, !statement.isCancellationExempt(readOnlyOperation: kind.isRead) {
    throw CancellationError()
}
```

`isCancellationExempt`:
- `transactionEffect == .rollback`
- `transactionEffect == .commit && readOnlyOperation`
- `isQueryOnlyPragma`

All three come from the statement's metadata, which the authorizer records at prepare (section 5).

**Step result mapping:**
- `SQLITE_INTERRUPT` with `c.isCancelled` maps to `CancellationError`.
- `SQLITE_INTERRUPT` without the flag maps to `DatabaseError`. Only Plain calls `sqlite3_interrupt`,
  so this cannot happen in practice; it stays an error.
- `SQLITE_ABORT` maps to `DatabaseError`.

**ignoringInterruption:** this is GRDB's rule.
1. Run the closure.
2. If it throws `CancellationError`, `SQLITE_INTERRUPT` or `SQLITE_ABORT`, reset every statement on
   the connection (`sqlite3_next_stmt` loop + `sqlite3_reset`).
3. Retry once, with `db.cancellation` temporarily nil.

It is used for `ROLLBACK` and the `query_only` toggles.

**Statement hygiene:** `endOperation()` runs two loops.
1. It calls `sqlite3_reset` on every statement that `sqlite3_stmt_busy` reports as busy. This covers
   cursors left open by an early `break` or a throw.
2. In debug builds, it asserts that `sqlite3_next_stmt` returns only cached statements or none.

**Writer chains:** writer chains (`HistoryRecorder`, `TabSessionWriter`) run in unstructured tasks
and are never cancelled. That is unchanged.

**Contract cases** (plan step 2) map to this code as follows:

| Case | Path |
|---|---|
| Before its turn, or while queued for a reader | `install` throws; `ReaderPool` waiter removed |
| During a statement | interrupt, then `SQLITE_INTERRUPT` + flag, then `CancellationError`, then rollback |
| Between statements | the per-statement check throws |
| At `COMMIT` | `COMMIT` is not exempt for writes: it throws, then rollback |
| Across a handoff | `uninstall` under the lock before the queue takes the next block |

## 4. Change tracking and observation

**State on the writer connection:** touched only on the writer queue.

```swift
final class ObservationRegistry {
    var observedTables: [ObservedTable]               // name (lowercased) + C string + observer ids
    var observers: [ObserverToken: Observer]          // Observer: tables, generation (Mutex<UInt64>), signal
    var dirtyTables: Set<Int>                         // indexes into observedTables, this transaction
    var commitHookFired = false
    var afterCommit: [(onCommit: (Database) -> Void, onRollback: (Database) -> Void)]
}
```

**Hooks:** installed once at open.

- **Update hook:** it returns immediately when `observedTables` is empty, which is the cost when
  nothing is observed. Otherwise it compares the table name against each observed name with
  `strcmp`. Plain observes 2 tables, so a linear scan suffices. A hit inserts the index into
  `dirtyTables`. Triggers' writes reach the hook too, which is how the `syncOutbox` count sees
  trigger inserts.
- **Commit hook:** sets `commitHookFired = true` and returns 0. It does nothing else, because
  callbacks must not run inside the hook.
- **Rollback hook:** clears `dirtyTables` and `commitHookFired`, and marks the pending callbacks for
  rollback delivery.
- **Authorizer:** see below.

**Authorizer** (the writer and in-memory connections only):
- It returns `SQLITE_IGNORE` for `SQLITE_DELETE` when the table is in `observedTables` and does not
  start with `sqlite_`. This disables the truncate optimization for observed tables only, as GRDB
  does.
- It also records statement metadata (section 5).
- It reads `observedTables`, which changes only on the writer queue between operations. So a
  re-prepare inside `sqlite3_step` reads a stable set.
- When the set changes, both statement caches are cleared, so no cached statement keeps a truncate
  plan compiled for the old set. Uncached statements never outlive an operation.

**Delivery:** this runs after every statement step that completes (DONE or error), in
`Statement.step`'s epilogue. `wasInTransaction` is `!autocommit` before the step.

```
if autocommit now == 1:
    if wasInTransaction || commitHookFired:      // explicit COMMIT (even empty), or an autocommit write
        if rollbackHookFired: deliverRollback()  // pending onRollback callbacks, drop dirty
        else: deliverCommit()
    reset commitHookFired, rollbackHookFired
```

`deliverCommit` runs on the writer queue, after `COMMIT` returned `SQLITE_DONE` and before the queue
takes the next operation:
1. For every observer whose tables intersect `dirtyTables`, bump its generation (under its `Mutex`)
   and `signal.yield(())`.
2. Run the `afterCommit` `onCommit` callbacks, in registration order, with `db.cancellation = nil`
   (GRDB runs them ignoring cancellation).
3. Clear the callbacks and `dirtyTables`.

A failed `COMMIT` leaves the transaction open (autocommit stays 0), so nothing is delivered. The
rollback that follows delivers `onRollback` and drops the dirty set. This gives
`afterNextTransaction` its contract: it fires on every successful commit, including an empty one,
because `wasInTransaction` is true even when no commit hook fired.

**Observation algorithm** (`Observation.swift`; frontend, the same in both steps):

```swift
func observe<Value>(tracking tables: Set<String>, removeDuplicates: Bool,
                    fetch: @escaping @Sendable (Database) throws -> Value) -> AsyncThrowingStream<Value, any Error> {
    AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
        let task = Task {
            do {
                let token = try await registerObserver(tables: tables)   // a write-queue hop: serialized with writes
                defer { unregisterObserver(token) }
                var last: Value?
                while true {
                    let seen = token.generation                          // read before fetching
                    let value = try await read(fetch)                    // a reader snapshot taken after registration
                    if !(removeDuplicates && value == last) { continuation.yield(value) }
                    last = value
                    try await token.waitForGeneration(after: seen)       // returns at once if already bumped
                }
            } catch is CancellationError {
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
    }
}
```

**Why no update is lost:** registration completes on the writer queue before the first read starts.
Any commit after that bumps the generation after `COMMIT` returns. A commit before a fetch's
snapshot is in the value. A commit after the snapshot bumped the generation past `seen`, so the loop
fetches again. Bursts coalesce into one refetch, which the plan allows.

**Equivalence with GRDB:** table-level tracking equals GRDB's region tracking for Plain's two
observations.
- `favoritesChanges` selects whole `favorite` rows with no `WHERE`, so its GRDB region is the whole
  table.
- `syncOutboxChanges` is `COUNT(*)` over `syncOutbox`.
- Step 1 asserts this in debug. Under the GRDB adapter, `handleEvents(willTrackRegion:)` must report
  exactly the declared tables.

The two public streams, after the port:
- `favoritesChanges()`: `observe(tracking: ["favorite"], removeDuplicates: true)`, wrapped in
  today's `AsyncStream`. An error ends it.
- `syncOutboxChanges()`: `observe(tracking: ["syncOutbox"], removeDuplicates: false)`, filtered to
  `count > 0`. A count-preserving `INSERT OR REPLACE` fires the update hook (delete + insert), so it
  yields.

**In-memory:** it uses the same registry. `read(fetch)` runs on the one connection under
`query_only`.

**Profiles:** each `AppDatabase` has its own registry. Nothing is global.

## 5. Schema cache and statement cache

### Statement metadata (computed at prepare)

The authorizer appends to `connection.preparing: StatementMetadata?`. That field is non-nil only
inside our own `sqlite3_prepare_v3` call; re-prepares during a step see nil and record nothing.

```swift
struct StatementMetadata {
    var invalidatesSchemaCache = false   // any SQLITE_CREATE_*, SQLITE_DROP_*, SQLITE_ALTER_TABLE,
                                         // SQLITE_CREATE_VTABLE/DROP_VTABLE, PRAGMA writes
    var transactionEffect: TransactionEffect?   // SQLITE_TRANSACTION arg1 "BEGIN"/"COMMIT"/"ROLLBACK"
    var isQueryOnlyPragma = false        // SQLITE_PRAGMA arg1 == "query_only"
}
```

`isReadonly` comes from `sqlite3_stmt_readonly`. The authorizer returns `SQLITE_OK` for everything
else. Metadata never goes stale in a way that matters:
- A statement's text decides its transaction effect and pragma name; a schema change cannot alter
  them.
- DDL statements are never cached, because they run through `execute(sql:)`.

### Statement cache

There are two `[String: Statement]` dictionaries per connection. `public` is filled by
`cachedStatement(sql:)`; `internal` holds `PRAGMA schema_version` and the record SQL. The SQL text is
the key, exactly.

- Statements are prepared with `sqlite3_prepare_v3(..., SQLITE_PREPARE_PERSISTENT, ...)`.
- They are reset after every use (`execute` returns, a cursor ends or deinits, `fetchOne` returns)
  and at `endOperation`. Bindings are rebound in full on every use, so `sqlite3_clear_bindings` is
  not needed.
- They are never invalidated for schema changes, because SQLite re-prepares on `SQLITE_SCHEMA` by
  itself (prepare_v3).
- They are cleared when the observed-table set changes (section 4) and by `releaseMemory()`.

**Which SQL is cached** follows the plan ("Raw SQL that GRDB ran uncached stays uncached"):
- `cachedStatement` call sites stay cached.
- Ported query-builder sites use `cachedStatement` only where step 0's perf tests show a gain (see
  section 10, P2). Otherwise they use `makeStatement`, as GRDB's builder does (probed: the builder
  calls `makeStatement`).
- Record SQL (insert, update, upsert, delete by key, select by key) is cached in `internal`. GRDB
  also caches it (`internalCachedStatement`), so the memory profile is unchanged.

**makeStatement** throws `DatabaseError(SQLITE_MISUSE, "Multiple statements found...")` when the tail
holds anything but whitespace or comments, as GRDB does.

**execute(sql:arguments:)** walks the tail pointer.
1. Each statement consumes `sqlite3_bind_parameter_count` positional values from the front of the
   arguments.
2. Named arguments are matched per statement by name, without the prefix.
3. Leftover positional values after the last statement throw "wrong number of statement arguments".
4. An empty statement (comments only) is skipped.

**Argument validation** (`StatementArguments.bind(to:)`) is copied from GRDB's
`extractBindings`:
- Positional count must equal the parameter count.
- Every named parameter must be found.
- `?NNN` mixed with names follows GRDB.

Step 0's probes pin the error cases.

### Schema cache

`SchemaCache` per connection:

```swift
struct SchemaCache {
    var lastSchemaVersion: Int32?
    var mainObjects: Set<String>?      // lowercased names of tables and views from main.sqlite_master
    var tempObjects: Set<String>?      // from sqlite_temp_master
}
```

- `tableExists(name)`:
  1. Fill `mainObjects` lazily from `SELECT type, name FROM sqlite_master WHERE type IN ('table', 'view')`
     (the cached `internal` statement), then `tempObjects` likewise.
  2. Return true if the lowercased `name` is in either set, or equals `sqlite_master`. The name
     match is case-insensitive, as GRDB's is.
- On the writer, a statement whose metadata says `invalidatesSchemaCache` clears the cache after it
  runs. A rollback also clears it, because DDL may have been undone.
- On readers, `read` calls `clearSchemaCacheIfNeeded()` inside its transaction. It runs
  `PRAGMA schema_version` and clears the cache when the version differs from `lastSchemaVersion`. So
  a warm reader sees `finishIfDone`'s `DROP TABLE` (`HistorySearchIndex.swift:249`). The cost is one
  cached-statement step per read, the same as GRDB.
- Nothing else is cached. `db.columns(in:)` is not needed, because records carry fixed column lists
  that a test verifies (section 6).

`releaseMemory()` runs on each connection's queue (writer first, then idle readers):
`sqlite3_db_release_memory`, clear both statement caches, clear the schema cache. Idle readers are
also closed and `opened` decremented, as GRDB does on a memory warning. The app calls it
(section 10).

## 6. Values, rows and records

### Value conversions (copied from GRDB 7.12 per path)

| Swift | Binds as | Fast path (positioned statement, non-NULL) | Strict path (owned row `DatabaseValue`) |
|---|---|---|---|
| `Int` | integer | `Int(exactly: column_int64)` | integer; real if exact |
| `Int64` | integer | `column_int64` | integer; real if exact and in range |
| `Double` | real; NaN binds NULL **(probed)** | `column_double` | integer or real |
| `Bool` | integer 0/1 | `column_int64 != 0` | GRDB's `Bool.fromDatabaseValue` (step 0 pins text `'1'`: **(probed)** `true` on both paths) |
| `String` | text, by byte count (NULs kept, **probed**) | `column_text` + `column_bytes` (any type is converted by SQLite: `SELECT 5` is "5", **probed**) | text; blob as UTF-8; integer and real fail (**probed**: nil) |
| `Data` | blob; empty `Data` binds a zero-length blob, `typeof` = `blob` **(probed)** | `column_blob` + `column_bytes`; text as bytes | blob; text as UTF-8 |
| `Date` | text `yyyy-MM-dd HH:mm:ss.SSS`, UTC, en_US_POSIX `DateFormatter` | integer or real: `Date(timeIntervalSince1970: column_double)`; text: `SQLiteDateParser`, then UTC Gregorian `Calendar.date(from:)`; blob: nil | the same rules on `DatabaseValue` |
| `UUID` | text `uuidString` (uppercase) for every column Plain writes | text: `UUID(uuidString:)` (any case, **probed**); 16-byte blob: bytes | the same |
| `URL` | text `absoluteString` | via `String`, then `URL(string:)` | the same |
| `RawRepresentable` | the raw value | the raw value's path, then `init(rawValue:)` | the same |

**Rules:**
- Records and typed fetches use the fast path. `Row` decides per storage: a borrowed row uses the
  fast path; an owned row uses the strict path. This matches GRDB's cursor rows and copied rows.
- **Date writes round to the nearest millisecond through `DateFormatter`** **(probed)**:
  1.0015 s is stored as `.002`, and 1.9996 s as `02.000`.
- Reads give the `Calendar` result, which is not the nearest double. **(Probed:)** `.002` reads back
  as 1.0019999742507935, and `1733000000.1235` round-trips to `1733000000.124`.
- The required identity is "a date read from the database, written and read again, is the same
  Date". `localWins` (`Sync.swift:913`) depends on it. Both halves are therefore copied, not
  reimplemented: the `DateFormatter` for encoding, the parser plus `Calendar` for decoding.
- A faster decoder is allowed only behind a differential test over every millisecond of a sampled
  range and the step-0 date table (section 11, Q2).
- **Parser accept table (copied):** `YYYY-MM-DD`, then optional ` ` or `T` + `HH:MM[:SS[.S+]]`. More
  than 3 fraction digits are truncated (**probed**: `.123456Z` reads as `.123`). Then an optional
  `Z`, `±HH:MM` or `±HHMM`, but only after a time (**probed**: `2024-01-02Z` is rejected). Time-only
  text is rejected for `Date`.
- **Failure:** a typed fetch or record decode **throws** on a non-NULL value that fails conversion,
  or on NULL into a non-optional. `Row` subscripts **trap**, as GRDB's do. A missing column is
  `nil` for an optional subscript and a trap for a non-optional one.
- **Row name lookup:** case-insensitive, first match. An owned row keeps one shared
  `RowLayout` (`names: [String]`, `index: [String: Int]` built on the lowercased names, keeping the
  first index). `Row.fetchAll` builds it once per statement.

`Row` storage:

```swift
enum Storage {
    case borrowed(unowned Statement, generation: UInt32)     // debug: trap if the cursor moved on
    case owned(RowLayout, ContiguousArray<DatabaseValue>)
}
```

### Records

```swift
struct RecordTable: Sendable {
    let name: String
    let columns: [String]              // encoding order = SELECT projection order = INSERT column order
    let primaryKey: [String]
    let updateColumns: [String]        // physical (PRAGMA table_xinfo) order, minus the primary key
    let insertSQL, updateSQL, upsertSQL, deleteByKeySQL, selectByKeySQL: String   // generated in init
    let projection: String             // "\"id\", \"url\", ..." for hand-written SELECTs
    func projection(alias: String) -> String          // "\"r\".\"id\", ..." for joins
}

protocol StoredRecord {
    static var table: RecordTable { get }
    init(row: Row) throws                              // decode(…, at: i) by index, in `columns` order
    func encode(into values: inout ContiguousArray<DatabaseValue>)   // `columns` order
}
protocol RowIDRecord: StoredRecord {                   // records whose id is assigned on insert
    mutating func didInsert(rowID: Int64)
}

extension StoredRecord {
    func insert(_ db: Database) throws                  // insertSQL; every column, NULLs included
    func update(_ db: Database) throws                  // updateSQL; throws RecordNotFound if changesCount == 0
    func upsert(_ db: Database) throws                  // upsertSQL
    func save(_ db: Database) throws                    // primary key all NULL: insert; else update, and insert on RecordNotFound
    static func deleteOne(_ db: Database, key: some DatabaseValueConvertible) throws -> Bool
    static func fetchOne(_ db: Database, key: some DatabaseValueConvertible) throws -> Self?
    static func fetchAll(_ db: Database, sql: String, arguments: StatementArguments = []) throws -> [Self]
    static func fetchOne(_ db: Database, sql: String, arguments: StatementArguments = []) throws -> Self?
    static func fetchAll(_ statement: Statement, arguments: StatementArguments = []) throws -> [Self]
}
extension RowIDRecord {
    mutating func insert(_ db: Database) throws         // then didInsert(rowID: db.lastInsertedRowID)
    mutating func save(_ db: Database) throws
}
```

**SQL shapes**, generated with GRDB's exact quoting and spacing **(probed)**:

```
insert: INSERT INTO "t" ("a", "b", "c") VALUES (?,?,?)
update: UPDATE "t" SET "b"=?, "c"=? WHERE "a"=?            (SET in physical order; PK joined with " AND ")
upsert: INSERT INTO "t" ("a", "b", "c") VALUES (?,?,?) ON CONFLICT DO UPDATE SET "b" = "excluded"."b", "c" = "excluded"."c"
        (SET in encoding order, PK excluded; no conflict target; no RETURNING, see Deviations)
delete: DELETE FROM "t" WHERE "a" = ?
select: SELECT <projection> FROM "t" WHERE "a" = ?
```

**Projection guard:** in debug builds, record fetches from caller SQL check once per statement that
`statement.columnNames` equals `table.columns`, compared case-insensitively. This catches a stray
`*` or a reordered projection at the first run. The plan's rule is no `*` and no `tab.*`.

**Physical-order guard:** `RecordTableTests` migrates a fresh database. For every record it asserts
that `updateColumns` equals `PRAGMA table_xinfo` order filtered to `columns` minus the PK. For
`HistoryPlace`, it also asserts that `searchOrder` is absent from `columns`.

**The 10 records** (columns in encoding order; `*` marks the PK):

| Record | Table | Columns | Kind | Write calls | Notes |
|---|---|---|---|---|---|
| `HistoryVisit` | `historyVisit` | id\*, url, title, visitedAt, kind | RowID | insert | `kind` added in v3; v1 fixtures seed by raw SQL |
| `HistoryPlace` | `historyPlace` | id\*, url, address, title, visitCount, lastVisitedAt, frecency | RowID | insert, update | never `searchOrder` (v12); `recordVisit`'s select must work on the v2-era table (runs inside v2) |
| `Favorite` | `favorite` | id\*, url, title, position | RowID | insert | |
| `ReadingListItem` | `readingListItem` | id\*, url, address, title, siteName, excerpt, addedAt, readAt, copyLength | RowID | save, insert, update | |
| `ClosedTabRecord` | `closedTab` | rowID\*, batchID, tabPosition, closedAt, id, windowID, windowIndex, previousTabID, pane, wasFocused, splitID, splitSide, splitFocused, url, title, openerID, isPinned, createdAt, lastActiveAt, thumbnailFile, thumbnailRevision, profileID | plain (rowID NULL on insert, autoincrement) | insert | physical order differs: …thumbnailRevision, profileID (v9), splitID, splitSide (v13), splitFocused (v15). Insert lists encoding order, which is legal |
| `TabRecord` | `tab` | id\*, url, title, position, lastActiveAt, isArchived, archivedAt, windowID, openerID, isPinned, createdAt, thumbnailFile, thumbnailRevision, profileID | plain | upsert | UUIDs uppercase; encoding order = physical order |
| `ProfileRecord` | `profile` | id\*, name, position | plain | none (cached raw upsert) | |
| `TabWindowRecord` | `tabWindow` | id\*, position, panes, focusedPane, profileID, splits | plain | insert | |
| `Favicon` | `favicon` | host\*, data, updatedAt | plain | upsert | |
| `DownloadEntry` | `download` | id\*, fileName, sourceURL, bytes, finishedAt | plain | save (UUID PK: update first) | |

The column lists above come from today's stored properties, in declaration order. A synthesized
`Codable` encodes in that order, and GRDB's `PersistenceContainer` keeps it. The step 1 encoding
oracle (plan) proves each list against a frozen copy of today's GRDB record.

The public records (`HistoryVisit`, `Favorite`, `ReadingListItem`, `TabRecord`, `Favicon`,
`DownloadEntry`) keep `Codable`, `Hashable`, `Sendable` and `Identifiable`. They lose the GRDB
conformances and the public `didInsert(_: InsertionSuccess)`. No code outside Storage uses either
(verified by grep on 2026-12-04).

## 7. Step 1 adapter over GRDB, and the step 2 swap

### Step 1: `Backend/` over GRDB

Each backend type wraps GRDB's and calls only GRDB's public API, plus `sqliteStatement` and
`sqliteConnection`, which are public.

| Ours | Step 1 implementation |
|---|---|
| `Database` | holds `unowned let grdb: GRDB.Database`, created per closure call. `execute` maps to `grdb.execute(sql:arguments:)` after converting `StatementArguments` 1:1 to `GRDB.StatementArguments` through `GRDB.DatabaseValue`. `changesCount`, `lastInsertedRowID` and `tableExists` forward. `afterNextTransaction` forwards to GRDB's. `trace` maps GRDB's `TraceEvent.statement` (`sql`, `expandedSQL`). |
| `Statement` | wraps `GRDB.Statement`. `execute` forwards. `cachedStatement` forwards to `grdb.cachedStatement`. |
| `RowCursor` / fast decode | wraps `GRDB.RowCursor`. After `next()`, our decoders read `sqlite3_column_*` from `grdbStatement.sqliteStatement`. So **decoding is our code from step 1 on**. Owned rows are copied the same way. |
| Binding | our `DatabaseValue` maps to `GRDB.DatabaseValue` (`.null`, `Int64`, `Double`, `String`, `Data`). **Encoding is our code from step 1 on**: dates are formatted by our formatter and passed as text. |
| `DatabasePool` | wraps `GRDB.DatabasePool`, with the same configuration as today (label, `prepareDatabase`, QoS default). `read`, `write` and `writeWithoutTransaction` forward with `{ try body(Database(grdb: $0)) }`. GRDB keeps its own cancellation. `bootstrapWrite` maps to `barrierWriteWithoutTransaction`, and `bootstrapRead` to the sync `read`. `releaseMemory` maps to `GRDB.releaseMemory()`. |
| `InMemoryDatabase` | wraps `GRDB.DatabaseQueue()`. |
| `DatabaseFunction` | builds a `GRDB.DatabaseFunction` with `pure: false`; arguments are converted. A thrown error propagates: GRDB reports it to SQLite with `sqlite3_result_error`, and our step 2 does the same. |
| Observation | `registerObserver` is not used in step 1. `Observation.swift` gets a backend hook `observeValues(tracking:removeDuplicates:fetch:)`, implemented with `ValueObservation.tracking { try fetch(Database(grdb: $0)) }`, `.removeDuplicates()` when asked, and `.values(in: pool)`. Debug builds assert the tracked region's tables equal `tracking`. |
| `Migrator` | **ours from step 1** (frontend). It runs on `bootstrapWrite`, executing its SQL through the adapter. GRDB's `DatabaseMigrator` is no longer used. |

So in step 1, GRDB owns connections, queues, hooks, cancellation, caches and region observation.
Plain owns the SQL, value coding, records, the migrator and the API. The step 0 transcripts, SQL
gate and fixtures prove everything Plain owns.

**Lane bridges** (step 1 only, removed at lane 0 close-out):
- `Database(grdb:)` stays internal to `Backend/`.
- An unported file that still takes `GRDB.Database` gets `extension GRDB.Database { var plain: Database }`,
  so a ported function can be called from it. Ported files never see `GRDB.Database`.
- `AppDatabase` keeps `writer` (ours) plus `grdbWriter: any GRDB.DatabaseWriter`, both over the same
  pool. `grdbWriter` is deleted when the last unported file is gone.
- Unported files qualify GRDB names (`GRDB.Database`, `GRDB.Row`). That is a mechanical edit in the
  first lane-0 commit.

### Step 2: the swap

Only `Backend/` changes. Every file is rewritten against the C API:
`Database.swift`, `Statement.swift`, `Connection.swift` (new), `SerialConnection.swift`,
`OperationCancellation.swift`, `DatabasePool.swift`, `InMemoryDatabase.swift`,
`ObservationRegistry.swift`, `DatabaseFunction.swift`.

- `Observation.swift`'s backend hook switches to the registry algorithm in section 4. That is one
  `#if`-free change: the hook moves into `ObservationRegistry`.
- The frontend, the call sites, records, the migrator and the tests do not change. A step 2 diff
  touching anything outside `Backend/` fails review unless it is a test addition.
- `import GRDB` disappears from `Backend/` in step 2. Step 3 removes the package.

`DatabaseFunction` in step 2:
- `sqlite3_create_function_v2(db, name, nArg, SQLITE_UTF8, box, xFunc, nil, nil, destroy)`.
- `pure: true` adds `SQLITE_DETERMINISTIC`. Plain passes `false`, and never `SQLITE_DIRECTONLY`.
- The box is an `Unmanaged` retained `DatabaseFunction`, released in `destroy`.
- The body's error goes to `sqlite3_result_error(ctx, message, -1)`.

## 8. Step 0 harness

The harness lives in the test target (`Tests/StorageTests/Harness/`). It is written against the API
subset, which has the same spelling on GRDB and on ours (`Row.fetchAll(db, sql:)`,
`database.writer.read`). So in step 1 its files lose only `import GRDB`. One file,
`HarnessBackend.swift`, holds the two spots that differ between backends: attaching a trace and
registering a test function. In step 1 the encoding oracle files and the cross-open files go in
`Tests/StorageTests/Oracle/`. They keep `import GRDB` and use qualified names (`GRDB.Database`) until
step 3.

```swift
struct Transcript: Codable, Equatable {
    var scenario: String
    var steps: [Step]
    struct Step: Codable, Equatable {
        var call: String                    // "addFavorite(url: https://a.example/)"
        var result: JSONValue               // normalized return value, or {"error": "<type>"}
        var sql: [String]                   // unexpanded, after the housekeeping filter
        var dumps: [String: TableDump]      // touched tables only
    }
}
struct TableDump: Codable, Equatable {
    var columns: [String]
    var rows: [[Cell]]                      // ordered by the table's natural key, not by rowid
    struct Cell: Codable, Equatable { var type: String; var value: JSONValue }   // typeof() + value
}
enum JSONValue: Codable, Equatable { case null, bool(Bool), int(Int64), double(Double), string(String), array([JSONValue]), object([String: JSONValue]) }

final class Normalizer {
    func uuid(_ raw: String) -> String       // "<uuid#3>", the first-seen order
    func clock(_ raw: String) -> String      // "<now#2>", asserted ordered and inside the run window
    func rowid(table: String, naturalKey: [JSONValue], rowid: Int64) -> String  // identity map
    func json(_ text: String) -> JSONValue   // semantic JSON compare
}

final class SQLRecorder {                    // HarnessBackend: attach via db.trace
    func begin(step: String); func end() -> [String]
    static let housekeeping: [Regex<Substring>]   // dropped before compare (below)
}

enum Goldens {
    /// `PLAIN_REGENERATE_GOLDENS=1` writes the file, then fails the test, so the diff is reviewed.
    static func assertMatches<T: Codable & Equatable>(_ value: T, _ name: String, file: StaticString = #filePath, line: UInt = #line)
}
```

**Files:**

```
Tests/StorageTests/
  Harness/   Transcript.swift, Normalizer.swift, SQLRecorder.swift, Goldens.swift, HarnessBackend.swift
  Scenarios/ HistoryScenarios.swift, FavoritesScenarios.swift, TabsScenarios.swift, ClosedTabsScenarios.swift,
             ReadingListScenarios.swift, SiteSettingsScenarios.swift, DownloadsFaviconsScenarios.swift,
             PrivacyReportScenarios.swift, InputHistoryScenarios.swift, SettingsScenarios.swift,
             ImportScenarios.swift, MaintenanceScenarios.swift, SyncScenarios.swift, ProfilesScenarios.swift
  Contract/  ValueProbeTests.swift, DateParserTests.swift, SchemaGoldenTests.swift, MigrationCheckpointTests.swift,
             FixtureOpenTests.swift, QueryPlanTests.swift, ReaderOpenTests.swift
             (step 2 adds CancellationTests, TransactionTests, ObservationTests, CrossOpenTests, FTSIntegrityTests)
  Goldens/   transcripts/*.json, schema.json, migrations/<identifier>.json, plans/*.json, sql-allowlist.json
  Fixtures/  current.sqlite, v1.sqlite, v4.sqlite, v11.sqlite, v12-mid-move.sqlite, v15.sqlite
```

`Package.swift`: `StorageTests` gets `resources: [.copy("Goldens"), .copy("Fixtures")]`, as
`WebEngineTests` does. Tests copy a fixture into a temp directory before opening it, and delete it
in `tearDown`.

**Rules:**
- **Housekeeping filter.** These are dropped before comparing SQL, **(probed)** on GRDB:
  - `PRAGMA database_list`
  - `SELECT type, name, tbl_name, sql FROM sqlite_master`
  - `PRAGMA main.table_xinfo(...)`, `PRAGMA main.table_list(...)`, `PRAGMA main.index_list(...)`,
    `PRAGMA main.index_info(...)`
  - `PRAGMA schema_version`
  - our own `SELECT type, name FROM sqlite_master ...`
  - the `grdb_issue_102` statements
- **Allowlist** (`sql-allowlist.json`): each entry is `{grdb, ours, reason}` with exact strings.
  Expected entries:
  - every builder `SELECT *` becomes an explicit projection;
  - every record `upsert` loses ` RETURNING "rowid"`;
  - `RecordTable.selectByKeySQL` replaces `SELECT * ... WHERE "id" = ?`.
  - Anything else differing fails.
- **Bindings.** The SQL gate also compares expanded SQL, as a diagnostic, through `typeof()` dumps.
  Where GRDB's builder bound a constant, the port keeps the parameter. **(Probed:)**
  `"isArchived" = ?` with 0; the empty `contains` becomes `WHERE ?` with 0 or 1, not a literal (see
  Deviations).
- **Query plans.** For every distinct application SELECT in the transcripts, run
  `EXPLAIN QUERY PLAN` on a migrated, seeded database. Plans must be equal, with `id` and `parent`
  columns dropped.
- **Value probes** (`ValueProbeTests`) cover every row of the section 6 table, both paths, plus:
  - the date table: the probed values and the parser accept/reject list;
  - Double edges: ±0, ±inf, NaN, subnormal, max;
  - `Int` overflow from `Int64.max` on 32-bit (n/a on Plain's platforms, asserted unreachable);
  - invalid UUID, date and enum values through a record, a copied row and a cursor.
- **Reader open** (`ReaderOpenTests`) answers plan item "READONLY vs `grdb_issue_102`":
  1. Write a WAL database.
  2. Checkpoint TRUNCATE.
  3. Close it, then delete `-wal` and `-shm`.
  4. Open the pool and read from 5 concurrent readers while the writer is idle, then while it
     writes.
  5. Assert no `SQLITE_CANTOPEN` or `SQLITE_READONLY_*`.
- **Fixtures** are generated once, in step 0, by `FixtureGenerator` (a test that runs only with
  `PLAIN_REGENERATE_FIXTURES=1`), then committed. They are never regenerated after step 0. A guard
  test compares each fixture's SHA-256 with `Fixtures/manifest.json`.

## 9. Port order, call-site inventory and lanes

**Inventory** (Storage, 2026-12-04). The counts are approximate and set the lane split.

| File | Query builder | Records | Raw execute | Typed fetch | Row fetch | Writer access | Lane |
|---|---|---|---|---|---|---|---|
| AppDatabase | 0 | 0 | 1 | 0 | 0 | 4 | 0 |
| Schema | 0 | 1 | 2 | 1 | 1 | 0 | 0 |
| HistorySearchIndex | 0 | 1 | 14 | 2 | 1 | 1 | 0 |
| Sync (`SyncSchema`, `SyncFlags`) | | | | | | | 0 |
| History (`HistoryPlace` + `HistoryVisit` types) | | | | | | | 0 |
| History (the rest) | 10 | 6 | 15 | 2 | 8 | 11 | A |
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
| Sync (the rest) | 12 | 9 | 47 | 26 | 13 | 29 | B |

Typed-fetch spellings in use today: `Int.fetchOne` 31, `Row.fetchAll` 30, `String.fetchAll` 21,
`Row.fetchOne` 12, `String.fetchOne` 9, `Data.fetchOne` 7, `Bool.fetchOne` 6, `Int64.fetchAll` 4,
`Date.fetchOne` 3, `UUID.fetchSet` 2, `Row.fetchCursor` 2, `Int.fetchAll`, `Double.fetchOne` and
`Date.fetchAll` 1 each. The API covers exactly these, plus record fetches.

**Tests that import GRDB** (ported with their lane): ComplexityCurve, SiteSettings, HistoryScreen,
OmniboxPerformance, Import, PrivacyReport, ProfileStorage, RankingStore, SyncStorage, History,
TabSessionPerformance, Maintenance, ReadingList, TabSession, SearchIndex, OpenTabParity,
SuggestionRanking, and `CloudSyncTests/FakeCloud.swift`.

Test idioms and their replacements:

| Today | Becomes |
|---|---|
| `DatabaseQueue()` + `AppDatabase.migrator.migrate(queue, upTo:)` | `InMemoryDatabase()` + the same call |
| `db.create(virtualTable:)` (SearchIndexTests:15) | raw SQL |
| `plainFailOnce` (TabSessionTests:299,325) | our `DatabaseFunction` + `DatabaseError(message:)` |
| `appliedMigrations` | `Migrator.appliedMigrations` |
| `db.checkpoint(.truncate)` | ours |

**Order** (steps 0 to 3, from the plan). Step 1 breaks down as follows.

1. **Lane 0 (one implementer, serial; lands before the lanes start):**
   1. Frontend and `Backend/` over GRDB, then `MemberImportVisibility`, then qualifying GRDB names in
      unported files.
   2. The 10 records, with their encoding-oracle differential tests (`Oracle/`).
   3. `Migrator`, and `Schema.swift` migrations as raw SQL copied from the step-0 migration
      captures. The migration-checkpoint goldens must pass byte for byte.
   4. `HistorySearchIndex.swift`, `SyncSchema.create`, `SyncFlags.register`, and `HistoryPlace` and
      `HistoryVisit`. The migrations call these.
   5. `AppDatabase` (writer + bridge + `releaseMemory()`), and the app's calls to `releaseMemory()`
      (section 10).
   6. Gate: transcripts, schema golden, migration checkpoints, fixtures, encoding oracle.
2. **Lanes A and B, in parallel, each in its own worktree off lane 0's merge:**
   - **Lane A** (history and search): History, HistoryRecorder, InputHistory, PrivacyReportRows,
     Import, Maintenance, and their tests.
   - **Lane B** (tabs, sync and the rest): Tabs, TabSessionWriter, Favorites, ReadingList,
     Favicons, Downloads, SiteSettings, SettingsStore, the rest of Sync, their tests, and
     `CloudSyncTests/FakeCloud.swift`.

   The lanes touch disjoint files. `Sync.swift` is lane B's alone, and lane A calls into it only
   through `AppDatabase` methods. Each lane lands when its transcripts and SQL gate pass.
3. **Lane 0 close-out:** delete the bridges and `grdbWriter`. Then grep: `import GRDB` appears only
   in `Sources/Storage/SQLite/Backend/` and `Tests/StorageTests/Oracle/`. Then run the perf (6) and
   device gates. Step 1 lands on `dev`.

Each ported query-builder site takes its SQL verbatim from the step-0 capture of the scenario that
exercises it (`Goldens/transcripts`). No SQL is written from memory. A builder site that no scenario
reaches is a coverage gap: add the scenario first.

## 10. Performance

**Hot paths and budgets** (`perf/budgets.json`):

| Budget | Path | What this design does for it |
|---|---|---|
| `suggestionsMs` (target 8.3, fail 50) | `addressBarCandidates`: one reader snapshot, cached statements, cursor early break | Index-based decoding instead of Codable-by-name. No change to SQL or plans. One queue hop, as now. |
| `launchMs`, `searchFieldMs`, `lastTabMs` (target 150) | `AppDatabase.init` (open, WAL, migrate check, 2 bootstrap reads), then `readTabSession` | Same statement count at open. The migrator reads `grdb_migrations` once. Tab session reads use generated projections and index decoding. |
| `memoryMB` (target 60) | statement and schema caches, reader count | Same caching policy as GRDB; `releaseMemory()` on warning and background |
| others | not storage-bound | none |

**Rules:**
- **P1. No main-thread database work.** Every entry point is `async`, except bootstrap.
  `DatabasePool`'s `runSync` asserts `dispatchPrecondition(.notOnQueue(.main))` in debug builds,
  because `AppDatabase.open` is `@concurrent`. `InMemoryDatabase` skips the assertion: previews and
  the in-memory mode call `inMemory()` on main today, and the plan keeps that.
- **P2. Caching changes need numbers.** A builder site moves to `cachedStatement` only when an
  existing perf test improves by more than the ratchet tolerance (10%). The site is listed in
  `decisions.md` with the number. Candidates: `ReadingList.marks(for:)` (two counts per page-menu
  open) and the `Tabs.swift` session reads.
- **P3. Signposts:** keep the existing `PerfSignposts` intervals (maintenance, compaction).
  `SerialConnection` gets a debug-only `os_signpost` interval per operation (`storage.read`,
  `storage.write`), with the queue wait as an event. It is not shipped in release, because storage
  operations are not user interactions.
- **P4. Memory release:**
  - `AppDatabase.releaseMemory()` is public. `ShellUI` (`ProfileDatabases` + the main database
    owner) calls it on `UIApplication.didReceiveMemoryWarningNotification` and
    `didEnterBackgroundNotification`, for the main database and every open profile database.
  - This replaces GRDB's own iOS observers.
  - It is wired in lane 0, so step 1 already exercises it. GRDB's observers also fire in step 1,
    which is harmless: both paths are idempotent.
- **Gates at steps 1 and 2** (plan item 6):
  - `OmniboxPerformanceTests` (p95 < 16 ms at 100k), `TabSessionPerformanceTests`,
    `ImportTests:306`, `SyncTrackingCostTests`, and `PLAIN_CURVES=1 ComplexityCurveTests`
    (plans and file size).
  - Then the device perf gate.
  - Step 2 must also be no slower than step 1 on each of these macOS tests. Run them interleaved
    A/B, 5 runs each, on the same machine, comparing medians within the ratchet tolerance.
- **Expected wins** (not promised):
  - Decoding by index skips GRDB's Codable decoder and the per-row name lookup.
  - Record SQL is pre-generated instead of introspected (`PRAGMA table_xinfo` per table per
    connection, **probed**).
  - Fewer allocations per row.

  None of these may come at the cost of a contract item.

## 11. Risks and open questions

| # | Risk | Mitigation |
|---|---|---|
| R1 | Date decode differs from GRDB's in the last bit (the `Calendar` route is not arithmetic) | Copy the route; differential test over sampled milliseconds and the fixtures; `localWins` scenario in the sync transcripts |
| R2 | A late cancel interrupts the next operation | Interrupt and `uninstall` share one lock; SQLite clears the flag at the next statement start; a contract test runs cancel-at-end in a loop of 10k against a following write |
| R3 | A truncate plan cached before an observation registered misses a `DELETE` without `WHERE` | Clear both caches on observed-set change; contract test: register, then cached `DELETE FROM favorite`, then a value is delivered |
| R4 | DDL text drifts from GRDB's, breaking `sqlite_master` byte equality | Migrations are copied from captures; schema golden and per-identifier checkpoints |
| R5 | Name shadowing during step 1 picks GRDB's member silently | `MemberImportVisibility`; only `Backend/` imports GRDB; lane close-out grep |
| R6 | READONLY readers fail on a WAL file without `-wal`/`-shm` | The `grdb_issue_102` dance at writer open, as GRDB; `ReaderOpenTests` decides. If they fail, readers open `READWRITE` with `PRAGMA query_only = 1` (plan's alternative) |
| R7 | Sync triggers call `plain_sync_tracking()` on a connection without it | Registration is in `prepare` on every connection (table in section 2); cross-open test registers it in GRDB too |
| R8 | The app forgets `releaseMemory()` once GRDB's observers are gone | Wired in lane 0, while GRDB is still present; `memoryMB` gate; a `ShellUI` test asserts both notifications call it |
| R9 | `Row` borrowed past its cursor | Debug generation check; `Row.copy()` documented at the two cursor sites |
| R10 | Behavior hidden in GRDB that no transcript covers | Coverage checklist (plan); a builder site with no capturing scenario blocks the port |

**Open questions:**
- **Q1.** READONLY readers versus `query_only`: decided by `ReaderOpenTests` in step 0 (plan).
- **Q2.** A faster arithmetic date decoder: only with bit-equality proven on every millisecond of
  1970 to 2100 (on macOS, about 4.1e12 values; sampled 1e8 plus all fixtures). Otherwise keep
  `Calendar`. Decide after step 2's perf numbers. It is not needed for any budget today.
- **Q3.** P2 cache candidates: decide with numbers in step 1.
- **Q4.** `releaseMemory` in background closes idle readers. Check that the next foreground read
  does not cost `lastTabMs`, which is measured from cold launch, so it is likely unaffected. Measure
  on device in step 2.

## Deviations from the plan

1. **Builder constants stay bound parameters, not literals.** The plan says `isArchived == false`
   "stays `"isArchived" = 0`" (Design, query builder). **Evidence (probed):** GRDB 7.12 emits
   `SELECT * FROM "tab" WHERE "isArchived" = ? ...` and binds 0. The `0` only appears in expanded
   SQL. The same holds for the empty `contains`: GRDB emits `WHERE ?`, bound 0 or 1. **Change:**
   copy the unexpanded SQL and keep the parameter, so the strict SQL gate compares the same text and
   plans stay identical. `tab_on_isArchived_position` is not a partial index, so a bound value uses
   it the same way.
2. **Statement metadata does not include written tables.** The plan says per-statement metadata
   ("written tables") "is recomputed when SQLite re-prepares" (Connections and transactions).
   **Evidence:** the only consumer of written tables would be change tracking, and the update hook
   reports the table of every changed row, triggers included, at run time. Metadata that is never
   read cannot go stale. **Change:** metadata is only the transaction effect, the `query_only`
   flag and DDL-ness, none of which a schema change can alter (section 5).
3. **"OMIT_AUTORESET" means explicit resets.** The plan's design names `OMIT_AUTORESET` for the
   statement cache. That is a compile-time option of SQLite, and Plain uses the system SQLite, where
   it cannot be set. **Change:** the same behavior comes from an explicit `sqlite3_reset` after every
   use and at operation end (section 5).

Clarifications, not deviations. The plan is silent on each of these, and they are decided here:
- Upsert drops GRDB's `RETURNING "rowid"`. No caller reads it (`TabSessionWriter.swift:165,223,227`,
  `Favicons.swift:31`), and the row effects and `changesCount` are the same. It is an SQL-gate
  allowlist entry.
- The upsert `SET` follows encoding order (**probed**). For both upserted records, `TabRecord` and
  `Favicon`, that order is also the physical order.
- Empty `Data` binds a zero-length blob (**probed**: `typeof` = `blob`). That answers the plan's
  "pinned in step 0"; step 0 keeps the probe.
- `SQLiteDateParser` and parts of the value conversions are copied from GRDB (MIT). Step 1 adds the
  MIT notice in `DateCoding.swift` and `ValueConversion.swift`, plus a `decisions.md` entry. MIT is
  compatible with AGPL-3.0.
- Encoding-oracle and cross-open code stays in `Tests/StorageTests/Oracle/` with qualified GRDB
  names. No separate test target is needed.
