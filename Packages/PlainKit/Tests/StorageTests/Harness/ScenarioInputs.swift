import Foundation
import Testing

/// Every value a scenario hands to the API, recorded exactly (design revision 4, "S0 input
/// rule"). `sqlite3_expanded_sql` renders REAL with 15 significant digits and cuts TEXT at a NUL,
/// so S0 goldens cannot hold such a binding exactly; an ambiguous input may reach the database
/// only when a stored cell or a returned result holds its exact value (its witness).
final class ScenarioInputs {
    enum Input: Equatable {
        case real(Double)
        case text(String)
        case blob(Data)
        case other(String)

        /// The exact encoding a witness must carry (`Exact`, `Reflect`).
        var exact: [String] {
            switch self {
            case .real(let v): ["real:" + Exact.bits(v), "date:" + Exact.bits(v)]
            case .text(let v): ["text:" + Exact.hex(v.utf8), "url:" + Exact.hex(v.utf8)]
            case .blob(let v): ["blob:" + Exact.hex(v)]
            case .other: []
            }
        }

        var isAmbiguous: Bool {
            switch self {
            case .real(let v): v.isFinite && Double(String(format: "%.15g", v)) != v
            case .text(let v): v.utf8.contains(0)
            case .blob(let v): v.contains(0)
            case .other: false
            }
        }
    }

    private(set) var all: [Input] = []

    func real(_ value: Double) -> Double { all.append(.real(value)); return value }
    func text(_ value: String) -> String { all.append(.text(value)); return value }
    func blob(_ value: Data) -> Data { all.append(.blob(value)); return value }
    func url(_ text: String) -> URL { all.append(.text(text)); return URL(string: text)! }
    /// A date binds as text (`yyyy-MM-dd HH:mm:ss.SSS`), never as a REAL.
    func date(_ value: Date) -> Date { all.append(.other("date \(value.timeIntervalSince1970)")); return value }
    func value<T>(_ value: T) -> T { all.append(.other("\(value)")); return value }
}

/// A scenario's explicit witness for a bound position `sqlite3_expanded_sql` can hide: the
/// statements whose SQL starts with `sqlPrefix` (in `step`, or in every step when nil), parameter
/// `parameter` (1-based), is witnessed by one exact cell or one result leaf, which must render to
/// the same expanded text as the binding (and, for an ambiguous input, equal it exactly).
struct Witness {
    enum Target {
        /// The row of `table` whose `key` columns equal the statement's parameters, after the step.
        case cell(table: String, column: String, key: [(column: String, parameter: Int)])
        /// A leaf of the step's result: object keys and array indexes.
        case result(path: [String])
    }

    var step: String?
    var sqlPrefix: String
    var parameter: Int
    var target: Target
}

/// One captured position the lead accepted without a witness (`Goldens/lossy-positions.json`).
struct LossyPosition: Codable, Equatable {
    var scenario: String
    var step: String
    var statement: Int
    var parameter: Int
    var reason: String
}

/// One step as captured, before normalization: what the check reads.
struct RawStep {
    var call: String
    var result: JSONValue
    var statements: [RawStatement]
    /// Every table after the step.
    var tables: [String: TableDump]
}

enum ScenarioInputCheck {
    /// Flags every bound position the expansion can hide: a REAL whose text has 15 significant
    /// digits (possibly a cut double, computed or given), and a TEXT equal to the part before the
    /// NUL of a scenario input. Each needs a declared witness that holds, or an accepted entry in
    /// `lossy-positions.json`. Every ambiguous input must be witnessed exactly by one of them.
    static func run(
        scenario: String, steps: [RawStep], inputs: ScenarioInputs, witnesses: [Witness],
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let accepted = acceptedPositions()
        let nulPrefixes = Set(inputs.all.compactMap { input -> String? in
            guard case .text(let text) = input, let nul = text.firstIndex(of: "\u{0}") else { return nil }
            return String(text[..<nul])
        })
        // What an ambiguous REAL input expands to: it may have fewer than 15 digits
        // (1.0000000000000002 expands to 1.0), so the digit count alone would miss it.
        let ambiguousRenderings = Set(inputs.all.compactMap { input -> CapturedValue? in
            guard case .real(let value) = input, input.isAmbiguous else { return nil }
            return rendered("real:" + Exact.bits(value))
        })
        var exactlyWitnessed: [String] = []
        var used: Set<Int> = []
        for step in steps {
            let statements = step.statements.filter { !$0.expanded.isEmpty }
            for (index, statement) in statements.enumerated() {
                guard let arguments = try? SQLLexer.arguments(sql: statement.sql, expanded: statement.expanded) else { continue }
                for (offset, argument) in arguments.enumerated() {
                    let parameter = offset + 1
                    // A BLOB expands as X'…', every byte: the binding is its own exact witness.
                    if case .blob(let hex) = argument { exactlyWitnessed.append("blob:" + hex) }
                    let flagged: Bool = switch argument {
                    case .real(let text): significantDigits(text) >= 15 || ambiguousRenderings.contains(argument)
                    case .text(let text): nulPrefixes.contains(text)
                    default: false
                    }
                    let where_ = "\(scenario) / \(step.call) / \(statement.sql.prefix(60)) / parameter \(parameter)"
                    // A declared witness is checked wherever it applies, whatever the digit count.
                    let declared = witnesses.indices.first { w in
                        (witnesses[w].step == nil || witnesses[w].step == step.call)
                            && statement.sql.hasPrefix(witnesses[w].sqlPrefix) && witnesses[w].parameter == parameter
                    }
                    guard let declared else {
                        if flagged, !accepted.contains(where: { ($0.scenario, $0.step, $0.statement, $0.parameter) == (scenario, step.call, index, parameter) }) {
                            Issue.record("\(where_): \(argument) may be cut and has no witness (statement \(index))", sourceLocation: sourceLocation)
                        }
                        continue
                    }
                    used.insert(declared)
                    guard let exact = resolve(witnesses[declared].target, step: step, arguments: arguments) else {
                        Issue.record("\(where_): the witness names no cell or result", sourceLocation: sourceLocation)
                        continue
                    }
                    guard rendered(exact) == argument else {
                        Issue.record("\(where_): witness \(exact) does not render to \(argument)", sourceLocation: sourceLocation)
                        continue
                    }
                    exactlyWitnessed.append(exact)
                }
            }
        }
        for w in witnesses.indices where !used.contains(w) {
            Issue.record("\(scenario): witness for \(witnesses[w].sqlPrefix.prefix(60)) parameter \(witnesses[w].parameter) never applied", sourceLocation: sourceLocation)
        }
        for input in inputs.all where input.isAmbiguous {
            if !input.exact.contains(where: exactlyWitnessed.contains) {
                Issue.record("\(scenario): ambiguous input \(input) is not witnessed exactly at a binding", sourceLocation: sourceLocation)
            }
        }
    }

    /// The witness's exact value (`Exact` / `Reflect` leaf).
    static func resolve(_ target: Witness.Target, step: RawStep, arguments: [CapturedValue]) -> String? {
        switch target {
        case .cell(let table, let column, let key):
            guard let dump = step.tables[table], let columnIndex = dump.columns.firstIndex(of: column) else { return nil }
            let wanted = key.map { pair -> (Int, String)? in
                guard let index = dump.columns.firstIndex(of: pair.column), pair.parameter <= arguments.count else { return nil }
                let cell: String = switch arguments[pair.parameter - 1] {
                case .integer(let v): "integer:\(v)"
                case .text(let v): "text:" + Exact.hex(v.utf8)
                case .real(let v): "real:" + Exact.bits(Double(v) ?? .nan)
                case .blob(let v): "blob:" + v
                case .null: "null"
                }
                return (index, cell)
            }
            guard wanted.allSatisfy({ $0 != nil }) else { return nil }
            let row = dump.rows.first { row in wanted.allSatisfy { row[$0!.0] == $0!.1 } }
            return row?[columnIndex]
        case .result(let path):
            var value = step.result
            for key in path {
                switch value {
                case .object(let object): guard let next = object[key] else { return nil }; value = next
                case .array(let array): guard let i = Int(key), i < array.count else { return nil }; value = array[i]
                default: return nil
                }
            }
            if case .string(let leaf) = value { return leaf }
            return nil
        }
    }

    /// What `sqlite3_expanded_sql` makes of an exact value: REAL as `%!.15g`, TEXT cut at a NUL.
    static func rendered(_ exact: String) -> CapturedValue? {
        guard let colon = exact.firstIndex(of: ":") else { return nil }
        let tag = exact[..<colon], rest = exact[exact.index(after: colon)...]
        switch tag {
        case "real", "date":
            let value = Exact.double(bits: rest)
            guard value.isFinite else { return .real(value.isNaN ? "NaN" : value < 0 ? "-Inf" : "Inf") }
            // SQLite's `%!.15g`: a mantissa without a point gets ".0" (1.0, 1.0e+20).
            let text = String(format: "%.15g", value)
            let parts = text.split(separator: "e", maxSplits: 1)
            let mantissa = parts[0].contains(".") ? String(parts[0]) : parts[0] + ".0"
            return .real(parts.count == 2 ? mantissa + "e" + parts[1] : mantissa)
        case "text":
            let bytes = Exact.bytes(hex: rest)
            return .text(String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self))
        default:
            return nil
        }
    }

    static func acceptedPositions() -> [LossyPosition] {
        guard let data = try? Data(contentsOf: Goldens.bundled("Goldens", "lossy-positions.json")) else { return [] }
        return (try? JSONDecoder().decode([LossyPosition].self, from: data)) ?? []
    }

    static func significantDigits(_ text: String) -> Int {
        let mantissa = text.split(whereSeparator: { $0 == "e" || $0 == "E" }).first.map(String.init) ?? text
        let digits = mantissa.filter(\.isNumber).drop { $0 == "0" }
        return digits.reversed().drop { $0 == "0" }.count
    }
}
