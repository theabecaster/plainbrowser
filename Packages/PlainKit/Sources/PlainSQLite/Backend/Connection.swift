// The SQLite backend, private to Backend/. One SQLite connection over the C API: setup
// (design section 2), statements and caches (section 5), transactions and cancellation checks
// (section 3), change tracking and post-commit delivery (section 4).

import Foundation
import PlainSQLiteShim
import SQLite3

/// `SQLITE_TRANSIENT` does not import into Swift: it is the destructor pointer `-1`.
let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
/// `SQLITE_OPEN_EXRESCODE`: extended result codes from the start.
private let sqliteOpenExtendedResultCodes: Int32 = 0x0200_0000

enum ConnectionRole {
    case writer, reader, memory
}

/// What the authorizer learns while Plain's own `sqlite3_prepare_v3` compiles a statement. All of
/// it depends on the statement text only, so a schema change cannot alter it.
struct StatementMetadata {
    enum TransactionEffect { case begin, commit, rollback }
    var invalidatesSchemaCache = false
    var transactionEffect: TransactionEffect?
    var isQueryOnlyPragma = false
}

/// The kinds of operation a connection runs (design section 3, `perform`).
enum OperationKind {
    /// `BEGIN IMMEDIATE TRANSACTION`, body, `COMMIT TRANSACTION`; rollback and rethrow on error.
    case write
    /// The body alone.
    case writeWithoutTransaction
    /// GRDB's async pool read: `BEGIN DEFERRED`, schema check, body, then commit (or rollback),
    /// whose error is swallowed.
    case read
    /// GRDB's synchronous pool read: a deferred transaction around schema check and body.
    case readSync
    /// GRDB's `DatabaseQueue` read: `query_only` around a deferred transaction.
    case readInMemory
}

extension DatabaseError {
    static func connectionIsClosed() -> DatabaseError {
        DatabaseError(resultCode: SQLITE_MISUSE, message: "Connection is closed")
    }
}

/// How long a reader waits for a lock: GRDB's pool default.
let readerBusyTimeoutMilliseconds: Int32 = 10_000

/// How long the writer waits for SQLite's WAL write lock before its write fails with
/// `SQLITE_BUSY`. The writer is the only connection that writes, but a READONLY reader takes the
/// write lock for a moment when it reads the WAL index header while the writer rewrites it
/// (SQLite's `walIndexReadHdr`: a torn read retries under the write lock). Without a wait, a
/// write that starts in that moment failed ("database is locked"): twice in about 155,000 fuzz
/// pool runs under load, and on demand when the reader is held there (2026-12-08). That moment is
/// microseconds, stretched by preemption to milliseconds; SQLite retries after 1, 2, 5, 10 ms and
/// so on. 5 s is hundreds of times any preemption, so a real write is never lost to it, and short
/// enough that a lock that never frees (a bug, or some other process writing) still surfaces as
/// an error rather than a stalled writer queue. Writes run on the writer's own queue, never the
/// main thread, so a wait cannot freeze the UI. Checkpoints do not wait (`checkpoint`). SQLite
/// waits only when a write starts its transaction (`BEGIN IMMEDIATE`, an autocommit write), never
/// for a deferred transaction that turns into a write; Plain's writes never do that.
let writerBusyTimeoutMilliseconds: Int32 = 5_000

/// One connection. Not thread-safe: `SerialConnection` owns it and touches it only on its queue.
final class NativeConnection {
    let handle: OpaquePointer
    let role: ConnectionRole
    let path: String
    /// The busy timeout set at open (0: none): `checkpoint` lifts it and puts it back.
    private let busyTimeout: Int32
    /// The contract object closures receive; one per connection, live only inside an operation.
    private(set) var database: Database!
    /// Change tracking: writer and in-memory connections only.
    let registry: ObservationRegistry?

    var cancellation: OperationCancellation?
    /// Statements stepped since their last reset, so `endOperation` resets only those.
    private var active: [Statement] = []
    private var publicCache: [String: Statement] = [:]
    private var internalCache: [String: Statement] = [:]
    private var schemaVersion: Int32?
    /// Lowercased names of the tables in main and temp; nil until `tableExists` needs them.
    /// GRDB's schema cache, for `tableExists`: the schema list and each schema's tables, filled
    /// lazily.
    private struct SchemaCache {
        var schemaTableNames: [String]?
        var tables: [String: Set<String>] = [:]
    }
    private var schemaCache = SchemaCache()
    /// Non-nil only inside Plain's own `sqlite3_prepare_v3`.
    fileprivate var preparing: StatementMetadata?
    /// The statement being compiled is a DROP: its DELETE on the dropped table is authorized.
    fileprivate var authorizingDrop = false
    private var queryOnlyDepth = 0
    private var isInsideTransactionBlock = false
    fileprivate var traceBody: (@Sendable (TraceEvent) -> Void)?
    private(set) var isClosed = false

    private init(handle: OpaquePointer, role: ConnectionRole, path: String, busyTimeout: Int32) {
        self.handle = handle
        self.role = role
        self.path = path
        self.busyTimeout = busyTimeout
        registry = role == .reader ? nil : ObservationRegistry()
        database = Database(native: self)
    }

    /// Opens and sets up a connection, in the order of design section 2's table. `busyTimeout`
    /// (milliseconds) replaces the role's own, for tests.
    static func open(
        path: String, role: ConnectionRole, busyTimeout: Int32? = nil, prepare: (Database) throws -> Void
    ) throws -> NativeConnection {
        var flags = SQLITE_OPEN_NOMUTEX | sqliteOpenExtendedResultCodes
        flags |= role == .reader ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        var handle: OpaquePointer?
        let code = sqlite3_open_v2(path, &handle, flags, nil)
        guard code == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) }
            sqlite3_close(handle)
            throw DatabaseError(resultCode: code, message: message)
        }
        // From here on, a failure closes the handle in deinit.
        let roleTimeout: Int32 = switch role {
        case .reader: readerBusyTimeoutMilliseconds
        case .writer: writerBusyTimeoutMilliseconds
        case .memory: 0
        }
        let connection = NativeConnection(handle: handle, role: role, path: path, busyTimeout: busyTimeout ?? roleTimeout)
        try connection.setUp(prepare: prepare)
        return connection
    }

    private func setUp(prepare: (Database) throws -> Void) throws {
        database.isLive = true
        defer { database.isLive = false }
        if busyTimeout > 0 { sqlite3_busy_timeout(handle, busyTimeout) }
        plain_sqlite_disable_double_quoted_strings(handle)
        try executeUncached("PRAGMA foreign_keys = ON")
        installAuthorizer()
        registry?.installHooks(on: handle)
        try prepare(database)
        // Fail early on a file that is not a database.
        let validation = try makeStatement("SELECT * FROM sqlite_master LIMIT 1", persistent: false)
        _ = try validation.nativeStep(self)
        validation.reset()
        if role == .writer { try setUpWAL() }
    }

    /// GRDB's `setUpWALMode`, including the `grdb_issue_102` dance when `-wal` is missing or
    /// empty, so READONLY readers can open.
    private func setUpWAL() throws {
        let journal = try makeStatement("PRAGMA journal_mode = WAL", persistent: false)
        let mode: String? = try journal.nativeStep(self) ? sqlite3_column_text(journal.handle, 0).map { String(cString: $0) } : nil
        journal.reset()
        guard mode == "wal" else { throw DatabaseError(message: "could not activate WAL Mode at path: \(path)") }
        try executeUncached("PRAGMA synchronous = NORMAL")
        let walPath = path + "-wal"
        let size = (try? FileManager.default.attributesOfItem(atPath: walPath)[.size] as? Int) ?? 0
        if size == 0 {
            try inTransaction(immediate: true) {
                try execute(sql: "CREATE TABLE grdb_issue_102 (id INTEGER PRIMARY KEY);\nDROP TABLE grdb_issue_102;",
                            arguments: [], tapping: false)
            }
        }
    }

    deinit {
        if !isClosed {
            publicCache.removeAll()
            internalCache.removeAll()
            active.removeAll()
            sqlite3_close_v2(handle)
        }
    }

    /// `sqlite3_close`, not `_v2`, so a leaked statement shows up as `SQLITE_BUSY`.
    func close() throws {
        guard !isClosed else { return }
        active.removeAll()
        publicCache.removeAll()
        internalCache.removeAll()
        let code = sqlite3_close(handle)
        guard code == SQLITE_OK else {
            throw DatabaseError(resultCode: code, message: String(cString: sqlite3_errmsg(handle)))
        }
        isClosed = true
    }

    // MARK: - Operations

    var isReadOnly: Bool { role == .reader || queryOnlyDepth > 0 }
    var isInsideTransaction: Bool { sqlite3_get_autocommit(handle) == 0 }

    func perform<T>(_ kind: OperationKind, _ cancellation: OperationCancellation, _ body: (Database) throws -> T) throws -> T {
        self.cancellation = cancellation
        database.isLive = true
        defer { endOperation() }
        switch kind {
        case .write:
            return try inTransaction(immediate: true) { try body(database) }
        case .writeWithoutTransaction:
            defer {
                precondition(!isInsideTransaction, "A transaction has been left opened at the end of a database access")
            }
            return try body(database)
        case .read:
            try executeUncached("BEGIN DEFERRED TRANSACTION")
            defer {
                // Commit or rollback, but always leave the transaction (GRDB: the commit may fail
                // with a CancellationError).
                do { try executeUncached("COMMIT TRANSACTION") } catch { try? rollback() }
            }
            try clearSchemaCacheIfNeeded()
            return try body(database)
        case .readSync:
            return try inTransaction(immediate: false) {
                try clearSchemaCacheIfNeeded()
                return try body(database)
            }
        case .readInMemory:
            return try readOnly { try inTransaction(immediate: false) { try body(database) } }
        }
    }

    /// Resets the statements this operation stepped, delivers what is still pending, and ends the
    /// `Database`'s life for this operation.
    private func endOperation() {
        // A reset can end an autocommit statement's transaction (an `INSERT … RETURNING` read
        // only to its first row commits there). Deliver it now, not with some later statement.
        // The callbacks that delivery runs can end one the same way (their own reset, or a
        // statement they leave active), so repeat until nothing is left to deliver.
        repeat {
            resetActiveStatements()
            if registry != nil { deliverIfNeeded(wasInTransaction: false, outcome: .succeeded) }
            deliverDeferred()
        } while !active.isEmpty || hasUndeliveredEnd
        database.isLive = false
        cancellation = nil
        #if DEBUG
        var statement = sqlite3_next_stmt(handle, nil)
        while let current = statement {
            assert(sqlite3_stmt_busy(current) == 0, "statement still busy after its operation: \(String(cString: sqlite3_sql(current)))")
            statement = sqlite3_next_stmt(handle, current)
        }
        #endif
    }

    /// A transaction ended outside a transaction block and was not delivered yet.
    private var hasUndeliveredEnd: Bool {
        guard let registry, !isInsideTransaction else { return false }
        return registry.completion != .none
    }

    private func resetActiveStatements() {
        for statement in active {
            sqlite3_reset(statement.handle)
            statement.isActive = false
            statement.invalidateRows()
        }
        active.removeAll(keepingCapacity: true)
    }

    /// GRDB's `inTransaction`, with its exact SQL.
    func inTransaction<T>(immediate: Bool, _ body: () throws -> T) throws -> T {
        try executeUncached(immediate ? "BEGIN IMMEDIATE TRANSACTION" : "BEGIN DEFERRED TRANSACTION")
        let wasInsideBlock = isInsideTransactionBlock
        isInsideTransactionBlock = true
        defer { isInsideTransactionBlock = wasInsideBlock }
        let firstError: any Error
        do {
            let value = try body()
            // A transaction SQLite rolled back by itself throws SQLITE_ABORT, not "no transaction
            // is active".
            try checkForAbortedTransaction(sql: nil)
            isInsideTransactionBlock = wasInsideBlock
            try executeUncached("COMMIT TRANSACTION")
            return value
        } catch {
            firstError = error
        }
        try? rollback()
        throw firstError
    }

    func rollback() throws {
        if isInsideTransaction {
            try ignoringInterruption { try executeUncached("ROLLBACK TRANSACTION") }
        }
    }

    /// GRDB's `readOnly` for a read-write connection: `PRAGMA query_only` around `body`.
    private func readOnly<T>(_ body: () throws -> T) throws -> T {
        if queryOnlyDepth == 0 {
            // SQLite applies a flag pragma when it compiles it. An interrupt in its step would
            // throw with `query_only` left on, and every later write would fail with
            // SQLITE_READONLY. A cancel still stops the read, at its next statement.
            if let cancellation {
                try cancellation.suppressingInterrupts { try executeUncached("PRAGMA query_only = 1") }
            } else {
                try executeUncached("PRAGMA query_only = 1")
            }
        }
        queryOnlyDepth += 1
        var result = Result { try body() }
        queryOnlyDepth -= 1
        if queryOnlyDepth == 0 {
            do {
                try ignoringInterruption { try executeUncached("PRAGMA query_only = 0") }
            } catch {
                if case .success = result { result = .failure(error) }
            }
        }
        return try result.get()
    }

    /// GRDB's rule: on `CancellationError`, `SQLITE_INTERRUPT` or `SQLITE_ABORT`, reset the
    /// prepared statements, then retry once, with interrupts suppressed.
    func ignoringInterruption<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error where Self.isInterruption(error) {
            resetActiveStatements()
            var statement = sqlite3_next_stmt(handle, nil)
            while let current = statement {
                sqlite3_reset(current)
                statement = sqlite3_next_stmt(handle, current)
            }
            if let cancellation { return try cancellation.suppressingInterrupts(body) }
            return try body()
        }
    }

    private static func isInterruption(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        guard let error = error as? DatabaseError else { return false }
        return error.resultCode == SQLITE_INTERRUPT || error.resultCode == SQLITE_ABORT
    }

    private func checkForAbortedTransaction(sql: String?) throws {
        if isInsideTransactionBlock && sqlite3_get_autocommit(handle) != 0 {
            throw DatabaseError(resultCode: SQLITE_ABORT, message: "Transaction was aborted", sql: sql)
        }
    }

    // MARK: - Statements

    /// Compiles the first statement at `start`, recording its metadata through the authorizer.
    private func compile(
        _ start: UnsafePointer<CChar>, persistent: Bool, tail: inout UnsafePointer<CChar>?
    ) throws -> (OpaquePointer?, StatementMetadata) {
        var statement: OpaquePointer?
        preparing = StatementMetadata()
        authorizingDrop = false
        let code = sqlite3_prepare_v3(
            handle, start, -1, persistent ? UInt32(SQLITE_PREPARE_PERSISTENT) : 0, &statement, &tail
        )
        let metadata = preparing!
        preparing = nil
        guard code == SQLITE_OK else {
            let message = String(cString: sqlite3_errmsg(handle))
            if (code & 0xFF == SQLITE_INTERRUPT || code & 0xFF == SQLITE_ABORT), cancellation?.interruptsNow == true {
                throw CancellationError()
            }
            throw DatabaseError(resultCode: code, message: message, sql: String(cString: start))
        }
        return (statement, metadata)
    }

    /// Exactly one statement; throws `SQLITE_MISUSE` "Multiple statements found…" when the tail
    /// holds more than whitespace and comments.
    func makeStatement(_ sql: String, persistent: Bool) throws -> Statement {
        try sql.withCString { start in
            var tail: UnsafePointer<CChar>?
            let (compiled, metadata) = try compile(start, persistent: persistent, tail: &tail)
            guard let compiled else {
                throw DatabaseError(resultCode: SQLITE_ERROR, message: "empty statement", sql: sql)
            }
            let statement = Statement(native: self, handle: compiled, metadata: metadata)
            var rest = tail
            while let current = rest, current.pointee != 0 {
                var extra: OpaquePointer?
                var next: UnsafePointer<CChar>?
                let code = sqlite3_prepare_v3(handle, current, -1, 0, &extra, &next)
                if extra != nil || code != SQLITE_OK {
                    sqlite3_finalize(extra)
                    throw DatabaseError(
                        resultCode: SQLITE_MISUSE,
                        message: "Multiple statements found. To execute multiple statements, use Database.execute(sql:) or Database.allStatements(sql:) instead.",
                        sql: sql
                    )
                }
                if next == current { break }
                rest = next
            }
            return statement
        }
    }

    func cachedStatement(_ sql: String) throws -> Statement {
        if let statement = publicCache[sql] { return statement }
        let statement = try makeStatement(sql, persistent: true)
        publicCache[sql] = statement
        return statement
    }

    func internalCachedStatement(_ sql: String) throws -> Statement {
        if let statement = internalCache[sql] { return statement }
        let statement = try makeStatement(sql, persistent: true)
        internalCache[sql] = statement
        return statement
    }

    /// Every statement in `sql`, in order, walked with the tail pointer (design section 5).
    func execute(sql: String, arguments: StatementArguments, tapping: Bool) throws {
        var arguments = arguments
        let initialCount = arguments.values.count
        try sql.withCString { start in
            var cursor: UnsafePointer<CChar>? = start
            while let current = cursor, current.pointee != 0 {
                var tail: UnsafePointer<CChar>?
                let (compiled, metadata) = try compile(current, persistent: false, tail: &tail)
                if let compiled {
                    let statement = Statement(native: self, handle: compiled, metadata: metadata)
                    try statement.execute(resolving: &arguments, allowingRemainingValues: true, tapping: tapping)
                }
                if tail == current { break }
                cursor = tail
            }
        }
        if !arguments.values.isEmpty {
            throw DatabaseError(resultCode: SQLITE_MISUSE, message: "wrong number of statement arguments: \(initialCount)")
        }
    }

    /// Backend SQL (transactions, pragmas, schema queries): never reported to the binding tap.
    /// Backend-internal SQL that is not kept prepared: setup PRAGMAs and transaction control.
    /// GRDB prepares these per use too; keeping them cached on every connection cost more memory
    /// than GRDB for a sub-microsecond gain.
    func executeUncached(_ sql: String) throws {
        let statement = try makeStatement(sql, persistent: false)
        defer { statement.reset() }
        while try statement.nativeStep(self) {}
    }

    func executeInternal(_ sql: String) throws {
        let statement = try internalCachedStatement(sql)
        statement.reset()
        while try statement.nativeStep(self) {}
    }

    // MARK: Statement life cycle (called by `Statement.nativeStep`)

    /// The first step after a reset: aborted-transaction and cancellation checks, then tracking.
    @inline(__always)
    func statementWillStart(_ statement: Statement) throws {
        #if DEBUG
        precondition(database.isLive, "A Database was used outside of its operation")
        #endif
        try checkForAbortedTransaction(sql: statement.sql)
        if let cancellation, cancellation.interruptsNow, !isCancellationExempt(statement.metadata) {
            throw CancellationError()
        }
        authorizingDrop = false
        statement.isActive = true
        statement.wasInTransaction = sqlite3_get_autocommit(handle) == 0
        active.append(statement)
    }

    private func isCancellationExempt(_ metadata: StatementMetadata) -> Bool {
        switch metadata.transactionEffect {
        case .rollback: return true
        case .commit where isReadOnly: return true
        default: return metadata.isQueryOnlyPragma
        }
    }

    @inline(__always)
    func deactivate(_ statement: Statement) {
        statement.isActive = false
        if let index = active.lastIndex(where: { $0 === statement }) {
            active.swapAt(index, active.count - 1)
            active.removeLast()
        }
    }

    /// The error for a failed step, read before the statement is reset.
    func stepError(_ code: Int32, _ statement: Statement) -> any Error {
        let message = String(cString: sqlite3_errmsg(handle))
        if code & 0xFF == SQLITE_INTERRUPT || code & 0xFF == SQLITE_ABORT, cancellation?.interruptsNow == true {
            return CancellationError()
        }
        return DatabaseError(resultCode: code, message: message, sql: statement.sql)
    }

    /// The epilogue of every statement that completes (`DONE` or an error).
    @inline(__always)
    func statementDidFinish(_ statement: Statement, _ outcome: StatementOutcome) {
        if outcome == .succeeded {
            if statement.metadata.invalidatesSchemaCache { clearSchemaCache() }
        } else {
            evictFromCaches(statement)
        }
        if registry != nil { deliverIfNeeded(wasInTransaction: statement.wasInTransaction, outcome: outcome) }
    }

    // MARK: - Delivery (design section 4)

    enum StatementOutcome { case succeeded, failed, cancelled }

    private func deliverIfNeeded(wasInTransaction: Bool, outcome: StatementOutcome) {
        guard let registry, sqlite3_get_autocommit(handle) != 0 else { return }
        let completion = registry.completion
        guard wasInTransaction || completion != .none else { return }
        // Detach first: the finished transaction's state leaves the registry before any callback.
        let end = ObservationRegistry.TransactionEnd(
            completion: completion, outcome: outcome, dirty: registry.dirty,
            registrationLimit: completion == .none ? registry.nextRegistration : registry.registrationsAtCompletion
        )
        registry.dirty = 0
        registry.completion = .none
        if completion == .rollback { schemaCache = SchemaCache() }
        // A callback's own statement ended a transaction: it is reported once the callbacks
        // being delivered have run, in order (deviation K14: never from inside a callback).
        if registry.delivering {
            registry.deferredEnds.append(end)
            return
        }
        deliver(end, registry)
        deliverDeferred()
    }

    private func deliver(_ end: ObservationRegistry.TransactionEnd, _ registry: ObservationRegistry) {
        // As GRDB: a statement that fails and takes its transaction with it (a constraint error
        // outside a transaction, `INSERT OR ROLLBACK`) is not reported; callbacks wait for the
        // next transaction. GRDB ignores a failure after a commit hook too; its changes stay
        // pending for the next delivery. One exception (deviation K13): a cancelled operation
        // whose statement SQLite interrupted reports its rollback, so a cancelled write never
        // has its callbacks run by a later write's commit.
        if end.outcome == .failed || (end.outcome == .cancelled && end.completion != .rollback) {
            if end.completion == .commit { registry.dirty |= end.dirty }
            return
        }
        // A successful statement that ended a transaction without a hook is an empty deferred
        // transaction's COMMIT, which GRDB reports as a commit.
        let committed = end.completion != .rollback
        // Read-only transactions are not notified (GRDB enters query_only before its read
        // transaction for that reason); their callbacks wait for the next transaction. A read
        // changes nothing, so its `dirty` is what a failed statement left pending: keep it.
        if queryOnlyDepth > 0 {
            registry.dirty |= end.dirty
            return
        }
        // Only the callbacks registered before the transaction ended: one registered later, from
        // another callback, waits for the next transaction, as on GRDB.
        let count = registry.pending.firstIndex { $0.registration >= end.registrationLimit } ?? registry.pending.count
        let callbacks: [ObservationRegistry.Callback]
        if count == registry.pending.count {
            callbacks = registry.pending
            registry.pending = []
        } else {
            callbacks = Array(registry.pending.prefix(count))
            registry.pending.removeFirst(count)
        }
        registry.delivering = true
        defer { registry.delivering = false }
        let deliver = {
            if committed {
                registry.bump(end.dirty)
                for callback in callbacks { callback.onCommit(self.database) }
            } else {
                for callback in callbacks { callback.onRollback(self.database) }
            }
        }
        if let cancellation { cancellation.suppressingInterrupts(deliver) } else { deliver() }
    }

    /// The transactions that callbacks' own statements ended, reported in order once no callback
    /// runs. Also called before the queue takes the next operation.
    private func deliverDeferred() {
        guard let registry, !registry.delivering else { return }
        while !registry.deferredEnds.isEmpty {
            deliver(registry.deferredEnds.removeFirst(), registry)
        }
    }

    func afterNextTransaction(
        onCommit: @escaping @Sendable (Database) -> Void, onRollback: @escaping @Sendable (Database) -> Void
    ) {
        precondition(!isReadOnly, "Read-only transactions are not notified")
        let registry = registry!
        registry.pending.append((registry.nextRegistration, onCommit, onRollback))
        registry.nextRegistration += 1
    }

    // MARK: - Observation registry (writer queue, between statements)

    func addObserver(_ box: ObserverBox, tracking tables: Set<String>) {
        if registry!.add(box, tracking: tables) { clearStatementCaches() }
    }

    func removeObserver(_ box: ObserverBox) {
        if registry!.remove(box) { clearStatementCaches() }
    }

    /// A statement compiled before a table became observed may use the truncate optimization,
    /// which the update hook never sees (risk R3); cached statements are recompiled instead.
    private func clearStatementCaches() {
        publicCache.removeAll()
        internalCache.removeAll()
    }

    // MARK: - Schema cache

    /// GRDB 7.12's `tableExists` exactly (`Database+Schema.swift`): the schema list from
    /// `PRAGMA database_list` with temp moved first (it shadows the others), then each schema's
    /// objects read lazily with `SELECT type, name, tbl_name, sql FROM <schema table>`, stopping at
    /// the first schema that has the table. Both levels are cached until the schema cache clears.
    func tableExists(_ name: String) throws -> Bool {
        let lowercased = name.lowercased()
        for schemaTable in try schemaTableNames() where try tables(in: schemaTable).contains(lowercased) {
            return true
        }
        return false
    }

    /// GRDB's `fetchSchemaIdentifiers` and `schemaTableName`: an attached schema's name is used
    /// unquoted, as GRDB does.
    private func schemaTableNames() throws -> [String] {
        if let names = schemaCache.schemaTableNames { return names }
        var names: [String] = []
        let list = try makeStatement("PRAGMA database_list", persistent: false)
        defer { list.reset() }
        while try list.nativeStep(self) {
            let schema = sqlite3_column_text(list.handle, 1).map { String(cString: $0) } ?? ""
            switch schema {
            case "main": names.append("sqlite_master")
            case "temp": names.append("sqlite_temp_master")
            default: names.append("\(schema).sqlite_master")
            }
        }
        if let temp = names.firstIndex(of: "sqlite_temp_master") { names.swapAt(temp, 0) }
        schemaCache.schemaTableNames = names
        return names
    }

    /// The lowercased names of the tables in one schema (GRDB's `SchemaInfo`, tables only).
    private func tables(in schemaTable: String) throws -> Set<String> {
        if let tables = schemaCache.tables[schemaTable] { return tables }
        var tables = Set<String>()
        let statement = try makeStatement("SELECT type, name, tbl_name, sql FROM \(schemaTable)", persistent: false)
        defer { statement.reset() }
        while try statement.nativeStep(self) {
            guard let type = sqlite3_column_text(statement.handle, 0),
                  let tableName = sqlite3_column_text(statement.handle, 1),
                  String(cString: type) == "table"
            else { continue }
            tables.insert(String(cString: tableName).lowercased())
        }
        schemaCache.tables[schemaTable] = tables
        return tables
    }

    /// Readers: a schema change on the writer (`HistorySearchIndex`'s `DROP TABLE`) clears the
    /// warm reader's cache at its next read.
    private func clearSchemaCacheIfNeeded() throws {
        let statement = try internalCachedStatement("PRAGMA schema_version")
        statement.reset()
        defer { statement.reset() }
        let version: Int32? = try statement.nativeStep(self) ? sqlite3_column_int(statement.handle, 0) : nil
        if version != schemaVersion {
            schemaVersion = version
            clearSchemaCache()
        }
    }

    /// GRDB's `clearSchemaCache`: the schema cache and both statement caches, so no cached
    /// statement outlives a schema change (GRDB: SQLite re-prepares a limited number of times).
    private func clearSchemaCache() {
        schemaCache = SchemaCache()
        publicCache.removeAll()
        internalCache.removeAll()
    }

    /// GRDB's rule: a statement whose step failed is not reused from a cache, as `sqlite3_reset`
    /// may not restore it (and SQLite may have changed the connection since it was compiled: a
    /// flag pragma takes effect when it is prepared). Callers that hold it may still run it.
    private func evictFromCaches(_ statement: Statement) {
        // Keys are the caller's SQL; `Statement.sql` is trimmed, so a miss falls back to a scan.
        func evict(_ cache: inout [String: Statement]) -> Bool {
            if cache[statement.sql] === statement {
                cache[statement.sql] = nil
                return true
            }
            guard let key = cache.first(where: { $0.value === statement })?.key else { return false }
            cache[key] = nil
            return true
        }
        if !evict(&publicCache) { _ = evict(&internalCache) }
    }

    // MARK: - Memory

    /// `sqlite3_db_release_memory`, both statement caches and the schema cache.
    /// A no-op once closed: `close()` freed `handle`. Runs on the connection's queue, as `close()`
    /// does, so a racing close is either fully before or fully after.
    func releaseMemory() {
        guard !isClosed else { return }
        clearStatementCaches()
        schemaCache = SchemaCache()
        schemaVersion = nil
        sqlite3_db_release_memory(handle)
    }

    // MARK: - Functions, checkpoint, trace

    func add(function: DatabaseFunction) {
        let box = Unmanaged.passRetained(function).toOpaque()
        let flags = SQLITE_UTF8 | (function.isPure ? SQLITE_DETERMINISTIC : 0)
        let code = sqlite3_create_function_v2(
            handle, function.name, function.argumentCount, flags, box,
            { context, count, values in
                let function = Unmanaged<DatabaseFunction>.fromOpaque(sqlite3_user_data(context)!).takeUnretainedValue()
                var arguments: [DatabaseValue] = []
                arguments.reserveCapacity(Int(count))
                for index in 0..<Int(count) { arguments.append(DatabaseValue(sqliteValue: values![index])) }
                do {
                    DatabaseFunction.report(try function.function(arguments)?.databaseValue ?? .null, in: context)
                } catch let error as DatabaseError {
                    if let message = error.message { sqlite3_result_error(context, message, -1) }
                    sqlite3_result_error_code(context, error.extendedResultCode)
                } catch {
                    sqlite3_result_error(context, "\(error)", -1)
                }
            },
            nil, nil,
            { box in Unmanaged<DatabaseFunction>.fromOpaque(box!).release() }
        )
        precondition(code == SQLITE_OK, "sqlite3_create_function_v2 failed: \(code)")
    }

    func checkpoint(_ mode: CheckpointMode) throws {
        let kind: Int32 = switch mode {
        case .passive: SQLITE_CHECKPOINT_PASSIVE
        case .full: SQLITE_CHECKPOINT_FULL
        case .restart: SQLITE_CHECKPOINT_RESTART
        case .truncate: SQLITE_CHECKPOINT_TRUNCATE
        }
        var walFrames: Int32 = -1
        var checkpointed: Int32 = -1
        // A checkpoint answers SQLITE_BUSY at once when a reader holds an old snapshot, as before
        // the writer had a busy timeout: its callers retry later (Maintenance, messages-storage
        // S10.4) and must not hold the writer queue while a long read finishes.
        if busyTimeout > 0 { sqlite3_busy_timeout(handle, 0) }
        defer { if busyTimeout > 0 { sqlite3_busy_timeout(handle, busyTimeout) } }
        let code = sqlite3_wal_checkpoint_v2(handle, "main", kind, &walFrames, &checkpointed)
        switch code {
        case SQLITE_OK: return
        case SQLITE_MISUSE: throw DatabaseError(resultCode: code)
        default: throw DatabaseError(resultCode: code, message: String(cString: sqlite3_errmsg(handle)))
        }
    }

    func trace(_ body: (@Sendable (TraceEvent) -> Void)?) {
        traceBody = body
        guard body != nil else {
            sqlite3_trace_v2(handle, 0, nil, nil)
            return
        }
        sqlite3_trace_v2(handle, UInt32(SQLITE_TRACE_STMT), { _, context, statement, unexpanded in
            guard let context, let statement, let unexpanded else { return 0 }
            let connection = Unmanaged<NativeConnection>.fromOpaque(context).takeUnretainedValue()
            guard let body = connection.traceBody else { return 0 }
            let text = String(cString: unexpanded.assumingMemoryBound(to: CChar.self))
            if text.hasPrefix("--") {
                body(TraceEvent(sql: text, expandedSQL: text))
            } else {
                var expanded = ""
                if let cString = sqlite3_expanded_sql(OpaquePointer(statement)) {
                    expanded = String(cString: cString).trimmedSQLStatement
                    sqlite3_free(cString)
                }
                body(TraceEvent(sql: text.trimmedSQLStatement, expandedSQL: expanded))
            }
            return 0
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    // MARK: - Authorizer

    private func installAuthorizer() {
        sqlite3_set_authorizer(handle, { context, action, first, second, _, _ in
            Unmanaged<NativeConnection>.fromOpaque(context!).takeUnretainedValue().authorize(action, first, second)
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    private func authorize(_ action: Int32, _ first: UnsafePointer<CChar>?, _ second: UnsafePointer<CChar>?) -> Int32 {
        switch action {
        case SQLITE_DROP_TABLE, SQLITE_DROP_VTABLE, SQLITE_DROP_TEMP_TABLE, SQLITE_DROP_INDEX, SQLITE_DROP_TEMP_INDEX,
             SQLITE_DROP_VIEW, SQLITE_DROP_TEMP_VIEW, SQLITE_DROP_TRIGGER, SQLITE_DROP_TEMP_TRIGGER:
            authorizingDrop = true
            preparing?.invalidatesSchemaCache = true
        case SQLITE_ATTACH, SQLITE_DETACH, SQLITE_ALTER_TABLE, SQLITE_CREATE_INDEX, SQLITE_CREATE_TABLE,
             SQLITE_CREATE_TEMP_INDEX, SQLITE_CREATE_TEMP_TABLE, SQLITE_CREATE_TEMP_TRIGGER, SQLITE_CREATE_TEMP_VIEW,
             SQLITE_CREATE_TRIGGER, SQLITE_CREATE_VIEW, SQLITE_CREATE_VTABLE:
            preparing?.invalidatesSchemaCache = true
        case SQLITE_DELETE:
            // Disable the truncate optimization for observed tables only, so the update hook sees
            // each deleted row. Deletions from sqlite_* tables and a DROP's own delete stay allowed.
            guard !authorizingDrop, let first, let registry, !registry.tables.isEmpty,
                  strncmp(first, "sqlite_", 7) != 0, registry.index(of: first) != nil
            else { return SQLITE_OK }
            return SQLITE_IGNORE
        case SQLITE_TRANSACTION:
            guard preparing != nil, let first else { return SQLITE_OK }
            if strcmp(first, "BEGIN") == 0 {
                preparing!.transactionEffect = .begin
            } else if strcmp(first, "COMMIT") == 0 {
                preparing!.transactionEffect = .commit
            } else if strcmp(first, "ROLLBACK") == 0 {
                preparing!.transactionEffect = .rollback
            }
        case SQLITE_PRAGMA:
            if preparing != nil, let first { preparing!.isQueryOnlyPragma = sqlite3_stricmp(first, "query_only") == 0 }
        default:
            break
        }
        return SQLITE_OK
    }
}

extension String {
    /// GRDB's `trimmedSQLStatement`: without leading or trailing whitespace, newlines and `;`.
    /// The common case (nothing to trim) skips Foundation.
    var trimmedSQLStatement: String {
        func isPlain(_ byte: UInt8?) -> Bool {
            guard let byte else { return true }
            return byte > 0x20 && byte < 0x80 && byte != UInt8(ascii: ";")
        }
        if isPlain(utf8.first) && isPlain(utf8.last) { return self }
        return trimmingCharacters(in: CharacterSet(charactersIn: ";").union(.whitespacesAndNewlines))
    }
}

extension DatabaseValue {
    /// A function argument, copied out of SQLite.
    init(sqliteValue value: OpaquePointer?) {
        switch sqlite3_value_type(value) {
        case SQLITE_INTEGER: self = .integer(sqlite3_value_int64(value))
        case SQLITE_FLOAT: self = .real(sqlite3_value_double(value))
        case SQLITE_TEXT:
            let count = Int(sqlite3_value_bytes(value))
            guard let bytes = sqlite3_value_text(value), count > 0 else { self = .text(""); return }
            self = .text(String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self))
        case SQLITE_BLOB:
            let count = Int(sqlite3_value_bytes(value))
            guard let bytes = sqlite3_value_blob(value), count > 0 else { self = .blob(Data()); return }
            self = .blob(Data(bytes: bytes, count: count))
        default: self = .null
        }
    }
}

extension DatabaseFunction {
    static func report(_ value: DatabaseValue, in context: OpaquePointer?) {
        switch value {
        case .null: sqlite3_result_null(context)
        case .integer(let value): sqlite3_result_int64(context, value)
        case .real(let value): sqlite3_result_double(context, value)
        case .text(let value):
            var value = value
            value.withUTF8 { bytes in
                if let base = bytes.baseAddress, bytes.count > 0 {
                    base.withMemoryRebound(to: CChar.self, capacity: bytes.count) {
                        sqlite3_result_text(context, $0, Int32(bytes.count), sqliteTransient)
                    }
                } else {
                    sqlite3_result_text(context, "", 0, sqliteTransient)
                }
            }
        case .blob(let data):
            if data.isEmpty {
                withUnsafeBytes(of: 0) { sqlite3_result_blob(context, $0.baseAddress, 0, sqliteTransient) }
            } else {
                data.withUnsafeBytes { sqlite3_result_blob(context, $0.baseAddress, Int32($0.count), sqliteTransient) }
            }
        }
    }
}
