import Foundation
@testable import PlainSQLite
import SQLite3
import Synchronization

/// Runs one fuzzed sequence on one backend and writes down everything it can see: each
/// statement's result or error, the `afterNextTransaction` callbacks in order, what each
/// observation settled on, and the final contents of the database.
final class FuzzRunner: Sendable {
    struct Outcome: Sendable {
        /// Compared line by line across backends.
        var transcript: [String] = []
        /// Broken invariants of this backend alone (a mismatch is not needed to fail on these).
        var violations: [String] = []
        /// Observations that never caught up. In the transcript too; counted to spot misses that
        /// both backends share (SQLite's own limits).
        var lost = 0
    }

    /// State the bodies (on the database's queues) and the runner share.
    private final class Shared: Sendable {
        let lines = Mutex<[String]>([])
        /// K3: GRDB's schema cache may be stale after a rolled-back schema change, so `tableExists`
        /// on the writer is not compared until the next clean schema change.
        let schemaCacheIsUncertain = Mutex(false)
        /// The last body left its transaction midway (COMMIT, ROLLBACK, RAISE(ROLLBACK)…): states
        /// in between were visible to observations.
        let leftTransaction = Mutex(false)

        func add(_ line: String) { lines.withLock { $0.append(line) } }
        func drain() -> [String] {
            lines.withLock { lines in
                defer { lines.removeAll() }
                return lines
            }
        }
    }

    private final class Observer: Sendable {
        final class State: Sendable {
            /// Values since the last barrier.
            let values = Mutex<[String]>([])
            let last = Mutex<String?>(nil)
            let end = Mutex<String?>(nil)
            let fetches = Atomic<Int>(0)
            let breakAtNext = Atomic<Bool>(false)
        }

        let id: Int
        let fetch: @Sendable (Database) throws -> String
        let removeDuplicates: Bool
        let state = State()
        let task: Task<Void, Never>

        var end: String? { state.end.withLock { $0 } }
        var fetchCount: Int { state.fetches.load(ordering: .relaxed) }

        init(id: Int, writer: any DatabaseWriter, tables: [Int], spelling: Int, removeDuplicates: Bool) {
            self.id = id
            self.removeDuplicates = removeDuplicates
            let fetch = FuzzRunner.digest(of: tables)
            self.fetch = fetch
            let state = state
            let observation = writer.observe(tracking: FuzzRunner.spell(tables, spelling), removeDuplicates: removeDuplicates) { db in
                state.fetches.add(1, ordering: .relaxed)
                return try fetch(db)
            }
            task = Task {
                do {
                    for try await value in observation {
                        state.values.withLock { $0.append(value) }
                        state.last.withLock { $0 = value }
                        if state.breakAtNext.load(ordering: .relaxed) { break }
                    }
                    state.end.withLock { $0 = "finished" }
                } catch {
                    state.end.withLock { $0 = "failed: \(fuzzRender(error))" }
                }
            }
        }
    }

    /// The names of `tables`, in the case the observation declares them.
    static func spell(_ tables: [Int], _ spelling: Int) -> Set<String> {
        Set(tables.map { index in
            let name = FuzzSchema.observable[index].name
            return switch spelling {
            case 1: name.uppercased()
            case 2: name.lowercased()
            default: name
            }
        })
    }

    /// A hash of the full contents of `tables`: any change to them changes it.
    static func digest(of tables: [Int]) -> @Sendable (Database) throws -> String {
        { db in
            var text = ""
            for index in tables {
                let table = FuzzSchema.observable[index]
                for row in try Row.fetchAll(db, sql: "SELECT \(table.columns) FROM \(table.name) ORDER BY rowid") {
                    for column in 0..<row.count { text += fuzzRender(row.databaseValue(at: column)) + "|" }
                    text += "\n"
                }
                text += "--\n"
            }
            return fuzzHash(text.utf8)
        }
    }

    // MARK: Running a sequence

    static func run(_ ops: [FuzzOp], kind: WriterKind, backend: BackendKind, path: String?) async -> Outcome {
        let env = FuzzEnv()
        let shared = Shared()
        var outcome = Outcome()
        var writer: any DatabaseWriter
        do {
            switch kind {
            case .memory:
                writer = try InMemoryDatabase(label: "PlainSQLiteFuzz", backend: backend, prepare: env.prepare)
                try writer.bootstrapWrite { db in try db.execute(sql: FuzzSchema.all) }
            case .pool:
                writer = try DatabasePool(path: path!, label: "PlainSQLiteFuzz", backend: backend, prepare: env.prepare)
            }
        } catch {
            outcome.violations.append("open failed: \(fuzzRender(error))")
            return outcome
        }

        var observers: [Int: Observer] = [:]
        /// Stopped observers still to check: (observer, fetch count sampled two ops after the stop).
        var stopped: [(observer: Observer, atOp: Int, sample: Int?)] = []
        /// The states each live observation may have seen since the last barrier.
        var candidates: [Int: [String]] = [:]
        var intervalIsStrict = true
        var callbacksMayWrite = false

        func waitForEnd(_ observer: Observer, _ what: String) async {
            let deadline = Date().addingTimeInterval(5)
            while observer.end == nil {
                guard Date() < deadline else {
                    outcome.violations.append("observation #\(observer.id) did not end after \(what)")
                    return
                }
                try? await Task.sleep(for: .milliseconds(1))
            }
        }

        func stopAll(_ what: String) async {
            for observer in observers.values.sorted(by: { $0.id < $1.id }) {
                observer.task.cancel()
                await waitForEnd(observer, what)
            }
            for entry in stopped {
                entry.observer.task.cancel()
                await waitForEnd(entry.observer, what)
            }
            observers = [:]
            candidates = [:]
        }

        func barrier() async {
            for observer in observers.values.sorted(by: { $0.id < $1.id }) {
                let expected: String
                do { expected = try await writer.read(observer.fetch) } catch {
                    outcome.transcript.append("  observation #\(observer.id): digest ! \(fuzzRender(error))")
                    continue
                }
                let deadline = Date().addingTimeInterval(3)
                var settled = false
                while true {
                    if observer.state.last.withLock({ $0 }) == expected { settled = true; break }
                    if observer.end != nil || Date() > deadline { break }
                    try? await Task.sleep(for: .microseconds(200))
                }
                let seen = observer.state.values.withLock { values in
                    defer { values.removeAll() }
                    return values
                }
                if settled {
                    outcome.transcript.append("  observation #\(observer.id): settled on \(expected)")
                } else if let end = observer.end {
                    outcome.transcript.append("  observation #\(observer.id): ended, \(end)")
                } else {
                    outcome.lost += 1
                    outcome.transcript.append("  observation #\(observer.id): LOST UPDATE, last value is not the final state \(expected)")
                    if FuzzConfig.trace { FileHandle.standardError.write(Data("lost: seen \(seen), expected \(expected), fetches \(observer.fetchCount)\n".utf8)) }
                }
                if intervalIsStrict && !callbacksMayWrite, let allowed = candidates[observer.id] {
                    for value in seen where !allowed.contains(value) {
                        outcome.violations.append("observation #\(observer.id) saw \(value), which was never a committed state (\(allowed))")
                    }
                }
                // The step 2 backend only: GRDB let a repeat through once under load (seed 127898,
                // not reproduced).
                if backend == .native, observer.removeDuplicates, zip(seen, seen.dropFirst()).contains(where: { $0 == $1 }) {
                    outcome.violations.append("observation #\(observer.id) removes duplicates, but saw two equal values in a row")
                }
                candidates[observer.id] = [expected]
            }
            intervalIsStrict = true
        }

        for (opIndex, op) in ops.enumerated() {
            outcome.transcript.append("op \(opIndex): \(op.label)")
            var result: Result<Void, any Error> = .success(())
            switch op {
            case .write(let statements):
                if statements.contains(where: \.registersWritingCallback) { callbacksMayWrite = true }
                do {
                    try await writer.write { db in try Self.body(statements, db, env, shared, .write, isWriterConnection: true) }
                } catch { result = .failure(error) }
                if shared.leftTransaction.withLock({ $0 }) { intervalIsStrict = false }
            case .writeWithoutTransaction(let statements):
                if statements.contains(where: \.registersWritingCallback) { callbacksMayWrite = true }
                intervalIsStrict = false
                do {
                    try await writer.writeWithoutTransaction { db in try Self.body(statements, db, env, shared, .loose, isWriterConnection: true) }
                } catch { result = .failure(error) }
            case .bootstrapWrite(let statements):
                if statements.contains(where: \.registersWritingCallback) { callbacksMayWrite = true }
                intervalIsStrict = false
                do {
                    try writer.bootstrapWrite { db in try Self.body(statements, db, env, shared, .loose, isWriterConnection: true) }
                } catch { result = .failure(error) }
            case .read(let statements):
                do {
                    try await writer.read { db in try Self.body(statements, db, env, shared, .read, isWriterConnection: kind == .memory) }
                } catch { result = .failure(error) }
            case .bootstrapRead(let statements):
                do {
                    try writer.bootstrapRead { db in try Self.body(statements, db, env, shared, .read, isWriterConnection: kind == .memory) }
                } catch { result = .failure(error) }
            case .observe(let id, let tables, let spelling, let removeDuplicates):
                let observer = Observer(id: id, writer: writer, tables: tables, spelling: spelling, removeDuplicates: removeDuplicates)
                observers[id] = observer
                candidates[id] = []
            case .stopObserving(let id, let how):
                guard let observer = observers.removeValue(forKey: id) else { break }
                candidates[id] = nil
                if how == 0 {
                    observer.task.cancel()
                    await waitForEnd(observer, "its task was cancelled")
                } else {
                    observer.state.breakAtNext.store(true, ordering: .relaxed)
                }
                stopped.append((observer, opIndex, nil))
            case .barrier:
                await barrier()
            case .releaseMemory:
                await writer.releaseMemory()
            case .reopen:
                guard kind == .pool else { break }
                await stopAll("the database closed")
                stopped = []
                do {
                    try writer.close()
                    writer = try DatabasePool(path: path!, label: "PlainSQLiteFuzz", backend: backend, prepare: env.prepare)
                } catch { result = .failure(error) }
                shared.schemaCacheIsUncertain.withLock { $0 = false }
            }
            outcome.transcript += shared.drain()
            if case .failure(let error) = result {
                let onReader: Bool = if kind == .pool, op.isRead { true } else { false }
                outcome.transcript.append("  threw \(fuzzRender(error, onReader: onReader))")
            }
            let callbacks = env.callbackLog.withLock { log in
                defer { log.removeAll() }
                return log
            }
            // KNOWN (Z2): callbacks that write run in a different order. GRDB delivers the callbacks
            // still pending from inside the first callback's own write; the step 2 backend runs
            // them one after the other. The default run compares them as a set.
            if !callbacks.isEmpty {
                outcome.transcript.append("  callbacks: \((FuzzConfig.strict ? callbacks : callbacks.sorted()).joined(separator: ", "))")
            }

            // What each live observation may now legitimately report.
            if op.changesData {
                for observer in observers.values {
                    if let state = try? await writer.read(observer.fetch) { candidates[observer.id, default: []].append(state) }
                }
            }
            // An observation that ended must not fetch again (one fetch may have been in flight).
            for index in stopped.indices where stopped[index].sample == nil && opIndex >= stopped[index].atOp + 2 {
                if stopped[index].observer.end != nil { stopped[index].sample = stopped[index].observer.fetchCount }
            }
        }

        outcome.transcript.append("end")
        await barrier()
        for entry in stopped {
            // The step 2 backend only: on GRDB a fetch already waiting for its turn when the
            // observation ended still runs (seen under load, seed 105843).
            if backend == .native, let sample = entry.sample, entry.observer.fetchCount != sample {
                outcome.violations.append("observation #\(entry.observer.id) fetched again after it ended")
            }
        }
        await stopAll("the end of the run")

        // Final contents: through the writer for an in-memory database, through raw SQLite for a file.
        switch kind {
        case .memory:
            let lines: [String]? = try? writer.bootstrapWrite { db in
                fuzzDump(
                    query: { sql in try Row.fetchAll(db, sql: sql).map { row in (0..<row.count).map { row.databaseValue(at: $0) } } },
                    execute: { sql in try db.execute(sql: sql) }
                )
            }
            outcome.transcript += lines ?? ["dump failed"]
            do { try writer.close() } catch { outcome.transcript.append("close threw \(fuzzRender(error))") }
        case .pool:
            do { try writer.close() } catch { outcome.transcript.append("close threw \(fuzzRender(error))") }
            do {
                let raw = try RawSQLite(path: path!)
                outcome.transcript += fuzzDump(query: raw.query, execute: raw.execute)
                outcome.transcript.append("journal_mode: \(((try? raw.query("PRAGMA journal_mode")) ?? []).first?.first.map(fuzzRender) ?? "?")")
            } catch {
                outcome.transcript.append("dump failed: \(fuzzRender(error))")
            }
        }
        return outcome
    }

    // MARK: One body

    private enum BodyKind { case write, loose, read }

    private static func isSchemaChange(_ sql: String) -> Bool {
        let upper = sql.uppercased()
        return upper.contains("CREATE ") || upper.contains("DROP ") || upper.contains("ALTER ")
    }

    private static func body(
        _ statements: [FuzzStatement], _ db: Database, _ env: FuzzEnv, _ shared: Shared, _ kind: BodyKind, isWriterConnection: Bool
    ) throws {
        var schemaChangedInTransaction = false
        var leftTransaction = false
        defer {
            if kind == .loose && db.isInsideTransaction {
                // Both backends trap on a transaction left open by `writeWithoutTransaction`.
                do {
                    try db.execute(sql: "ROLLBACK")
                    shared.add("  (rolled back the transaction left open)")
                } catch {
                    shared.add("  (rollback of the transaction left open ! \(fuzzRender(error)))")
                }
                leftTransaction = true
            }
            if kind != .read {
                shared.leftTransaction.withLock { $0 = leftTransaction }
                // A schema change inside a transaction that may have rolled back: uncertain. The
                // write's own rollback (a thrown error) is handled below by the caller's order of
                // events: an error leaves through `throw`, after this flag is set.
                if schemaChangedInTransaction { shared.schemaCacheIsUncertain.withLock { $0 = true } }
            }
        }
        for (index, statement) in statements.enumerated() {
            let wasInside = db.isInsideTransaction
            var failure: (any Error)?
            do {
                let uncertain = isWriterConnection
                    && (shared.schemaCacheIsUncertain.withLock { $0 } || (schemaChangedInTransaction && leftTransaction)
                        // In an aborted `write`, GRDB answers from its cache and the step 2 backend,
                        // which dropped its cache at the rollback (K3), throws "Transaction was aborted".
                        || (kind == .write && leftTransaction))
                shared.add("  [\(index)] \(try run(statement, db, env, schemaCacheIsUncertain: uncertain))")
            } catch {
                failure = error
                shared.add("  [\(index)] ! \(fuzzRender(error, onReader: kind == .read && !isWriterConnection))")
            }
            let isInside = db.isInsideTransaction
            if wasInside && !isInside { leftTransaction = true }
            // A rollback to a savepoint undoes schema changes without leaving the transaction.
            if case .sql(let sql, _, _, _) = statement, sql.uppercased().contains("ROLLBACK") { leftTransaction = true }
            if case .sql(let sql, _, _, _) = statement, isSchemaChange(sql) {
                if wasInside || isInside {
                    schemaChangedInTransaction = true
                } else if failure == nil {
                    // Committed on its own: both backends dropped their schema cache.
                    shared.schemaCacheIsUncertain.withLock { $0 = false }
                }
            }
            if let failure, !statement.isCaught { throw failure }
        }
        // A `write` that reaches its end with its transaction intact commits its schema changes.
        if kind == .write && !leftTransaction && db.isInsideTransaction && schemaChangedInTransaction {
            // The COMMIT can still fail (deferred foreign keys); stay uncertain in that rare case.
            if (try? Int.fetchOne(db, sql: "SELECT count(*) FROM pragma_foreign_key_check")) == 0 {
                schemaChangedInTransaction = false
                shared.schemaCacheIsUncertain.withLock { $0 = false }
            }
        }
    }

    private static func run(_ statement: FuzzStatement, _ db: Database, _ env: FuzzEnv, schemaCacheIsUncertain: Bool) throws -> String {
        switch statement {
        case .sql(let sql, let arguments, let mode, _):
            return try run(sql, arguments.statementArguments, mode, db)
        case .record(let op, _):
            return try run(op, db)
        case .after(let id, let kind):
            db.afterNextTransaction(
                onCommit: { db in callback("commit", id, kind, db, env) },
                onRollback: { db in callback("rollback", id, kind, db, env) }
            )
            return "registered"
        case .probe:
            return "changes=\(db.changesCount) lastInsertedRowID=\(db.lastInsertedRowID) inTransaction=\(db.isInsideTransaction)"
        case .tableExists(let name):
            if schemaCacheIsUncertain {
                _ = try? db.tableExists(name)
                return "tableExists not compared (K3)"
            }
            let exists: Bool
            do { exists = try db.tableExists(name) } catch var error as DatabaseError {
                // The failing statement is each backend's own schema query.
                error.sql = nil
                throw error
            }
            return "tableExists(\(name)) = \(exists)"
        case .checkpoint(let mode):
            // Busy or not depends on whether a reader (an observation's fetch) is in flight.
            // Locked or not, inside an open transaction, depends on whether it has read yet: a
            // `tableExists` that GRDB answers from its schema cache is a query on the step 2
            // backend when its cache is empty (seeds 114468, 116800).
            do { try db.checkpoint([.passive, .full, .restart, .truncate][mode]) }
            catch let error as DatabaseError where error.resultCode == SQLITE_BUSY || error.resultCode == SQLITE_LOCKED {}
            return "checkpointed, or busy, or locked"
        case .setTracking(let on):
            env.tracking.withLock { $0 = on }
            return "ok"
        case .setFailMode(let mode):
            env.failMode.withLock { $0 = mode }
            return "ok"
        case .abort:
            throw FuzzAbort()
        }
    }

    private static func callback(_ what: String, _ id: Int, _ kind: Int, _ db: Database, _ env: FuzzEnv) {
        func log(_ line: String) { env.callbackLog.withLock { $0.append(line) } }
        log("\(what) #\(id)")
        if kind == 2 || kind == 3 {
            db.afterNextTransaction(
                onCommit: { _ in env.callbackLog.withLock { $0.append("nested commit #\(id)") } },
                onRollback: { _ in env.callbackLog.withLock { $0.append("nested rollback #\(id)") } }
            )
        }
        if kind == 1 || kind == 3 {
            do {
                try db.execute(sql: "INSERT OR REPLACE INTO keyValue (key, value) VALUES (?, ?)", arguments: ["cb\(id % 4)", id])
                log("#\(id) wrote")
            } catch {
                log("#\(id) write ! \(fuzzRender(error))")
            }
        }
        if kind == 4 {
            do {
                log("#\(id) read \(try Int.fetchOne(db, sql: "SELECT count(*) FROM keyValue") ?? -1), inTransaction=\(db.isInsideTransaction)")
            } catch {
                log("#\(id) read ! \(fuzzRender(error))")
            }
        }
    }

    // MARK: SQL

    private static func render(_ row: Row) -> String {
        (0..<row.count).map { fuzzRender(row.databaseValue(at: $0)) }.joined(separator: " | ")
    }

    private static func typed(_ row: Row, _ column: Int, _ type: FuzzType) -> String {
        func show<T: DatabaseValueConvertible>(_ value: T?) -> String { value.map { show($0) } ?? "nil" }
        func show<T: DatabaseValueConvertible>(_ value: T) -> String {
            if let date = value as? Date { return "Date(\(String(date.timeIntervalSince1970.bitPattern, radix: 16)))" }
            return fuzzRender(value.databaseValue)
        }
        do {
            switch type {
            case .int: return "Int=" + show(try row.decodeIfPresent(Int.self, at: column))
            case .int64: return "Int64=" + show(try row.decodeIfPresent(Int64.self, at: column))
            case .double: return "Double=" + show(try row.decodeIfPresent(Double.self, at: column))
            case .bool: return "Bool=" + show(try row.decodeIfPresent(Bool.self, at: column))
            case .string: return "String=" + show(try row.decodeIfPresent(String.self, at: column))
            case .data: return "Data=" + show(try row.decodeIfPresent(Data.self, at: column))
            case .date: return "Date=" + show(try row.decodeIfPresent(Date.self, at: column))
            case .uuid: return "UUID=" + show(try row.decodeIfPresent(UUID.self, at: column))
            }
        } catch {
            return "\(type)!\((error as? DatabaseError)?.extendedResultCode ?? -1)"
        }
    }

    private static func fetchTyped<T: DatabaseValueConvertible & StatementColumnDecodable & Hashable>(
        _: T.Type, _ sql: String, _ arguments: StatementArguments, how: Int, cached: Bool, _ db: Database
    ) throws -> String {
        func show(_ value: T) -> String {
            if let date = value as? Date { return "Date(\(String(date.timeIntervalSince1970.bitPattern, radix: 16)))" }
            return fuzzRender(value.databaseValue)
        }
        switch how {
        case 0:
            let value = cached ? try T.fetchOne(db.cachedStatement(sql: sql), arguments: arguments) : try T.fetchOne(db, sql: sql, arguments: arguments)
            return "\(T.self).fetchOne = \(value.map(show) ?? "nil")"
        case 1:
            let values = cached ? try T.fetchAll(db.cachedStatement(sql: sql), arguments: arguments) : try T.fetchAll(db, sql: sql, arguments: arguments)
            return "\(T.self).fetchAll = [\(values.map(show).joined(separator: ", "))]"
        default:
            let values = try T.fetchSet(db, sql: sql, arguments: arguments)
            return "\(T.self).fetchSet = [\(values.map(show).sorted().joined(separator: ", "))]"
        }
    }

    private static func run(_ sql: String, _ arguments: StatementArguments, _ mode: FuzzMode, _ db: Database) throws -> String {
        switch mode {
        case .execute:
            try db.execute(sql: sql, arguments: arguments)
            return "executed, changes=\(db.changesCount)"
        case .cachedExecute:
            try db.cachedStatement(sql: sql).execute(arguments: arguments)
            return "executed (cached), changes=\(db.changesCount)"
        case .makeExecute:
            let statement = try db.makeStatement(sql: sql)
            try statement.execute(arguments: arguments)
            return "executed (made), readonly=\(statement.isReadonly) sql=\(String(reflecting: String(statement.sql.prefix(40))))"
        case .allRows(let cached):
            let rows = cached ? try Row.fetchAll(db.cachedStatement(sql: sql), arguments: arguments) : try Row.fetchAll(db, sql: sql, arguments: arguments)
            return "\(rows.count) rows \(rows.first?.columnNames ?? [])" + rows.map { "\n      " + render($0) }.joined()
        case .oneRow:
            guard let row = try Row.fetchOne(db, sql: sql, arguments: arguments) else { return "no row" }
            return "row \(row.columnNames): \(render(row))"
        case .cursor(let cached, let breakAfter):
            let cursor = cached ? try Row.fetchCursor(db.cachedStatement(sql: sql), arguments: arguments) : try Row.fetchCursor(db, sql: sql, arguments: arguments)
            var lines: [String] = []
            var count = 0
            while let row = try cursor.next() {
                if count == 0 { lines.append("columns \(row.columnNames)") }
                var line = render(row)
                if row.count > 0 { line += "  " + typed(row, count % row.count, FuzzType(rawValue: count % FuzzType.allCases.count)!) }
                if count % 3 == 2 {
                    let copy = row.copy()
                    line += "  copy: " + render(copy) + " " + typed(copy, (count + 1) % max(copy.count, 1), FuzzType(rawValue: (count + 3) % FuzzType.allCases.count)!)
                }
                lines.append(line)
                count += 1
                if let breakAfter, count > breakAfter { break }
            }
            return "cursor, \(count) rows" + lines.map { "\n      " + $0 }.joined()
        case .typed(let type, let how, let cached):
            switch type {
            case .int: return try fetchTyped(Int.self, sql, arguments, how: how, cached: cached, db)
            case .int64: return try fetchTyped(Int64.self, sql, arguments, how: how, cached: cached, db)
            case .double: return try fetchTyped(Double.self, sql, arguments, how: how, cached: cached, db)
            case .bool: return try fetchTyped(Bool.self, sql, arguments, how: how, cached: cached, db)
            case .string: return try fetchTyped(String.self, sql, arguments, how: how, cached: cached, db)
            case .data: return try fetchTyped(Data.self, sql, arguments, how: how, cached: cached, db)
            case .date: return try fetchTyped(Date.self, sql, arguments, how: how, cached: cached, db)
            case .uuid: return try fetchTyped(UUID.self, sql, arguments, how: how, cached: cached, db)
            }
        }
    }

    // MARK: Records

    private static func run(_ op: FuzzRecordOp, _ db: Database) throws -> String {
        switch op {
        case .placeInsert(var place):
            try place.insert(db)
            return "inserted place id=\(place.id.map(String.init) ?? "nil")"
        case .placeUpdate(let place):
            try place.update(db)
            return "updated place, changes=\(db.changesCount)"
        case .placeUpsert(let place):
            try place.upsert(db)
            return "upserted place, lastInsertedRowID=\(db.lastInsertedRowID)"
        case .placeSave(var place):
            try place.save(db)
            return "saved place id=\(place.id.map(String.init) ?? "nil")"
        case .placeDelete(let id):
            return "deleted place: \(try FuzzPlace.deleteOne(db, key: id))"
        case .placeFetchOne(let id):
            return "place \(id): \(try FuzzPlace.fetchOne(db, key: id)?.rendered ?? "nil")"
        case .placeFetchAll:
            let places = try FuzzPlace.fetchAll(db, sql: "SELECT \(FuzzPlace.table.projection) FROM historyPlace ORDER BY id")
            return "\(places.count) places" + places.map { "\n      " + $0.rendered }.joined()
        case .tabInsert(let tab):
            try tab.insert(db)
            return "inserted tab"
        case .tabUpdate(let tab):
            try tab.update(db)
            return "updated tab, changes=\(db.changesCount)"
        case .tabUpsert(let tab):
            try tab.upsert(db)
            return "upserted tab"
        case .tabSave(let tab):
            try tab.save(db)
            return "saved tab"
        case .tabDelete(let id):
            return "deleted tab: \(try FuzzTab.deleteOne(db, key: id))"
        case .tabFetchOne(let id):
            return "tab \(id): \(try FuzzTab.fetchOne(db, key: id)?.rendered ?? "nil")"
        case .tabFetchAll(let cached):
            let sql = "SELECT \(FuzzTab.table.projection) FROM tab ORDER BY id"
            let tabs = cached ? try FuzzTab.fetchAll(db.cachedStatement(sql: sql)) : try FuzzTab.fetchAll(db, sql: sql)
            return "\(tabs.count) tabs" + tabs.map { "\n      " + $0.rendered }.joined()
        }
    }
}

extension FuzzStatement {
    var isCaught: Bool {
        switch self {
        case .sql(_, _, _, let catching), .record(_, let catching): catching
        case .abort: false
        default: true
        }
    }

    var registersWritingCallback: Bool {
        if case .after(_, let kind) = self { return kind == 1 || kind == 3 }
        return false
    }
}

extension FuzzOp {
    var label: String {
        switch self {
        case .write: "write"
        case .writeWithoutTransaction: "writeWithoutTransaction"
        case .read: "read"
        case .bootstrapWrite: "bootstrapWrite"
        case .bootstrapRead: "bootstrapRead"
        case .observe(let id, _, _, _): "observe #\(id)"
        case .stopObserving(let id, _): "stop observing #\(id)"
        case .barrier: "barrier"
        case .releaseMemory: "releaseMemory"
        case .reopen: "reopen"
        }
    }

    var changesData: Bool {
        switch self {
        case .write, .writeWithoutTransaction, .bootstrapWrite, .observe: true
        default: false
        }
    }
}

/// A write refused on a pool reader. Which error says so depends on the reader the pool hands
/// out: one whose schema is stale cannot load the new one for a write and answers "no such
/// table" (both backends do, lane Z checked); a fresh one answers "attempt to write a readonly
/// database". The backends need not pick the same reader, so the two count as one answer.
func fuzzRender(_ error: any Error, onReader: Bool) -> String {
    if onReader, let error = error as? DatabaseError,
       error.extendedResultCode == 8 || (error.extendedResultCode == 1 && (error.message ?? "").hasPrefix("no such table")) {
        return "refused on a reader (read-only, or no such table)"
    }
    return fuzzRender(error)
}

extension FuzzOp {
    var isRead: Bool {
        switch self {
        case .read, .bootstrapRead: true
        default: false
        }
    }
}
