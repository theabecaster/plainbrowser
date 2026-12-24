import Foundation
import PlainSQLite
@testable import Storage
import Synchronization
import Testing

/// Collects every statement the writer's connection starts, minus the housekeeping filter
/// (docs/research/own-sqlite-design.md, section 8). Muted while the harness dumps tables.
final class SQLRecorder: Sendable {
    private let statements = Mutex<[RawStatement]>([])
    private let muted = Mutex(false)
    private let token: Mutex<Unmanaged<HarnessBackend.TraceBox>?> = Mutex(nil)
    /// Runs its argument on the recorded connection, where nothing else uses it.
    private let onConnection: @Sendable ((OpaquePointer) -> Void) throws -> Void

    convenience init(writer: any DatabaseWriter) throws {
        try self.init { body in try writer.bootstrapWrite { db in body(db.sqliteConnection) } }
    }

    /// Records the connection `onConnection` hands over, on the queue where nothing else uses it.
    init(onConnection: @escaping @Sendable ((OpaquePointer) -> Void) throws -> Void) throws {
        self.onConnection = onConnection
        let handler: @Sendable (RawStatement) -> Void = { [weak self] statement in
            guard let self, !self.muted.withLock({ $0 }), !Self.isHousekeeping(statement) else { return }
            self.statements.withLock { $0.append(statement) }
        }
        try onConnection { connection in
            let box = HarnessBackend.attachTrace(connection: connection, handler)
            token.withLock { $0 = box }
        }
    }

    func detach() throws {
        guard let box = token.withLock({ value -> Unmanaged<HarnessBackend.TraceBox>? in
            defer { value = nil }
            return value
        }) else { return }
        try onConnection { connection in HarnessBackend.detachTrace(connection: connection) }
        box.release()
    }

    func take() -> [RawStatement] {
        statements.withLock { value in
            defer { value = [] }
            return value
        }
    }

    func whileMuted<T>(_ body: () throws -> T) rethrows -> T {
        muted.withLock { $0 = true }
        defer { muted.withLock { $0 = false } }
        return try body()
    }

    /// GRDB's read-only WAL check (`Database.swift`, `grdb_issue_102`), exactly.
    private static let grdbIssue102 = try! NSRegularExpression(
        pattern: "^(CREATE TABLE grdb_issue_102 \\(id INTEGER PRIMARY KEY\\)|DROP TABLE grdb_issue_102);?$")

    private static let introspection = try! NSRegularExpression(
        pattern: "^PRAGMA (main\\.)?(table_xinfo|table_info|table_list|index_list|index_info|index_xinfo|foreign_key_list)\\(")

    /// GRDB's schema introspection and pool setup, and SQLite's own nested statements (FTS5
    /// shadow-table traffic): dropped before comparing, because the new layer reads the schema its
    /// own way and FTS5's caches depend on connection history, not on Plain's SQL.
    static func isHousekeeping(_ statement: RawStatement) -> Bool {
        if SQLGate.isEngineInternal(statement.sql, nested: statement.nested) { return true }
        guard !statement.nested else { return false }
        let text = statement.sql.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("PRAGMA database_list") || text.hasPrefix("PRAGMA schema_version")
            || text.hasPrefix("PRAGMA main.schema_version") {
            return true
        }
        if text.hasPrefix("SELECT type, name, tbl_name, sql FROM sqlite_master")
            || text.hasPrefix("SELECT type, name FROM sqlite_master") {
            return true
        }
        if grdbIssue102.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil { return true }
        return introspection.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    /// Turns captured statements into the golden form: decoded arguments, then the normalizer.
    /// `typed: true` keeps each statement's tapped bindings (raw, not yet normalized) in
    /// `typedArguments`, so they follow their statement through the sort of an unordered step.
    static func captured(
        _ raw: [RawStatement], normalizer: Normalizer, ordered: Bool, typed: Bool = false,
        sourceLocation: SourceLocation = #_sourceLocation
    ) -> [CapturedStatement] {
        var list = raw.map { raw in
            var statement = raw
            if !ordered { statement.expanded = SQLGate.sortingINLists(statement.expanded) }
            var arguments: [CapturedValue] = []
            if !statement.expanded.isEmpty {
                do {
                    arguments = try SQLLexer.arguments(sql: statement.sql, expanded: statement.expanded)
                } catch {
                    Issue.record("argument decoding: \(error)", sourceLocation: sourceLocation)
                }
            }
            return CapturedStatement(
                index: 0, kind: SQLGate.kind(of: statement.sql, nested: statement.nested), sql: normalizer.sql(statement.sql), expanded: normalizer.sql(statement.expanded),
                parameterNames: statement.parameterNames, readonly: statement.readonly,
                decodedArguments: arguments.map(normalizer.value), typedArguments: typed ? raw.typed.map { ordered ? $0 : TypedTap.sortingINLists($0, sql: raw.sql) } : nil)
        }
        if !ordered { list = SQLGate.sortingIndependentRuns(list) }
        for index in list.indices { list[index].index = index }
        return list
    }
}

/// Every table's rows, exact, for transcripts and fixtures. FTS tables and their shadow tables
/// are left out: integrity checks and MATCH results cover them.
enum TableDumper {
    static func tables(_ db: Database) throws -> [String] {
        let rows = try HarnessBackend.rawRows(db, sql: "SELECT name, sql FROM sqlite_master WHERE type = 'table' ORDER BY name").rows
        var names: [String] = []
        var virtual: [String] = []
        for row in rows {
            guard case .text(let nameBytes) = row[0] else { continue }
            let name = String(decoding: nameBytes, as: UTF8.self)
            var sql = ""
            if case .text(let bytes) = row[1] { sql = String(decoding: bytes, as: UTF8.self) }
            if sql.uppercased().hasPrefix("CREATE VIRTUAL TABLE") { virtual.append(name) } else { names.append(name) }
        }
        let shadows = ["_data", "_idx", "_docsize", "_config", "_content"]
        return names.filter { name in
            !name.hasPrefix("sqlite_") && !virtual.contains { v in shadows.contains { name == v + $0 } }
        }
    }

    /// Raw (unnormalized, unsorted) cells per table.
    static func dump(_ db: Database) throws -> [String: TableDump] {
        var dumps: [String: TableDump] = [:]
        for table in try tables(db) {
            let (columns, rows) = try HarnessBackend.rawRows(db, sql: "SELECT * FROM \"\(table)\"")
            dumps[table] = TableDump(columns: columns, rows: rows.map { $0.map(canonicalCell) })
        }
        return dumps
    }

    /// `Exact.cell`, with JSON text in canonical form (it compares semantically).
    static func canonicalCell(_ cell: RawCell) -> String {
        if case .text(let bytes) = cell, bytes.first == UInt8(ascii: "{") || bytes.first == UInt8(ascii: "["),
           let text = String(validating: bytes, as: UTF8.self) {
            return Exact.cell(.text(Array(Normalizer.canonicalJSON(text).utf8)))
        }
        return Exact.cell(cell)
    }

    static func normalized(_ dump: TableDump, _ normalizer: Normalizer) -> TableDump {
        let rows = dump.rows.map { $0.map(normalizer.cell) }
        return TableDump(columns: dump.columns, rows: rows.sorted { $0.lexicographicallyPrecedes($1) })
    }
}

/// One scenario: a fresh in-memory `AppDatabase` (or a given one) and a step per public call. It
/// captures the SQL each step runs for the query-plan gate (`QueryPlanTests`). The step-0 transcript
/// goldens these were once compared with (SQL, bindings and table dumps as GRDB ran them) are
/// retired: parity with GRDB was proven, and the behavior is covered by the feature tests.
final class ScenarioRun {
    let name: String
    let database: AppDatabase
    /// The API inputs, in one place, so the scenarios read as they were recorded.
    let inputs = ScenarioInputs()
    private let recorder: SQLRecorder
    private let started = Date()
    private var steps: [(call: String, ordered: Bool, result: JSONValue, statements: [RawStatement])] = []

    init(_ name: String, database: AppDatabase? = nil) throws {
        self.name = name
        self.database = try database ?? AppDatabase.inMemory()
        recorder = try SQLRecorder(writer: self.database.writer)
    }

    /// Runs `body` as one labeled step: its result (or error type) and its statements.
    /// `ordered: false` where the code's statement order follows Dictionary or Set iteration.
    func step<T>(_ call: String, ordered: Bool = true, _ body: () async throws -> T) async throws {
        _ = recorder.take()
        let result: JSONValue
        do {
            result = Reflect.json(try await body())
        } catch {
            result = .object(["error": .string(String(describing: type(of: error)))])
        }
        steps.append((call, ordered, result, recorder.take()))
    }

    /// The transcript, normalized, without checking it.
    func transcript() throws -> Transcript {
        try recorder.detach()
        let normalizer = Normalizer(window: started.addingTimeInterval(-2) ... Date().addingTimeInterval(2))
        var out = Transcript(scenario: name, steps: [])
        for step in steps {
            let result = normalizer.json(step.result)
            let statements = SQLRecorder.captured(step.statements, normalizer: normalizer, ordered: step.ordered)
            out.steps.append(Transcript.Step(
                call: step.call, ordered: step.ordered, result: result, statements: statements, dumps: [:]))
        }
        return out
    }

    /// Ends the scenario and hands its capture to the query-plan gate.
    func finish() throws {
        let transcript = try transcript()
        try? FileManager.default.removeItem(at: database.tabStates.directory)
        FreshCaptures.record(transcript)
    }
}

/// Fixed ids and dates for scenarios. Ids start with `00000000-0000-` so the normalizer keeps
/// them; dates sit in 2024, far from any run's clock window.
enum Fixed {
    static func id(_ n: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012X", n))!
    }

    /// 2024-03-01 00:00:00 UTC plus `seconds`.
    static func date(_ seconds: TimeInterval = 0) -> Date {
        Date(timeIntervalSince1970: 1_709_251_200 + seconds)
    }

    static func url(_ text: String) -> URL { URL(string: text)! }
}
