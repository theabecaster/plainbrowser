import Foundation

/// How captured statements compare between S0 (GRDB) and a later step (design section 8,
/// "Gate"). Application SQL, trigger markers and transaction structure are strict; the only
/// allowances are the ones in `Goldens/wrapper-allowance.json`:
/// - equivalent spellings of the same transaction statement (`BEGIN IMMEDIATE TRANSACTION` and
///   `BEGIN IMMEDIATE`), never a different kind;
/// - equivalent spellings of the read wrapper pair (`PRAGMA query_only = 1` … `= 0`). The pair
///   itself is required where S0 has it (design section 4, in-memory reads), and must bracket
///   exactly one read-only transaction.
/// Later lanes call `compare` with their own capture; `expandedMatches` is where step 1 plugs in
/// its re-expansion of typed arguments.
enum SQLGate {
    struct Allowance: Codable, Equatable {
        /// Each inner list: spellings of one transaction statement.
        var transactionEquivalents: [[String]]
        /// Two lists: spellings of the opening (`query_only` on), then of the closing.
        var readWrapper: [[String]]
        var rule: String
    }

    static func allowance() throws -> Allowance {
        try JSONDecoder().decode(Allowance.self, from: Data(contentsOf: Goldens.bundled("Goldens", "wrapper-allowance.json")))
    }

    // MARK: Classification

    static func kind(of sql: String) -> StatementKind {
        let text = sql.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if text.hasPrefix("-- TRIGGER ") { return .trigger }
        if text.hasPrefix("PRAGMA QUERY_ONLY") { return .readWrapper }
        for prefix in ["BEGIN", "COMMIT", "END", "ROLLBACK", "SAVEPOINT", "RELEASE"] where text.hasPrefix(prefix) {
            return .transaction
        }
        return .application
    }

    private static let shadow = try! NSRegularExpression(pattern: "'main'\\.'[A-Za-z0-9_]+_(config|data|idx|docsize|content)'")

    /// SQLite's own nested statements: FTS5 reading and writing its shadow tables (traced as
    /// `-- <sql>`, and its `_config` reads), never Plain's SQL.
    static func isEngineInternal(_ sql: String) -> Bool {
        if sql.hasPrefix("-- "), !sql.hasPrefix("-- TRIGGER ") { return true }
        return shadow.firstMatch(in: sql, range: NSRange(location: 0, length: (sql as NSString).length)) != nil
    }

    // MARK: Dictionary and Set order

    /// One application statement with the trigger markers it fired.
    private static func groups(_ list: [CapturedStatement]) -> [[CapturedStatement]] {
        var groups: [[CapturedStatement]] = []
        for statement in list {
            if statement.kind == .trigger, var last = groups.popLast(), last[0].kind == .application {
                last.append(statement)
                groups.append(last)
            } else {
                groups.append([statement])
            }
        }
        return groups
    }

    /// For steps whose code iterates a Dictionary or a Set: only runs of consecutive operations
    /// with the same application SQL (one statement repeated per key, each with its triggers)
    /// are sorted. Transaction statements, wrappers and every other statement keep their
    /// position, and order inside an operation is kept, so a write moved across a transaction
    /// boundary or past a different statement still fails.
    static func sortingIndependentRuns(_ list: [CapturedStatement]) -> [CapturedStatement] {
        var out: [[CapturedStatement]] = []
        var run: [[CapturedStatement]] = []
        func flush() {
            out += run.sorted { lhs, rhs in
                lhs.map { $0.sql + "\u{1}" + $0.expanded }.joined(separator: "\u{2}")
                    < rhs.map { $0.sql + "\u{1}" + $0.expanded }.joined(separator: "\u{2}")
            }
            run = []
        }
        for group in groups(list) {
            if group[0].kind == .application, let head = run.first?[0], head.sql == group[0].sql {
                run.append(group)
            } else {
                flush()
                if group[0].kind == .application { run = [group] } else { out.append(group) }
            }
        }
        flush()
        return out.flatMap { $0 }
    }

    // MARK: Comparing

    enum Token: Equatable {
        case statement(CapturedStatement)
        case transaction(String)
    }

    /// The structure the gate compares: wrappers checked for bracketing, wrappers and transaction
    /// statements as their canonical spelling, everything else as is (indexes dropped).
    static func skeleton(_ list: [CapturedStatement], _ allowance: Allowance) -> (tokens: [Token], problems: [String]) {
        var tokens: [Token] = []
        var problems: [String] = []
        var index = 0
        let opens = allowance.readWrapper[0], closes = allowance.readWrapper[1]
        while index < list.count {
            let statement = list[index]
            switch statement.kind {
            case .readWrapper:
                guard opens.contains(statement.sql) else {
                    if closes.contains(statement.sql) {
                        tokens.append(.transaction(closes[0]))
                        index += 1
                        continue
                    }
                    problems.append("statement \(statement.index): read wrapper \(statement.sql) without its opening")
                    index += 1
                    continue
                }
                // Must bracket exactly one read-only transaction.
                guard let end = list[index...].firstIndex(where: { $0.kind == .readWrapper && closes.contains($0.sql) }) else {
                    problems.append("statement \(statement.index): read wrapper never closed")
                    index += 1
                    continue
                }
                let inside = list[(index + 1) ..< end]
                let transactions = inside.filter { $0.kind == .transaction }
                if transactions.count != 2 || inside.contains(where: { $0.kind == .application && !$0.readonly }) {
                    problems.append("statement \(statement.index): read wrapper does not bracket one read-only transaction")
                }
                tokens.append(.transaction(opens[0]))
            case .transaction:
                let canonical = allowance.transactionEquivalents.first { $0.contains(statement.sql) }?.first ?? statement.sql
                tokens.append(.transaction(canonical))
            case .application, .trigger:
                var copy = statement
                copy.index = 0
                tokens.append(.statement(copy))
            }
            index += 1
        }
        return (tokens, problems)
    }

    /// Problems, empty when `candidate` passes against `golden`. `allowlist`: exact `(s0 sql,
    /// candidate sql)` pairs. `expandedMatches` decides the bindings (equality by default).
    static func compare(
        golden: [CapturedStatement], candidate: [CapturedStatement], allowance: Allowance,
        allowlist: [(String, String)] = [],
        expandedMatches: (CapturedStatement, CapturedStatement) -> Bool = { $0.expanded == $1.expanded }
    ) -> [String] {
        let a = skeleton(golden, allowance), b = skeleton(candidate, allowance)
        var problems = b.problems
        guard a.tokens.count == b.tokens.count else {
            return problems + ["\(a.tokens.count) statements in the golden, \(b.tokens.count) in the candidate"]
        }
        for (position, (x, y)) in zip(a.tokens, b.tokens).enumerated() {
            switch (x, y) {
            case (.transaction(let s), .transaction(let t)) where s == t: continue
            case (.statement(let s), .statement(let t)):
                let sameSQL = s.sql == t.sql || allowlist.contains { $0 == (s.sql, t.sql) }
                if s.kind != t.kind || !sameSQL || s.parameterNames != t.parameterNames || s.readonly != t.readonly
                    || !expandedMatches(s, t) {
                    problems.append("position \(position): \(s.sql) / \(s.expanded) became \(t.sql) / \(t.expanded)")
                }
            default:
                problems.append("position \(position): \(x) became \(y)")
            }
        }
        return problems
    }
}
