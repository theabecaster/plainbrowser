import Foundation
import SQLite3
import Testing

/// The query-plan gate (design section 8): a later step hands in the SELECTs it captured (SQL and
/// bindings), each paired with the S0 statement it replaces; every one is explained against a
/// copy of the prescribed fixture (`Fixtures/current.sqlite`, no `ANALYZE`) and must plan exactly
/// as S0 froze it in `Goldens/plans/plans.json`. Uses the C API only, so it outlives GRDB.
enum QueryPlanCheck {
    struct Plan: Codable, Equatable {
        var sql: String
        /// `detail` of each row, indented by its depth (`id` and `parent` dropped).
        var plan: [String]
    }

    struct Candidate {
        /// The S0 statement's normalized SQL (the key in `plans.json`).
        var s0SQL: String
        var sql: String
        var arguments: [Binding]
    }

    /// One bound value, exact.
    enum Binding: Equatable {
        case null, integer(Int64), real(Double), text([UInt8]), blob([UInt8])

        init(_ value: CapturedValue) {
            switch value {
            case .null: self = .null
            case .integer(let v): self = .integer(v)
            case .real(let text): self = .real(Double(text) ?? .nan)
            case .text(let v): self = .text(Array(v.utf8))
            case .blob(let hex): self = .blob(Exact.bytes(hex: hex))
            }
        }

        init(_ value: TypedValue) {
            switch value {
            case .null: self = .null
            case .integer(let v): self = .integer(v)
            case .realBits(let bits): self = .real(Double(bitPattern: bits))
            case .text(let hex): self = .text(Exact.bytes(hex: hex))
            case .blob(let hex): self = .blob(Exact.bytes(hex: hex))
            }
        }
    }

    static func isSelect(_ sql: String) -> Bool {
        let head = sql.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return head.hasPrefix("SELECT") || head.hasPrefix("WITH")
    }

    /// Pairs the application SELECTs of `candidate` with those of `golden`, step by step and in
    /// order (one transcript per scenario, the same steps). The bindings are the candidate's
    /// typed arguments when it has them, else its decoded ones.
    static func candidates(golden: Transcript, candidate: Transcript) -> (pairs: [Candidate], problems: [String]) {
        var pairs: [Candidate] = []
        var problems: [String] = []
        guard golden.steps.count == candidate.steps.count else {
            return ([], ["\(golden.scenario): \(golden.steps.count) steps in S0, \(candidate.steps.count) in the candidate"])
        }
        for (s0, new) in zip(golden.steps, candidate.steps) {
            let a = s0.statements.filter { $0.kind == .application && isSelect($0.sql) }
            let b = new.statements.filter { $0.kind == .application && isSelect($0.sql) }
            guard a.count == b.count else {
                problems.append("\(golden.scenario) / \(s0.call): \(a.count) SELECTs in S0, \(b.count) in the candidate")
                continue
            }
            for (x, y) in zip(a, b) {
                let arguments = y.typedArguments?.map(Binding.init) ?? y.decodedArguments.map(Binding.init)
                pairs.append(Candidate(s0SQL: x.sql, sql: y.sql, arguments: arguments))
            }
        }
        return (pairs, problems)
    }

    /// Plans for `statements`, explained on a fresh copy of the fixture.
    static func explain(_ statements: [(sql: String, arguments: [Binding])]) throws -> [Plan] {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-s0-plans-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appending(path: "Plain.sqlite")
        try FileManager.default.copyItem(at: Goldens.bundled("Fixtures", "current.sqlite"), to: path)
        var db: OpaquePointer?
        guard sqlite3_open_v2(path.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            throw PlanError.open
        }
        defer { sqlite3_close_v2(db) }
        return try statements.map { sql, arguments in
            Plan(sql: sql, plan: try explain(db, sql, arguments))
        }
    }

    enum PlanError: Error { case open, prepare(String), bind(String) }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func explain(_ db: OpaquePointer, _ sql: String, _ arguments: [Binding]) throws -> [String] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN " + sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw PlanError.prepare("\(sql): \(String(cString: sqlite3_errmsg(db)))")
        }
        defer { sqlite3_finalize(statement) }
        guard Int(sqlite3_bind_parameter_count(statement)) == arguments.count else {
            throw PlanError.bind("\(sql): \(sqlite3_bind_parameter_count(statement)) parameters, \(arguments.count) arguments")
        }
        for (offset, argument) in arguments.enumerated() {
            let index = Int32(offset + 1)
            switch argument {
            case .null: sqlite3_bind_null(statement, index)
            case .integer(let v): sqlite3_bind_int64(statement, index, v)
            case .real(let v): sqlite3_bind_double(statement, index, v)
            case .text(let bytes):
                _ = bytes.withUnsafeBytes {
                    sqlite3_bind_text(statement, index, $0.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(bytes.count), transient)
                }
            case .blob(let bytes):
                _ = bytes.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(bytes.count), transient) }
            }
        }
        var depth: [Int64: Int] = [0: -1]
        var lines: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let id = sqlite3_column_int64(statement, 0), parent = sqlite3_column_int64(statement, 1)
            let level = (depth[parent] ?? -1) + 1
            depth[id] = level
            lines.append(String(repeating: "  ", count: level) + String(cString: sqlite3_column_text(statement, 3)))
        }
        return lines
    }

    static func frozen() throws -> [String: [String]] {
        let plans = try JSONDecoder().decode([Plan].self, from: Data(contentsOf: Goldens.bundled("Goldens", "plans/plans.json")))
        return Dictionary(plans.map { ($0.sql, $0.plan) }, uniquingKeysWith: { a, _ in a })
    }

    /// Problems, empty when every candidate plans as S0 froze its statement.
    static func compare(_ candidates: [Candidate]) throws -> [String] {
        let frozen = try frozen()
        let plans = try explain(candidates.map { ($0.sql, $0.arguments) })
        var problems: [String] = []
        for (candidate, plan) in zip(candidates, plans) {
            guard let expected = frozen[candidate.s0SQL] else {
                problems.append("no frozen plan for \(candidate.s0SQL)")
                continue
            }
            if plan.plan != expected {
                problems.append("\(candidate.sql): plans \(plan.plan), S0 planned \(expected)")
            }
        }
        return problems
    }
}
