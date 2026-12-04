import Foundation
import PlainSQLite
import Synchronization
import Testing

/// Joins `PlainSQLite`'s binding tap to the statement trace (design section 8, "Gate, step 1 to
/// step 2"). The tap is one process-wide hook and scenarios run in parallel, so records are kept
/// per thread: a backend binds a statement and SQLite traces its first step on the same thread,
/// inside the same operation, so the trace callback takes the newest record of its own thread
/// with the same SQL. Records nobody traces (another test's connection, a statement never
/// stepped) stay behind; a thread's list is cleared when it reaches `limit`.
enum TypedTap {
    private static let pending = Mutex<[UInt: [BindingRecord]]>([:])
    private static let lastTaken = Mutex<[UInt: BindingRecord]>([:])
    private static let limit = 256

    private static let installed: Void = {
        BindingTap._bindingTap = { record in
            let thread = UInt(bitPattern: pthread_self())
            pending.withLock { pending in
                var list = pending[thread, default: []]
                if list.count >= limit { list.removeAll(keepingCapacity: true) }
                list.append(record)
                pending[thread] = list
            }
        }
    }()

    static func install() { _ = installed }

    /// The bindings of the statement SQLite is about to run on this thread, or nil.
    /// SQLite traces some executions twice (a DELETE whose triggers call a function and write an
    /// FTS5 table: S0's goldens hold both starts); the second start gets the bindings the first
    /// took, kept per thread in `lastTaken`.
    static func take(sql: String) -> [TypedValue]? {
        let thread = UInt(bitPattern: pthread_self())
        let key = trimmed(sql)
        let record: BindingRecord? = pending.withLock { pending in
            guard var list = pending[thread], let index = list.lastIndex(where: { trimmed($0.sql) == key }) else {
                return lastTaken.withLock { $0[thread] }.flatMap { trimmed($0.sql) == key ? $0 : nil }
            }
            let record = list.remove(at: index)
            pending[thread] = list.isEmpty ? nil : list
            lastTaken.withLock { $0[thread] = record }
            return record
        }
        return record?.values.map(typed)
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
