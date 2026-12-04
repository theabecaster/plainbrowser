import Foundation
@testable import PlainSQLite
import SQLite3
import Synchronization

// The operations a fuzzed sequence is made of, and their generator. A sequence is plain data: it
// is generated from a seed before anything runs, so both backends get exactly the same one, and a
// failing one can be shrunk and printed.

// MARK: - Arguments

struct FuzzArguments: Sendable, CustomStringConvertible {
    var positional: [FuzzValue] = []
    var named: [(name: String, value: FuzzValue)] = []

    var statementArguments: StatementArguments {
        var arguments = StatementArguments(positional.map(\.convertible))
        if !named.isEmpty { arguments += StatementArguments(named.map { ($0.name, $0.value.convertible) }) }
        return arguments
    }

    var description: String {
        let parts = positional.map(\.description) + named.map { "\($0.name): \($0.value)" }
        return "[\(parts.joined(separator: ", "))]"
    }
}

// MARK: - Statements inside one database access

/// The Swift type of a typed fetch.
enum FuzzType: Int, Sendable, CaseIterable {
    case int, int64, double, bool, string, data, date, uuid
}

/// How one SQL text is run.
enum FuzzMode: Sendable {
    /// `db.execute(sql:arguments:)`: every statement of the text.
    case execute
    /// `db.cachedStatement(sql:).execute(arguments:)`.
    case cachedExecute
    /// `db.makeStatement(sql:).execute(arguments:)`.
    case makeExecute
    /// `Row.fetchAll`: owned rows.
    case allRows(cached: Bool)
    /// `Row.fetchOne`.
    case oneRow
    /// `Row.fetchCursor`: borrowed rows, typed decoding, a copy now and then, and an early break.
    case cursor(cached: Bool, breakAfter: Int?)
    /// `T.fetchOne`, `T.fetchAll` or `T.fetchSet` (how: 0, 1, 2).
    case typed(FuzzType, how: Int, cached: Bool)
}

enum FuzzRecordOp: Sendable {
    case placeInsert(FuzzPlace), placeUpdate(FuzzPlace), placeUpsert(FuzzPlace), placeSave(FuzzPlace)
    case placeDelete(Int64), placeFetchOne(Int64), placeFetchAll
    case tabInsert(FuzzTab), tabUpdate(FuzzTab), tabUpsert(FuzzTab), tabSave(FuzzTab)
    case tabDelete(String), tabFetchOne(String), tabFetchAll(cached: Bool)
}

enum FuzzStatement: Sendable {
    /// `catching`: the body catches the error and goes on; otherwise the error leaves the body.
    case sql(String, FuzzArguments, FuzzMode, catching: Bool)
    case record(FuzzRecordOp, catching: Bool)
    /// `afterNextTransaction`. Kinds: 0 logs; 1 also writes; 2 also registers another callback;
    /// 3 writes and registers; 4 also reads.
    case after(id: Int, kind: Int)
    /// `changesCount`, `lastInsertedRowID`, `isInsideTransaction`.
    case probe
    case tableExists(String)
    case checkpoint(Int)
    case setTracking(Bool)
    case setFailMode(Int)
    /// The body throws `FuzzAbort`.
    case abort
}

// MARK: - Top-level operations

enum FuzzOp: Sendable {
    case write([FuzzStatement])
    case writeWithoutTransaction([FuzzStatement])
    case read([FuzzStatement])
    case bootstrapWrite([FuzzStatement])
    case bootstrapRead([FuzzStatement])
    /// Tables are indexes into `FuzzSchema.observable`; `spelling` changes the names' case.
    case observe(id: Int, tables: [Int], spelling: Int, removeDuplicates: Bool)
    /// How: 0 cancels the consuming task, 1 breaks out of the loop at the next value.
    case stopObserving(id: Int, how: Int)
    /// Waits until every observation has caught up, then records what each saw last.
    case barrier
    case releaseMemory
    /// Closes the database and opens it again (file databases only).
    case reopen
}

// MARK: - Records

struct FuzzPlace: RowIDRecord, Sendable {
    var id: Int64?
    var address: String
    var title: String?
    var frecency: Double
    var visitCount: Int
    var lastVisit: Date?
    var payload: Data?

    static let table = RecordTable(
        name: "historyPlace", columns: ["id", "address", "title", "frecency", "visitCount", "lastVisit", "payload"],
        primaryKey: ["id"], updateColumns: ["address", "title", "frecency", "visitCount", "lastVisit", "payload"]
    )

    init(id: Int64?, address: String, title: String?, frecency: Double, visitCount: Int, lastVisit: Date?, payload: Data?) {
        (self.id, self.address, self.title, self.frecency) = (id, address, title, frecency)
        (self.visitCount, self.lastVisit, self.payload) = (visitCount, lastVisit, payload)
    }

    init(row: Row) throws {
        id = try row.decodeIfPresent(Int64.self, at: 0)
        address = try row.decode(String.self, at: 1)
        title = try row.decodeIfPresent(String.self, at: 2)
        frecency = try row.decode(Double.self, at: 3)
        visitCount = try row.decode(Int.self, at: 4)
        lastVisit = try row.decodeIfPresent(Date.self, at: 5)
        payload = try row.decodeIfPresent(Data.self, at: 6)
    }

    func encode(into values: inout ContiguousArray<DatabaseValue>) {
        values.append(id.databaseValue)
        values.append(address.databaseValue)
        values.append(title.databaseValue)
        values.append(frecency.databaseValue)
        values.append(visitCount.databaseValue)
        values.append(lastVisit.databaseValue)
        values.append(payload.databaseValue)
    }

    mutating func didInsert(rowID: Int64) { id = rowID }

    var rendered: String {
        var values = ContiguousArray<DatabaseValue>()
        encode(into: &values)
        return values.map(fuzzRender).joined(separator: " | ")
    }
}

struct FuzzTab: StoredRecord, Sendable {
    var id: String
    var position: Int
    var isArchived: Bool
    var title: String?
    var sessionData: Data?
    var score: Double?
    var updatedAt: Date?
    var tag: UUID?

    static let table = RecordTable(
        name: "tab", columns: ["id", "position", "isArchived", "title", "sessionData", "score", "updatedAt", "tag"],
        primaryKey: ["id"], updateColumns: ["position", "isArchived", "title", "sessionData", "score", "updatedAt", "tag"]
    )

    init(id: String, position: Int, isArchived: Bool, title: String?, sessionData: Data?, score: Double?, updatedAt: Date?, tag: UUID?) {
        (self.id, self.position, self.isArchived, self.title) = (id, position, isArchived, title)
        (self.sessionData, self.score, self.updatedAt, self.tag) = (sessionData, score, updatedAt, tag)
    }

    init(row: Row) throws {
        id = try row.decode(String.self, at: 0)
        position = try row.decode(Int.self, at: 1)
        isArchived = try row.decode(Bool.self, at: 2)
        title = try row.decodeIfPresent(String.self, at: 3)
        sessionData = try row.decodeIfPresent(Data.self, at: 4)
        score = try row.decodeIfPresent(Double.self, at: 5)
        updatedAt = try row.decodeIfPresent(Date.self, at: 6)
        tag = try row.decodeIfPresent(UUID.self, at: 7)
    }

    func encode(into values: inout ContiguousArray<DatabaseValue>) {
        values.append(id.databaseValue)
        values.append(position.databaseValue)
        values.append(isArchived.databaseValue)
        values.append(title.databaseValue)
        values.append(sessionData.databaseValue)
        values.append(score.databaseValue)
        values.append(updatedAt.databaseValue)
        values.append(tag.databaseValue)
    }

    var rendered: String {
        var values = ContiguousArray<DatabaseValue>()
        encode(into: &values)
        return values.map(fuzzRender).joined(separator: " | ")
    }
}

// MARK: - SQL templates

/// What a parameter of a template takes.
enum FuzzDomain {
    case placeID, tabID, address, key, any, title, real, int, small, date, blob, bool, match, url
    /// A rowid for a table without AUTOINCREMENT: never the largest one, after which SQLite picks
    /// rowids at random.
    case rowID
}

enum FuzzParameter {
    /// `?`, or `?N` at its first use.
    case positional(FuzzDomain)
    /// `:name`, `@name` or `$name`, once per distinct name.
    case named(String, FuzzDomain)
}

struct FuzzTemplate {
    let sql: String
    let parameters: [FuzzParameter]

    init(_ sql: String, _ parameters: [FuzzParameter] = []) {
        self.sql = sql
        self.parameters = parameters
    }
}

enum FuzzTemplates {
    static let writes: [FuzzTemplate] = [
        .init("INSERT INTO historyPlace (address, title, frecency, visitCount, lastVisit, payload, anyValue) VALUES (?, ?, ?, ?, ?, ?, ?)",
              [.positional(.address), .positional(.title), .positional(.real), .positional(.small), .positional(.date), .positional(.blob), .positional(.any)]),
        .init("INSERT INTO historyPlace (address, title, visitCount) VALUES (:address, :title, 1) ON CONFLICT(address) DO UPDATE SET visitCount = visitCount + 1, title = coalesce(excluded.title, title), frecency = frecency + :boost",
              [.named("address", .address), .named("title", .title), .named("boost", .real)]),
        .init("INSERT OR REPLACE INTO historyPlace (id, address, title, anyValue) VALUES (?, ?, ?, ?)",
              [.positional(.placeID), .positional(.address), .positional(.title), .positional(.any)]),
        .init("INSERT OR IGNORE INTO historyPlace (id, address) VALUES (?1, ?2)", [.positional(.placeID), .positional(.address)]),
        .init("UPDATE historyPlace SET title = ?, frecency = ? WHERE id = ?", [.positional(.title), .positional(.real), .positional(.placeID)]),
        .init("UPDATE historyPlace SET anyValue = @value, payload = $payload WHERE id = @id OR address = :address",
              [.named("value", .any), .named("payload", .blob), .named("id", .placeID), .named("address", .address)]),
        .init("UPDATE historyPlace SET address = ?2 WHERE id = ?1", [.positional(.placeID), .positional(.address)]),
        .init("UPDATE historyPlace SET visitCount = visitCount + 1, lastVisit = :date WHERE id >= :id", [.named("date", .date), .named("id", .placeID)]),
        .init("UPDATE historyPlace SET searchOrder = id * 2 WHERE searchOrder IS NULL"),
        .init("DELETE FROM historyPlace WHERE id = ?", [.positional(.placeID)]),
        .init("DELETE FROM historyPlace WHERE address = :address", [.named("address", .address)]),
        .init("DELETE FROM historyPlace"),
        .init("INSERT INTO historyVisit (placeID, date, kind) VALUES (?, ?, ?)", [.positional(.placeID), .positional(.date), .positional(.any)]),
        .init("WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < min(?2, 20)) INSERT INTO historyVisit (placeID, date, kind) SELECT ?1, '2024-03-04 05:06:07.089', x FROM c",
              [.positional(.placeID), .positional(.small)]),
        .init("DELETE FROM historyVisit WHERE placeID = ?", [.positional(.placeID)]),
        .init("DELETE FROM historyVisit"),
        .init("INSERT INTO tab (id, position, isArchived, title, sessionData, score, updatedAt, tag) VALUES (?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET position = excluded.position, title = excluded.title, sessionData = excluded.sessionData, score = excluded.score",
              [.positional(.tabID), .positional(.small), .positional(.bool), .positional(.title), .positional(.blob), .positional(.real), .positional(.date), .positional(.any)]),
        .init("INSERT OR REPLACE INTO tab (id, position, title, tag) VALUES (:id, :position, :title, :tag)",
              [.named("id", .tabID), .named("position", .small), .named("title", .title), .named("tag", .any)]),
        .init("INSERT OR ROLLBACK INTO tab (id, position) VALUES (?, ?)", [.positional(.tabID), .positional(.small)]),
        .init("INSERT INTO tab (id, position, title) VALUES ($id, $position, $title)", [.named("id", .tabID), .named("position", .small), .named("title", .title)]),
        .init("UPDATE tab SET position = position + 1 WHERE position >= ?", [.positional(.small)]),
        .init("UPDATE tab SET title = ?, updatedAt = ? WHERE id = ?", [.positional(.title), .positional(.date), .positional(.tabID)]),
        .init("UPDATE tab SET isArchived = NOT isArchived, score = :score WHERE id = :id", [.named("score", .real), .named("id", .tabID)]),
        .init("DELETE FROM tab WHERE isArchived = ?", [.positional(.bool)]),
        .init("DELETE FROM tab WHERE id = ?", [.positional(.tabID)]),
        .init("DELETE FROM tab"),
        .init("INSERT INTO favorite (tabID, url, sortKey) VALUES (?, ?, ?)", [.positional(.tabID), .positional(.url), .positional(.real)]),
        .init("INSERT INTO favorite (id, tabID, url, sortKey) VALUES (:id, :tab, :url, :key) ON CONFLICT DO UPDATE SET sortKey = excluded.sortKey, tabID = excluded.tabID",
              [.named("id", .rowID), .named("tab", .tabID), .named("url", .url), .named("key", .real)]),
        .init("DELETE FROM favorite WHERE sortKey < ?", [.positional(.real)]),
        .init("DELETE FROM favorite"),
        .init("INSERT INTO syncOutbox (kind, key) VALUES (?, ?)", [.positional(.key), .positional(.key)]),
        .init("DELETE FROM syncOutbox WHERE revision <= (SELECT min(revision) + ? FROM syncOutbox)", [.positional(.small)]),
        .init("DELETE FROM syncOutbox"),
        .init("INSERT OR REPLACE INTO keyValue (key, value) VALUES (?, ?)", [.positional(.key), .positional(.any)]),
        .init("INSERT INTO keyValue (key, value) VALUES (:key, :value) ON CONFLICT(key) DO UPDATE SET value = excluded.value", [.named("key", .key), .named("value", .any)]),
        .init("DELETE FROM keyValue WHERE key = ?", [.positional(.key)]),
        .init("INSERT INTO historyPlace (address, title) VALUES (?, ?) RETURNING id, address", [.positional(.address), .positional(.title)]),
        .init("UPDATE tab SET position = position * 2 RETURNING id, position"),
        .init("DELETE FROM historyVisit WHERE kind IS ? RETURNING id", [.positional(.any)]),
        .init("INSERT INTO historyRanked(historyRanked) VALUES ('rebuild')"),
        .init("INSERT INTO historyRanked(historyRanked) VALUES ('optimize')"),
        .init("DELETE FROM sqlite_sequence WHERE name = 'historyVisit'"),
    ]

    static let reads: [FuzzTemplate] = [
        .init("SELECT * FROM historyPlace ORDER BY id"),
        .init("SELECT * FROM tab ORDER BY id"),
        .init("SELECT * FROM historyVisit ORDER BY id"),
        .init("SELECT * FROM favorite ORDER BY id"),
        .init("SELECT * FROM syncOutbox ORDER BY revision"),
        .init("SELECT * FROM keyValue ORDER BY key"),
        .init("SELECT * FROM sqlite_sequence ORDER BY name"),
        .init("SELECT id, address, title, frecency FROM historyPlace WHERE frecency >= ? ORDER BY frecency DESC, id LIMIT ?", [.positional(.real), .positional(.small)]),
        .init("SELECT rowid, title, address FROM historyRanked WHERE historyRanked MATCH ? ORDER BY rank, rowid LIMIT 10", [.positional(.match)]),
        .init("SELECT p.id, p.title, bm25(historyRanked) FROM historyRanked JOIN historyPlace p ON p.id = historyRanked.rowid WHERE historyRanked MATCH :query ORDER BY p.id", [.named("query", .match)]),
        .init("SELECT p.id, count(v.id), max(v.date) FROM historyPlace p LEFT JOIN historyVisit v ON v.placeID = p.id GROUP BY p.id ORDER BY p.id"),
        .init("SELECT count(*) FROM tab WHERE isArchived = ?", [.positional(.bool)]),
        .init("SELECT count(*) FROM historyVisit"),
        .init("SELECT title FROM historyPlace ORDER BY id"),
        .init("SELECT anyValue FROM historyPlace ORDER BY id"),
        .init("SELECT tag FROM tab ORDER BY id"),
        .init("SELECT value FROM keyValue ORDER BY key"),
        .init("SELECT lastVisit FROM historyPlace WHERE id = ?", [.positional(.placeID)]),
        .init("SELECT date FROM historyVisit ORDER BY id"),
        .init("SELECT frecency FROM historyPlace ORDER BY id"),
        .init("SELECT ?1, typeof(?1), quote(?1), hex(?1), length(?1)", [.positional(.any)]),
        .init("SELECT ?", [.positional(.any)]),
        .init("SELECT :value AS value, @other AS other, $third", [.named("value", .any), .named("other", .any), .named("third", .any)]),
        .init("SELECT fuzz_check(?)", [.positional(.any)]),
        .init("SELECT fuzz_tracking()"),
        .init("SELECT id FROM tab WHERE id = :id OR title = :title OR position = ?", [.named("id", .tabID), .named("title", .title), .positional(.small)]),
        .init("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'historyRanked%' ORDER BY name"),
        .init("PRAGMA foreign_keys"),
        .init("PRAGMA table_xinfo(tab)"),
        .init("PRAGMA user_version"),
        .init("SELECT x FROM scratch ORDER BY rowid"),
        .init("SELECT * FROM scratch ORDER BY rowid"),
        .init("SELECT * FROM renamed ORDER BY rowid"),
        .init("SELECT * FROM temp.note ORDER BY rowid"),
    ]

    /// Schema changes, as migrations and `HistorySearchIndex` make them.
    static let schema: [FuzzTemplate] = [
        .init("CREATE TABLE scratch (x, y DEFAULT 'd')"),
        .init("CREATE TABLE IF NOT EXISTS scratch (x, y DEFAULT 'd')"),
        .init("DROP TABLE scratch"),
        .init("DROP TABLE IF EXISTS scratch"),
        .init("ALTER TABLE scratch RENAME TO renamed"),
        .init("DROP TABLE IF EXISTS renamed"),
        .init("ALTER TABLE scratch ADD COLUMN z INTEGER DEFAULT 7"),
        .init("ALTER TABLE tab ADD COLUMN extra TEXT"),
        .init("ALTER TABLE tab ADD COLUMN extra2 INTEGER NOT NULL DEFAULT 5"),
        .init("ALTER TABLE keyValue ADD COLUMN note"),
        .init("CREATE INDEX IF NOT EXISTS historyPlace_on_frecency ON historyPlace(frecency DESC)"),
        .init("DROP INDEX IF EXISTS historyPlace_on_frecency"),
        .init("CREATE UNIQUE INDEX favorite_on_sortKey ON favorite(sortKey)"),
        .init("DROP INDEX IF EXISTS favorite_on_sortKey"),
        .init("DROP TRIGGER IF EXISTS tab_sync_au"),
        .init("CREATE TRIGGER IF NOT EXISTS tab_sync_au AFTER UPDATE ON tab WHEN fuzz_tracking() BEGIN INSERT INTO syncOutbox (kind, key) VALUES ('tab', new.id); END"),
        .init("CREATE TRIGGER IF NOT EXISTS scratch_ai AFTER INSERT ON scratch BEGIN INSERT INTO syncOutbox (kind, key) VALUES ('scratch', new.x); END"),
        .init(FuzzSchema.dropSearch),
        .init(FuzzSchema.dropSearch + FuzzSchema.search + "INSERT INTO historyRanked(historyRanked) VALUES ('rebuild');"),
        .init(FuzzSchema.search),
        .init("CREATE TEMP TABLE IF NOT EXISTS note (x)"),
        .init("DROP TABLE IF EXISTS temp.note"),
        .init("CREATE VIEW IF NOT EXISTS archived AS SELECT id FROM tab WHERE isArchived"),
        .init("DROP VIEW IF EXISTS archived"),
        .init("PRAGMA user_version = 7"),
        .init("INSERT INTO scratch (x) VALUES (?)", [.positional(.any)]),
        .init("INSERT INTO temp.note (x) VALUES (?)", [.positional(.any)]),
        .init("INSERT INTO renamed (x, y) VALUES (?, ?)", [.positional(.any), .positional(.any)]),
    ]

    /// Transaction control a body may run by hand.
    static let transactions = [
        "BEGIN", "BEGIN IMMEDIATE", "BEGIN DEFERRED TRANSACTION", "COMMIT", "END", "ROLLBACK", "SAVEPOINT one", "RELEASE one",
        "ROLLBACK TO one", "SAVEPOINT two", "RELEASE SAVEPOINT two", "ROLLBACK TRANSACTION TO SAVEPOINT two", "COMMIT TRANSACTION",
        "ROLLBACK TRANSACTION",
    ]

    static let savepoints = ["SAVEPOINT one", "RELEASE one", "ROLLBACK TO one", "SAVEPOINT two", "RELEASE SAVEPOINT two"]

    /// Statements that change how later ones behave.
    static let pragmas = ["PRAGMA defer_foreign_keys = ON", "PRAGMA foreign_keys = OFF", "PRAGMA foreign_keys = ON", "PRAGMA recursive_triggers = ON", "PRAGMA recursive_triggers = OFF"]

    static let tableNames = ["tab", "TAB", "historyPlace", "historyplace", "scratch", "Scratch", "renamed", "note", "archived", "historyRanked", "sqlite_master", "missing", "sqlite_sequence", "historyRanked_data"]
}

// MARK: - Generator

struct FuzzGenerator {
    var rng: FuzzRNG
    let kind: WriterKind
    private var nextCallback = 0
    private var nextObserver = 0
    private var liveObservers: [Int] = []

    init(seed: UInt64, kind: WriterKind) {
        rng = FuzzRNG(seed: seed)
        self.kind = kind
    }

    mutating func sequence() -> [FuzzOp] {
        var ops: [FuzzOp] = []
        // Most sequences observe from the start, as Plain's stores do.
        if rng.chance(60) { ops.append(observeOp()) }
        for _ in 0..<rng.range(6...36) { ops.append(op()) }
        ops.append(.barrier)
        return ops
    }

    private mutating func observeOp() -> FuzzOp {
        let id = nextObserver
        nextObserver += 1
        liveObservers.append(id)
        var tables = Set<Int>()
        for _ in 0..<rng.range(1...3) { tables.insert(rng.below(FuzzSchema.observable.count)) }
        return .observe(id: id, tables: tables.sorted(), spelling: rng.below(3), removeDuplicates: rng.chance(50))
    }

    private mutating func op() -> FuzzOp {
        let canObserve = liveObservers.count < 3
        let weights = [
            40, 16, 20, 3, 3,
            liveObservers.isEmpty ? 0 : 6, canObserve ? 5 : 0, liveObservers.isEmpty ? 0 : 3,
            2, kind == .pool ? 2 : 0,
        ]
        switch rng.weighted(weights) {
        case 0: return .write(body(.write))
        case 1: return .writeWithoutTransaction(body(.loose))
        case 2: return .read(body(.read))
        case 3: return .bootstrapWrite(body(.loose))
        case 4: return .bootstrapRead(body(.read))
        case 5: return .barrier
        case 6: return observeOp()
        case 7:
            let id = liveObservers.remove(at: rng.below(liveObservers.count))
            return .stopObserving(id: id, how: rng.below(2))
        case 8: return .releaseMemory
        default: return .reopen
        }
    }

    private enum BodyKind { case write, loose, read }

    /// The body being generated is a `write` or a read: its statements run inside a transaction.
    private var inTransactionBody = true

    private mutating func body(_ kind: BodyKind) -> [FuzzStatement] {
        inTransactionBody = kind != .loose
        var statements = (0..<rng.range(1...6)).map { _ in
            switch kind {
            case .read: readStatement()
            case .write: writeStatement(inTransaction: true)
            case .loose: writeStatement(inTransaction: false)
            }
        }
        // KNOWN (Z1): a statement whose failure rolls the transaction back (RAISE(ROLLBACK),
        // OR ROLLBACK, or any failure in autocommit mode) delivers pending
        // `afterNextTransaction` callbacks as a rollback on the step 2 backend; GRDB keeps them
        // for the next transaction. The default run keeps callbacks inside transactions that end
        // by COMMIT or by ROLLBACK statements only.
        if !FuzzConfig.strict && statements.contains(where: { if case .after = $0 { true } else { false } }) {
            statements.removeAll { statement in
                guard case .sql(let sql, let arguments, _, _) = statement else { return false }
                if FuzzTemplates.transactions.contains(sql) && !FuzzTemplates.savepoints.contains(sql) { return true }
                if sql.contains("OR ROLLBACK") { return true }
                // KNOWN (Z2): a COMMIT that fails (a deferred foreign key) with two writing
                // callbacks pending: GRDB reports the first callback's own write to the second
                // as its commit; the step 2 backend reports the rollback to both (seed 121156).
                if sql.contains("defer_foreign_keys") { return true }
                return sql.contains("INTO keyValue") && arguments.positional.contains { value in
                    if case .text(let key) = value { return ["rollback", "abort", "fail"].contains(key) }
                    return false
                }
            }
        }
        return statements
    }

    private mutating func readStatement() -> FuzzStatement {
        switch rng.weighted([82, 4, 4, 4, 6]) {
        case 0: return sqlStatement(rng.pick(FuzzTemplates.reads), catching: rng.chance(70))
        case 1: return .probe
        case 2: return .tableExists(rng.pick(FuzzTemplates.tableNames))
        case 3: return .record(rng.chance(50) ? .placeFetchAll : .tabFetchAll(cached: rng.chance(50)), catching: rng.chance(70))
        default: return sqlStatement(rng.pick(FuzzTemplates.writes), catching: rng.chance(70)) // refused: read-only
        }
    }

    private mutating func writeStatement(inTransaction: Bool) -> FuzzStatement {
        let catching = rng.chance(75)
        let weights = [
            46, 8, 12, inTransaction || FuzzConfig.strict ? 6 : 0, 4, 3,
            inTransaction ? 5 : 12, 1, 1, inTransaction ? 3 : 1,
            inTransaction ? 3 : 10, 12, inTransaction ? 0 : 2, 2, 3,
        ]
        switch rng.weighted(weights) {
        case 0: return sqlStatement(rng.pick(FuzzTemplates.writes), catching: catching)
        case 1: return multiStatement(catching: catching)
        case 2:
            // KNOWN (Z3): records run on cached statements.
            if !FuzzConfig.strict && !inTransaction { return sqlStatement(rng.pick(FuzzTemplates.writes), catching: catching) }
            return .record(recordOp(), catching: catching)
        case 3:
            nextCallback += 1
            // KNOWN (Z1): a callback registered from a callback outlives its transaction.
            return .after(id: nextCallback, kind: rng.weighted(FuzzConfig.strict ? [40, 25, 15, 10, 10] : [50, 35, 0, 0, 15]))
        case 4: return .probe
        case 5: return .tableExists(rng.pick(FuzzTemplates.tableNames))
        case 6: return sqlStatement(rng.pick(FuzzTemplates.schema), catching: catching)
        case 7: return .setTracking(rng.chance(50))
        case 8: return .setFailMode(rng.below(3))
        case 9: return .abort
        case 10:
            // Inside `write`, savepoints only: after a COMMIT or ROLLBACK by hand there, GRDB 7.12
            // (the oracle) keeps failing later accesses with "Transaction was aborted".
            let sql = inTransaction ? rng.pick(FuzzTemplates.savepoints) : rng.pick(FuzzTemplates.transactions)
            return .sql(sql, FuzzArguments(), rng.chance(80) || !FuzzConfig.strict ? .execute : .cachedExecute, catching: catching)
        case 11: return sqlStatement(rng.pick(FuzzTemplates.reads), catching: catching)
        case 12: return .checkpoint(rng.below(4))
        case 13:
            // `defer_foreign_keys` only inside `write`: SQLite resets it at the next COMMIT or
            // ROLLBACK, and outside a transaction "the next" depends on each backend's own SQL.
            // KNOWN (Z6): after `PRAGMA foreign_keys = OFF` took effect inside an aborted `write`,
            // the step 2 backend can go on enforcing foreign keys. Not generated unless strict.
            let all = FuzzConfig.strict ? FuzzTemplates.pragmas : FuzzTemplates.pragmas.filter { !$0.contains(" foreign_keys") }
            let sql = rng.pick(inTransaction ? all : Array(all.dropFirst()))
            return .sql(sql, FuzzArguments(), .execute, catching: catching)
        default:
            // The guard trigger: RAISE(ROLLBACK), RAISE(ABORT) or RAISE(FAIL) from inside a statement.
            var arguments = FuzzArguments()
            arguments.positional = [.text(rng.pick(["rollback", "abort", "fail"])), FuzzValues.any(&rng)]
            return .sql("INSERT OR REPLACE INTO keyValue (key, value) VALUES (?, ?)", arguments, .execute, catching: catching)
        }
    }

    private mutating func value(_ domain: FuzzDomain) -> FuzzValue {
        switch domain {
        case .placeID: return rng.chance(92) ? .int(Int64(rng.range(1...9))) : FuzzValues.any(&rng)
        case .rowID: return rng.chance(90) ? .int(Int64(rng.range(1...9))) : .null
        case .tabID: return rng.chance(92) ? .text("t\(rng.below(7))") : FuzzValues.any(&rng)
        case .address: return rng.chance(88) ? .text("https://example.com/p\(rng.below(12))") : .text(rng.pick(FuzzValues.texts))
        case .key: return rng.chance(85) ? .text("k\(rng.below(6))") : FuzzValues.any(&rng)
        case .any: return FuzzValues.any(&rng)
        case .title: return FuzzValues.title(&rng)
        case .real: return rng.chance(85) ? .real(rng.pick(FuzzValues.reals).bitPattern) : FuzzValues.any(&rng)
        case .int: return rng.chance(85) ? .int(rng.pick(FuzzValues.integers)) : FuzzValues.any(&rng)
        case .small: return rng.chance(92) ? .int(Int64(rng.below(12))) : FuzzValues.any(&rng)
        case .date: return rng.chance(80) ? .date(rng.pick(FuzzValues.dates)) : FuzzValues.any(&rng)
        case .blob: return rng.chance(80) ? .blob(rng.chance(85) ? rng.pick(FuzzValues.blobs) : rng.bytes(rng.below(300))) : FuzzValues.any(&rng)
        case .bool: return rng.chance(90) ? .bool(rng.chance(50)) : FuzzValues.any(&rng)
        case .match: return .text(rng.chance(90) ? rng.pick(FuzzValues.matches) : rng.pick(FuzzValues.texts))
        case .url: return rng.chance(85) ? .url(rng.pick(FuzzValues.urls)) : .text(rng.pick(FuzzValues.texts))
        }
    }

    /// Arguments that fit the template's parameters; now and then one too few, one too many, or a
    /// name missing.
    private mutating func arguments(_ template: FuzzTemplate) -> FuzzArguments {
        var arguments = FuzzArguments()
        for parameter in template.parameters {
            switch parameter {
            case .positional(let domain):
                arguments.positional.append(value(domain))
            case .named(let name, let domain):
                // A named parameter without a named value takes the next positional one.
                if rng.chance(80) { arguments.named.append((name, value(domain))) } else { arguments.positional.append(value(domain)) }
            }
        }
        switch rng.below(100) {
        case 0..<2: if !arguments.positional.isEmpty { arguments.positional.removeLast() }
        case 2..<4: arguments.positional.append(FuzzValues.any(&rng))
        case 4..<6: if !arguments.named.isEmpty { arguments.named.removeLast() }
        case 6..<7: arguments.named.append(("unused", FuzzValues.any(&rng)))
        default: break
        }
        return arguments
    }

    private mutating func mode(isMulti: Bool = false) -> FuzzMode {
        if isMulti { return rng.chance(92) ? .execute : .makeExecute }
        switch rng.weighted([30, 14, 5, 16, 5, 18, 12]) {
        case 0: return .execute
        case 1: return .cachedExecute
        case 2: return .makeExecute
        case 3: return .allRows(cached: rng.chance(50))
        case 4: return .oneRow
        case 5: return .cursor(cached: rng.chance(50), breakAfter: rng.chance(40) ? rng.below(3) : nil)
        default: return .typed(rng.pick(FuzzType.allCases), how: rng.below(3), cached: rng.chance(50))
        }
    }

    private mutating func sqlStatement(_ template: FuzzTemplate, catching: Bool) -> FuzzStatement {
        let isMulti = template.sql.contains(";")
        var sql = template.sql
        if !isMulti {
            // Spellings a call site may use around one statement.
            switch rng.below(20) {
            case 0: sql += ";"
            case 1: sql = "  " + sql + " ;\n"
            case 2: sql += " -- trailing comment"
            case 3: sql = "/* leading */ " + sql
            default: break
            }
        }
        var mode = mode(isMulti: isMulti)
        // GRDB 7.12 (the oracle) misses the change of a writing statement that is not stepped to
        // its end outside a transaction (`UPDATE … RETURNING` read with `fetchOne`): its
        // observations never hear of it. The step 2 backend notifies. Strict mode keeps the case.
        if !FuzzConfig.strict && sql.contains("RETURNING") {
            switch mode {
            case .oneRow: mode = .allRows(cached: false)
            case .cursor(let cached, _): mode = .cursor(cached: cached, breakAfter: nil)
            case .typed: mode = .allRows(cached: false) // a decoding error stops the statement midway too
            default: break
            }
        }
        // KNOWN (Z4): `Row.fetchAll` on a cached `SELECT *` reads its column names before the first
        // step, so after a schema change it returns the old columns once.
        if !FuzzConfig.strict, case .allRows(cached: true) = mode, sql.contains("SELECT *") { mode = .allRows(cached: false) }
        // KNOWN (Z5): a cached statement that no longer compiles fails when it is stepped, after
        // its arguments are checked; GRDB dropped it from its cache and fails when it is prepared.
        let changesSchema = ["CREATE ", "DROP ", "ALTER "].contains { sql.contains($0) }
        // KNOWN (Z3): a cached statement that SQLite prepares again (after a schema change), run
        // outside a transaction, has its commit taken for a rollback by the step 2 backend. The
        // default run uses no cached statement outside `write`.
        if !FuzzConfig.strict && (!inTransactionBody || changesSchema) {
            switch mode {
            case .cachedExecute: mode = .execute
            case .allRows: mode = .allRows(cached: false)
            case .cursor(_, let breakAfter): mode = .cursor(cached: false, breakAfter: breakAfter)
            case .typed(let type, let how, _): mode = .typed(type, how: how, cached: false)
            default: break
            }
        }
        return .sql(sql, arguments(template), mode, catching: catching)
    }

    /// Several statements in one text, sharing one argument list.
    private mutating func multiStatement(catching: Bool) -> FuzzStatement {
        var texts: [String] = []
        var all = FuzzArguments()
        for _ in 0..<rng.range(2...4) {
            let template = rng.chance(85) ? rng.pick(FuzzTemplates.writes) : rng.pick(FuzzTemplates.reads)
            let arguments = arguments(template)
            texts.append(template.sql)
            all.positional += arguments.positional
            for entry in arguments.named where !all.named.contains(where: { $0.name == entry.name }) { all.named.append(entry) }
        }
        let separator = rng.pick([";", ";\n", "; -- next\n", " ;  "])
        let tail = rng.pick(["", ";", ";\n  ", "; -- done", ";;"])
        return .sql(texts.joined(separator: separator) + tail, all, mode(isMulti: true), catching: catching)
    }

    private mutating func place() -> FuzzPlace {
        FuzzPlace(
            id: rng.chance(50) ? nil : Int64(rng.range(1...9)),
            address: rng.chance(88) ? "https://example.com/p\(rng.below(12))" : rng.pick(FuzzValues.texts),
            title: rng.chance(20) ? nil : rng.pick(FuzzValues.texts),
            frecency: rng.pick(FuzzValues.reals),
            visitCount: Int(truncatingIfNeeded: rng.pick(FuzzValues.integers)),
            lastVisit: rng.chance(30) ? nil : Date(timeIntervalSince1970: rng.pick(FuzzValues.dates)),
            payload: rng.chance(40) ? nil : rng.pick(FuzzValues.blobs)
        )
    }

    private mutating func tab() -> FuzzTab {
        FuzzTab(
            id: rng.chance(92) ? "t\(rng.below(7))" : rng.pick(FuzzValues.texts),
            position: rng.below(12),
            isArchived: rng.chance(30),
            title: rng.chance(20) ? nil : rng.pick(FuzzValues.texts),
            sessionData: rng.chance(40) ? nil : rng.pick(FuzzValues.blobs),
            score: rng.chance(30) ? nil : rng.pick(FuzzValues.reals),
            updatedAt: rng.chance(30) ? nil : Date(timeIntervalSince1970: rng.pick(FuzzValues.dates)),
            tag: rng.chance(50) ? nil : rng.pick(FuzzValues.uuids)
        )
    }

    private mutating func recordOp() -> FuzzRecordOp {
        switch rng.below(14) {
        case 0: .placeInsert(place())
        case 1: .placeUpdate(place())
        case 2: .placeUpsert(place())
        case 3: .placeSave(place())
        case 4: .placeDelete(Int64(rng.range(1...9)))
        case 5: .placeFetchOne(Int64(rng.range(1...9)))
        case 6: .placeFetchAll
        case 7: .tabInsert(tab())
        case 8: .tabUpdate(tab())
        case 9: .tabUpsert(tab())
        case 10: .tabSave(tab())
        case 11: .tabDelete("t\(rng.below(7))")
        case 12: .tabFetchOne("t\(rng.below(7))")
        default: .tabFetchAll(cached: rng.chance(50))
        }
    }
}

// MARK: - Printing a sequence

extension FuzzOp: CustomStringConvertible {
    var description: String {
        func block(_ name: String, _ statements: [FuzzStatement]) -> String {
            "\(name) {\n" + statements.map { "    \($0)\n" }.joined() + "}"
        }
        switch self {
        case .write(let statements): return block("write", statements)
        case .writeWithoutTransaction(let statements): return block("writeWithoutTransaction", statements)
        case .read(let statements): return block("read", statements)
        case .bootstrapWrite(let statements): return block("bootstrapWrite", statements)
        case .bootstrapRead(let statements): return block("bootstrapRead", statements)
        case .observe(let id, let tables, let spelling, let removeDuplicates):
            return "observe #\(id) tracking \(FuzzRunner.spell(tables, spelling).sorted()) removeDuplicates: \(removeDuplicates)"
        case .stopObserving(let id, let how): return "stop observing #\(id) (\(how == 0 ? "cancel" : "break"))"
        case .barrier: return "barrier"
        case .releaseMemory: return "releaseMemory"
        case .reopen: return "close, open again"
        }
    }
}

extension FuzzStatement: CustomStringConvertible {
    var description: String {
        switch self {
        case .sql(let sql, let arguments, let mode, let catching):
            return "\(catching ? "try? " : "try ")\(mode)(\(String(reflecting: sql)), \(arguments))"
        case .record(let op, let catching): return "\(catching ? "try? " : "try ")record \(op)"
        case .after(let id, let kind): return "afterNextTransaction #\(id) kind \(kind)"
        case .probe: return "probe"
        case .tableExists(let name): return "tableExists(\(name))"
        case .checkpoint(let mode): return "checkpoint(\(mode))"
        case .setTracking(let on): return "fuzz_tracking = \(on)"
        case .setFailMode(let mode): return "fuzz_check mode = \(mode)"
        case .abort: return "throw FuzzAbort()"
        }
    }
}
