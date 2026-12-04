import Foundation
import PlainSQLite
@testable import Storage
import Synchronization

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

    static func kind(of sql: String, nested: Bool) -> StatementKind {
        if nested { return sql.hasPrefix("-- TRIGGER ") ? .trigger : .triggerStatement }
        // A top-level statement: its leading comments are part of the application's SQL, not a kind.
        let words = SQLLexer.tokens(sql).filter { $0.kind != .space && $0.kind != .comment }.prefix(2).map { $0.text.uppercased() }
        guard let first = words.first else { return .application }
        if first == "PRAGMA", words.count > 1, words[1] == "QUERY_ONLY" { return .readWrapper }
        if ["BEGIN", "COMMIT", "END", "ROLLBACK", "SAVEPOINT", "RELEASE"].contains(first) { return .transaction }
        return .application
    }

    /// The exact statements SQLite's FTS5 and ANALYZE run on their own, as SQLite 3.x spells
    /// them (`fts5_config.c`, `fts5_index.c`, `fts5_storage.c`, `analyze.c`), anchored at both
    /// ends. `T` is an identifier; nothing else varies.
    private static let engineShapes: [(nested: Bool, pattern: String)] = {
        let t = "[A-Za-z_][A-Za-z0-9_]*"
        return [
            // FTS5 reads its config when it connects: as its own top-level statement (during the
            // application's prepare) or nested.
            (false, "SELECT k, v FROM 'main'\\.'\(t)_config'"),
            (true, "-- SELECT k, v FROM 'main'\\.'\(t)_config'"),
            (true, "-- PRAGMA 'main'\\.data_version"),
            (true, "-- REPLACE INTO 'main'\\.'\(t)_(config|docsize)' VALUES\\(\\?,\\?\\)"),
            (true, "-- REPLACE INTO 'main'\\.'\(t)_data'\\(id, block\\) VALUES\\(\\?,\\?\\)"),
            (true, "-- INSERT INTO 'main'\\.'\(t)_idx'\\(segid,term,pgno\\) VALUES\\(\\?,\\?,\\?\\)"),
            (true, "-- DELETE FROM 'main'\\.'\(t)_(data|docsize|idx|content)';"),
            (true, "-- DELETE FROM 'main'\\.'\(t)_data' WHERE id>=\\? AND id<=\\?"),
            (true, "-- DELETE FROM 'main'\\.'\(t)_docsize' WHERE id=\\?"),
            (true, "-- DELETE FROM 'main'\\.'\(t)_idx' WHERE segid=\\?"),
            (true, "-- SELECT pgno FROM 'main'\\.'\(t)_idx' WHERE segid=\\? AND term<=\\? ORDER BY term DESC LIMIT 1"),
            (true, "-- CREATE TABLE 'main'\\.'\(t)_config'\\(k PRIMARY KEY, v\\) WITHOUT ROWID"),
            (true, "-- CREATE TABLE 'main'\\.'\(t)_data'\\(id INTEGER PRIMARY KEY, block BLOB\\)"),
            (true, "-- CREATE TABLE 'main'\\.'\(t)_docsize'\\(id INTEGER PRIMARY KEY, sz BLOB\\)"),
            (true, "-- CREATE TABLE 'main'\\.'\(t)_idx'\\(segid, term, pgno, PRIMARY KEY\\(segid, term\\)\\) WITHOUT ROWID"),
            (true, "-- DROP TABLE IF EXISTS 'main'\\.'\(t)_(config|data|docsize|idx|content)';"),
            // FTS5 'rebuild' scanning its external content table.
            (true, "-- SELECT T\\.'\(t)'(, T\\.'\(t)')* FROM 'main'\\.'\(t)' AS T"),
            // ANALYZE's per-table programs and the statistics reload.
            (true, "-- ANALYZE \"main\"\\.\"\(t)\""),
            (true, "-- SELECT tbl,idx,stat FROM 'main'\\.sqlite_stat1"),
        ].map { ($0.0, "^" + $0.1 + "$") }
    }()

    private static let engineExpressions = engineShapes.map { ($0.nested, try! NSRegularExpression(pattern: $0.pattern)) }

    /// SQLite's own statements, never Plain's: only the exact shapes above. A top-level
    /// statement matches only the shapes allowed at top level, so application SQL that starts
    /// with a comment, or holds such text in a literal, is never dropped.
    static func isEngineInternal(_ sql: String, nested: Bool) -> Bool {
        let range = NSRange(location: 0, length: (sql as NSString).length)
        return engineExpressions.contains { shape, expression in
            shape == nested && expression.firstMatch(in: sql, range: range) != nil
        }
    }

    // MARK: Dictionary and Set order

    /// One application statement with the trigger markers it fired.
    private static func groups(_ list: [CapturedStatement]) -> [[CapturedStatement]] {
        var groups: [[CapturedStatement]] = []
        for statement in list {
            if statement.kind == .trigger || statement.kind == .triggerStatement, var last = groups.popLast(),
               last[0].kind == .application {
                last.append(statement)
                groups.append(last)
            } else {
                groups.append([statement])
            }
        }
        return groups
    }

    /// For steps whose code iterates a Dictionary or a Set: only runs of consecutive per-key
    /// operations are sorted. An operation is a unit of application statements (each with the
    /// trigger markers it fired) whose SQL shape repeats back to back, one unit per key; the units
    /// of a run are sorted as wholes, never split. Transaction statements, wrappers and every
    /// statement outside such a run keep their position, so a write moved across a transaction
    /// boundary, or into another key's operation, still fails.
    static func sortingIndependentRuns(_ list: [CapturedStatement], longestUnit: Int = 8) -> [CapturedStatement] {
        let groups = groups(list)
        func shape(_ group: [CapturedStatement]) -> String? {
            group[0].kind == .application ? group.map(\.sql).joined(separator: "\u{1}") : nil
        }
        func key(_ unit: ArraySlice<[CapturedStatement]>) -> String {
            unit.flatMap { $0 }.map { $0.sql + "\u{1}" + $0.expanded }.joined(separator: "\u{2}")
        }
        let shapes = groups.map(shape)
        var out: [[CapturedStatement]] = []
        var i = 0
        while i < groups.count {
            var best: (period: Int, repeats: Int)?
            if shapes[i] != nil {
                for period in 1 ... longestUnit where i + 2 * period <= groups.count {
                    let unit = shapes[i ..< i + period]
                    guard unit.allSatisfy({ $0 != nil }) else { break }
                    var repeats = 1
                    while i + (repeats + 1) * period <= groups.count,
                          shapes[(i + repeats * period) ..< (i + (repeats + 1) * period)].elementsEqual(unit) {
                        repeats += 1
                    }
                    if repeats >= 2, best.map({ repeats * period > $0.repeats * $0.period }) ?? true {
                        best = (period, repeats)
                    }
                }
            }
            guard let best else {
                out.append(groups[i])
                i += 1
                continue
            }
            let units = (0 ..< best.repeats).map { r in groups[(i + r * best.period) ..< (i + (r + 1) * best.period)] }
            out += units.sorted { key($0) < key($1) }.flatMap { $0 }
            i += best.repeats * best.period
        }
        return out.flatMap { $0 }
    }

    /// For the same steps: the literals of each `IN (…)` list of plain literals, sorted in place
    /// (a delete of several ids binds them in Set order). The count, the values and every other
    /// byte are kept, so a wrong placeholder count or a wrong value still fails.
    static func sortingINLists(_ expanded: String) -> String {
        var tokens = SQLLexer.tokens(expanded)
        var i = 0
        func skipSpace(_ j: Int) -> Int {
            var j = j
            while j < tokens.count, tokens[j].kind == .space || tokens[j].kind == .comment { j += 1 }
            return j
        }
        while i < tokens.count {
            defer { i += 1 }
            guard tokens[i].kind == .identifier, tokens[i].text.uppercased() == "IN" else { continue }
            var j = skipSpace(i + 1)
            guard j < tokens.count, tokens[j].text == "(" else { continue }
            var slots: [[Int]] = []
            var ok = true
            j = skipSpace(j + 1)
            while ok {
                var slot: [Int] = []
                if j < tokens.count, tokens[j].kind == .symbol, tokens[j].text == "-" { slot.append(j); j += 1 }
                guard j < tokens.count, [.string, .blob, .number].contains(tokens[j].kind)
                    || (tokens[j].kind == .identifier && tokens[j].text.uppercased() == "NULL") else { ok = false; break }
                slot.append(j)
                slots.append(slot)
                j = skipSpace(j + 1)
                guard j < tokens.count else { ok = false; break }
                if tokens[j].text == ")" { break }
                guard tokens[j].text == "," else { ok = false; break }
                j = skipSpace(j + 1)
            }
            guard ok, slots.count > 1 else { continue }
            let texts = slots.map { $0.map { tokens[$0].text }.joined() }.sorted()
            for (slot, text) in zip(slots, texts) {
                tokens[slot[0]].text = text
                for extra in slot.dropFirst() { tokens[extra].text = "" }
            }
            i = j
        }
        return tokens.map(\.text).joined()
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
            case .application, .trigger, .triggerStatement:
                var copy = statement
                copy.index = 0
                tokens.append(.statement(copy))
            }
            index += 1
        }
        return (tokens, problems)
    }

    /// Problems, empty when `candidate` passes against `golden`. `allowlist`: exact `(s0 sql,
    /// candidate sql)` pairs. `expandedMatches` decides the bindings (`expandedMatch` by default).
    static func compare(
        golden: [CapturedStatement], candidate: [CapturedStatement], allowance: Allowance,
        allowlist: [(String, String)] = [],
        expandedMatches: (CapturedStatement, CapturedStatement) -> Bool = expandedMatch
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

    /// The bindings match: the expansions are equal, or, for an allowlisted pair (design section
    /// 8, "Gate, S0 to step 1"), equal once the allowed difference is mapped back. Neither allowed
    /// kind moves a parameter (identity mapping), so the expansions differ exactly where the SQL
    /// texts do:
    /// - projection expansion: S0's `*` or `t.*` became a column list. The texts share everything
    ///   before and after it, and the expansions must too.
    /// - `RETURNING "rowid"` removed from the end.
    static func expandedMatch(_ s0: CapturedStatement, _ candidate: CapturedStatement) -> Bool {
        if s0.expanded == candidate.expanded { return true }
        guard s0.sql != candidate.sql else { return false }
        let returning = #" RETURNING "rowid""#
        if s0.sql == candidate.sql + returning { return s0.expanded == candidate.expanded + returning }
        guard let (prefix, old, new) = projectionChange(s0.sql, candidate.sql) else { return false }
        let tail = { (expanded: String, projection: String) -> Substring? in
            expanded.hasPrefix(prefix + projection) ? expanded.dropFirst(prefix.count + projection.count) : nil
        }
        guard let a = tail(s0.expanded, old), let b = tail(candidate.expanded, new) else { return false }
        return a == b
    }

    /// Every record's table (`RecordTable`): the only column lists a projection expansion may write.
    static let recordTables: [RecordTable] = [
        ClosedTabRecord.table, DownloadEntry.table, Favicon.table, Favorite.table, HistoryPlace.table,
        HistoryVisit.table, ProfileRecord.table, ReadingListItem.table, TabRecord.table, TabWindowRecord.table,
    ]

    /// The text before the projection, and S0's and the candidate's projections, when the candidate
    /// is S0's statement with one `SELECT *` (or `SELECT alias.*`) replaced by the column list of
    /// the record whose table follows its `FROM`: `RecordTable.projection` (or
    /// `projection(alias:)`), quoted and in order. Every other byte, before and after, must be S0's.
    /// An alias may also name a record's table joined in that `FROM` (` JOIN table alias `), as
    /// the reading list's search does (`SELECT r.* FROM readingListSearch s JOIN readingListItem r`).
    static func projectionChange(_ s0: String, _ candidate: String) -> (prefix: String, old: String, new: String)? {
        var searchStart = s0.startIndex
        while let select = s0.range(of: "SELECT ", range: searchStart ..< s0.endIndex) {
            searchStart = select.upperBound
            let afterSelect = s0[select.upperBound...]
            guard let from = afterSelect.range(of: " FROM ") else { break }
            let old = String(afterSelect[..<from.lowerBound])
            let alias: String?
            if old == "*" {
                alias = nil
            } else if old.hasSuffix(".*"), let name = identifier(old.dropLast(2)) {
                alias = name
            } else {
                continue
            }
            let rest = afterSelect[from.lowerBound...]
            let fromTable = leadingIdentifier(rest.dropFirst(" FROM ".count)).flatMap { name in
                recordTables.first { $0.name == name }
            }
            // The alias of a joined record table: exactly ` JOIN <table> <alias> `, once.
            let joined = alias.flatMap { alias in
                let matches = recordTables.filter { rest.contains("JOIN \($0.name) \(alias) ") }
                return matches.count == 1 && fromTable == nil ? matches[0] : nil
            }
            guard let table = fromTable ?? joined else { continue }
            let new = alias.map(table.projection(alias:)) ?? table.projection
            let prefix = String(s0[..<select.upperBound])
            if candidate == prefix + new + rest { return (prefix, old, new) }
        }
        return nil
    }

    /// The whole text as one identifier, bare or double-quoted (no inner quotes), unquoted.
    private static func identifier(_ text: Substring) -> String? {
        var body = text
        if body.count >= 2, body.first == "\"", body.last == "\"" { body = body.dropFirst().dropLast() }
        guard !body.isEmpty, body.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) else { return nil }
        return String(body)
    }

    /// The identifier the text starts with, unquoted.
    private static func leadingIdentifier(_ text: Substring) -> String? {
        if text.first == "\"" {
            guard let close = text.dropFirst().firstIndex(of: "\"") else { return nil }
            return identifier(text[...close])
        }
        return identifier(text.prefix { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") })
    }
}

/// The scenario gate: what `ScenarioRun.finish` runs against `Goldens/transcripts/<name>.json`.
/// Calls, results and table dumps compare exactly; statements go through `SQLGate.compare` with
/// the wrapper allowance and `Goldens/sql-allowlist.json`. Later lanes run the same scenarios,
/// so their capture is checked here by the same code.
enum TranscriptGate {
    /// One reviewed SQL difference: S0's statement and the candidate's, both normalized.
    struct AllowedSQL: Codable, Equatable {
        enum Kind: String, Codable { case projectionExpansion, returningRemoved }
        var s0: String
        var candidate: String
        var kind: Kind
        /// `candidate`'s parameter `i` binds S0's parameter `mapping[i]`. Both allowed kinds keep
        /// every parameter in place, so it is the identity.
        var mapping: [Int]
        var reason: String

        /// The entry passes its kind's shape rule: only the record's projection, or only the
        /// trailing ` RETURNING "rowid"`, differs; every other byte is S0's.
        var isShaped: Bool {
            switch kind {
            case .projectionExpansion: SQLGate.projectionChange(s0, candidate) != nil
            case .returningRemoved: s0 == candidate + #" RETURNING "rowid""#
            }
        }
    }

    /// The reviewed differences, each checked against its kind's shape rule.
    static func allowlist() throws -> [AllowedSQL] {
        let entries = try JSONDecoder().decode([AllowedSQL].self, from: Data(contentsOf: Goldens.bundled("Goldens", "sql-allowlist.json")))
        for entry in entries {
            let parameters = SQLLexer.tokens(entry.candidate).filter { $0.kind == .parameter }.count
            guard entry.isShaped, entry.mapping == Array(0 ..< parameters) else {
                throw TranscriptGateError.badAllowlistEntry(entry.s0, entry.candidate)
            }
        }
        return entries
    }

    enum TranscriptGateError: Error { case badAllowlistEntry(String, String) }

    /// Problems, empty when `candidate` passes against `golden`.
    static func compare(golden: Transcript, candidate: Transcript) throws -> [String] {
        let allowance = try SQLGate.allowance()
        let allowlist = try allowlist().map { ($0.s0, $0.candidate) }
        guard golden.scenario == candidate.scenario else { return ["scenario \(golden.scenario) became \(candidate.scenario)"] }
        guard golden.steps.count == candidate.steps.count else {
            return ["\(golden.steps.count) steps in the golden, \(candidate.steps.count) in the candidate"]
        }
        var problems: [String] = []
        for (number, (s0, new)) in zip(golden.steps, candidate.steps).enumerated() {
            let label = "step \(number) \(s0.call)"
            if s0.call != new.call || s0.ordered != new.ordered { problems.append("\(label): became \(new.call), ordered \(new.ordered)") }
            if s0.result != new.result { problems.append("\(label): result \(s0.result) became \(new.result)") }
            if s0.dumps != new.dumps {
                let tables = Set(s0.dumps.keys).union(new.dumps.keys).filter { s0.dumps[$0] != new.dumps[$0] }.sorted()
                problems.append("\(label): tables \(tables) differ")
            }
            problems += SQLGate.compare(golden: s0.statements, candidate: new.statements, allowance: allowance, allowlist: allowlist)
                .map { "\(label): \($0)" }
        }
        return problems
    }
}

/// Every transcript this process captured, by scenario: the fresh capture later checks (the
/// query-plan gate) read instead of the bundled goldens.
enum FreshCaptures {
    private static let store = Mutex<[String: Transcript]>([:])

    static func record(_ transcript: Transcript) { store.withLock { $0[transcript.scenario] = transcript } }
    static func all() -> [String: Transcript] { store.withLock { $0 } }
}
