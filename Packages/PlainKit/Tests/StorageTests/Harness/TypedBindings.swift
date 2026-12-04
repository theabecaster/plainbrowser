import Foundation
import PlainSQLite
import SQLite3
import Synchronization
import Testing

/// Joins `PlainSQLite`'s binding tap to the statement trace (design section 8, "Gate, step 1 to
/// step 2"), by execution identity:
/// - **Connection:** only connections a recorder traces are kept (`register`); taps on any other
///   connection are dropped at once.
/// - **Statement:** each tap record names its `sqlite3_stmt` (`BindingRecord.statementID`), and
///   the trace callback receives the same pointer.
/// - **Execution:** SQLite adds a statement's VM step count to `SQLITE_STMTSTATUS_VM_STEP` only
///   when a `sqlite3_step` call returns, so the count is the same at the tap (before binding),
///   at the trace of the first step, and at any further trace inside that step (S0 holds a
///   DELETE whose triggers make SQLite trace its start twice). The next execution sees a larger
///   count, so an execution the tap never saw finds no bindings.
///
/// **Invariant: nothing resets the VM_STEP counter.** `sqlite3_reset` keeps it; only
/// `sqlite3_stmt_status(_, _, resetFlag)` with a nonzero flag clears it, and then a later execution
/// would trace at an old count and take stale bindings. Every call in Sources and Tests (and in
/// GRDB's sources, while step 1 runs on them) passes 0; `GRDBGateTests.noCodeResetsAStatementCounter`
/// fails on any other flag.
///
/// `TypedTap` adds one `BindingTap` listener, once, and keeps it; other suites in the process add
/// and remove their own. It reads each record's `sqlite3_stmt`, so every record in the process
/// must name a live statement (C8), test records included.
enum TypedTap {
    private struct Entry {
        var connection: UInt
        var steps: Int32
        var sql: String
        var values: [TypedValue]
    }

    private struct State {
        var connections: [UInt: Int] = [:]
        var entries: [UInt: Entry] = [:]
    }

    private static let state = Mutex(State())

    private static let installed: Void = {
        _ = BindingTap.addListener { record in
            guard let statement = OpaquePointer(bitPattern: record.statementID),
                  let handle = sqlite3_db_handle(statement) else { return }
            let connection = UInt(bitPattern: handle)
            guard state.withLock({ $0.connections[connection] != nil }) else { return }
            let entry = Entry(
                connection: connection, steps: sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_VM_STEP, 0),
                sql: record.sql, values: record.values.map(typed))
            state.withLock { $0.entries[record.statementID] = entry }
        }
    }()

    /// Starts keeping tap records for `connection` (a recorder attached its trace).
    static func register(connection: OpaquePointer) {
        _ = installed
        state.withLock { $0.connections[UInt(bitPattern: connection), default: 0] += 1 }
    }

    /// Stops, and forgets the connection's records, once its last recorder detached.
    static func unregister(connection: OpaquePointer) {
        let key = UInt(bitPattern: connection)
        state.withLock { state in
            let count = (state.connections[key] ?? 1) - 1
            state.connections[key] = count > 0 ? count : nil
            if count <= 0 { state.entries = state.entries.filter { $0.value.connection != key } }
        }
    }

    /// The bindings of the execution SQLite is starting on `statement`, or nil when the tap did
    /// not see that execution. Called from the trace callback.
    static func take(statement: OpaquePointer, sql: String) -> [TypedValue]? {
        let steps = sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_VM_STEP, 0)
        let key = trimmed(sql)
        return state.withLock { state in
            guard let entry = state.entries[UInt(bitPattern: statement)], entry.steps == steps,
                  trimmed(entry.sql) == key else { return nil }
            return entry.values
        }
    }

    /// `Statement.sql` is trimmed (C3); `sqlite3_sql` may not be.
    private static func trimmed(_ sql: String) -> Substring {
        let set = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ";"))
        var text = Substring(sql)
        while let first = text.unicodeScalars.first, set.contains(first) { text = text.dropFirst() }
        while let last = text.unicodeScalars.last, set.contains(last) { text = text.dropLast() }
        return text
    }

    /// Bindings of an unordered step (`ordered: false`) with every `IN (?, ?, …)` list's values
    /// sorted, as `SQLGate.sortingINLists` sorts the expanded text: their order comes from
    /// Dictionary or Set iteration.
    static func sortingINLists(_ values: [TypedValue], sql: String) -> [TypedValue] {
        let tokens = SQLLexer.tokens(sql).filter { $0.kind != .space && $0.kind != .comment }
        var values = values
        var parameter = 0
        var i = 0
        while i < tokens.count {
            if tokens[i].kind == .parameter { parameter += 1; i += 1; continue }
            guard tokens[i].kind == .identifier, tokens[i].text.uppercased() == "IN",
                  i + 1 < tokens.count, tokens[i + 1].text == "(" else { i += 1; continue }
            var j = i + 2
            var run: [Int] = []
            while j < tokens.count, tokens[j].kind == .parameter, tokens[j].text == "?" {
                run.append(parameter + run.count)
                j += 1
                if j < tokens.count, tokens[j].text == "," { j += 1 } else { break }
            }
            if j < tokens.count, tokens[j].text == ")", run.count > 1, run.last! < values.count {
                let sorted = run.map { values[$0] }.sorted { key($0) < key($1) }
                for (slot, value) in zip(run, sorted) { values[slot] = value }
                parameter += run.count
                i = j + 1
            } else {
                i += 1
            }
        }
        return values
    }

    private static func key(_ value: TypedValue) -> String {
        switch value {
        case .null: "0"
        case .integer(let v): "1\(v)"
        case .realBits(let v): "2\(v)"
        case .text(let hex): "3" + hex
        case .blob(let hex): "4" + hex
        }
    }

    static func typed(_ value: DatabaseValue) -> TypedValue {
        switch value {
        case .null: .null
        case .integer(let v): .integer(v)
        case .real(let v): .realBits(v.bitPattern)
        case .text(let v): .text(hexUTF8: Exact.hex(Array(v.utf8)))
        case .blob(let v): .blob(hex: Exact.hex(Array(v)))
        }
    }
}

/// The step 1 typed-binding goldens (`Goldens/step1-bindings/<scenario>.json`), recorded at
/// close-out X on the GRDB-backed backend: per step, every application statement the tap saw, with its
/// normalized SQL and its bindings bit for bit (REAL bits, TEXT and BLOB bytes). Step 2's backend
/// must bind exactly these; no allowlist applies. Every run compares; only
/// `PLAIN_RECORD_STEP1_BINDINGS=1` writes them (then fails, so the diff is reviewed).
struct Step1Bindings: Codable, Equatable {
    var scenario: String
    var steps: [Step]

    struct Step: Codable, Equatable {
        var call: String
        var statements: [Statement]
    }

    struct Statement: Codable, Equatable {
        /// Position among the step's captured statements (after the sort of an unordered step).
        var index: Int
        var sql: String
        var bindings: [TypedValue]
    }

    static var recording: Bool { ProcessInfo.processInfo.environment["PLAIN_RECORD_STEP1_BINDINGS"] == "1" }

    init(_ transcript: Transcript) {
        scenario = transcript.scenario
        steps = transcript.steps.map { step in
            // Application statements only: transaction statements and trigger programs are the
            // engine's, and a backend may run its own BEGIN without the tap.
            Step(call: step.call, statements: step.statements.compactMap { statement in
                guard statement.kind == .application else { return nil }
                return statement.typedArguments.map { Statement(index: statement.index, sql: statement.sql, bindings: $0) }
            })
        }
    }

    static func check(_ transcript: Transcript, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let value = Step1Bindings(transcript)
        // Every application statement with parameters must have reached the tap.
        for step in transcript.steps {
            for statement in step.statements where statement.kind == .application && !statement.parameterNames.isEmpty
                && statement.typedArguments == nil {
                Issue.record("\(transcript.scenario) / \(step.call): no tapped bindings for \(statement.sql)", sourceLocation: sourceLocation)
            }
        }
        let relative = "step1-bindings/\(transcript.scenario).json"
        let actual = try Goldens.encode(value)
        if recording {
            let url = Goldens.sourceDirectory.appending(path: "Goldens").appending(path: relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try actual.write(to: url)
            Issue.record("Recorded Goldens/\(relative): review it, then run again without PLAIN_RECORD_STEP1_BINDINGS", sourceLocation: sourceLocation)
            return
        }
        guard let data = try? Data(contentsOf: Goldens.bundled("Goldens", relative)) else {
            Issue.record("Missing golden Goldens/\(relative); record it on the step 1 tree with PLAIN_RECORD_STEP1_BINDINGS=1", sourceLocation: sourceLocation)
            return
        }
        guard try JSONDecoder().decode(Step1Bindings.self, from: data) != value else { return }
        Issue.record("Goldens/\(relative) differs:\n\(Goldens.diff(String(decoding: data, as: UTF8.self), String(decoding: actual, as: UTF8.self)))", sourceLocation: sourceLocation)
    }
}
