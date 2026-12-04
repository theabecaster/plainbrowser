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

/// One captured position the check flags and the lead accepted (`Goldens/lossy-positions.json`).
struct LossyPosition: Codable, Equatable {
    var scenario: String
    var step: String
    var statement: Int
    var parameter: Int
    var reason: String
}

enum ScenarioInputCheck {
    /// Fails on an ambiguous input with no witness, and on a captured REAL argument with 15
    /// significant digits (possibly a cut production-computed double) that no stored cell or
    /// result witnesses and `lossy-positions.json` does not list.
    static func run(
        _ transcript: Transcript, inputs: ScenarioInputs, rawWitnesses: Set<String>,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        for input in inputs.all where input.isAmbiguous {
            if input.exact.allSatisfy({ !rawWitnesses.contains($0) }) {
                Issue.record("\(transcript.scenario): ambiguous input \(input) has no exact witness", sourceLocation: sourceLocation)
            }
        }
        let storedReals: Set<String> = Set(rawWitnesses.compactMap { cell in
            guard cell.hasPrefix("real:") || cell.hasPrefix("date:") else { return nil }
            return expandedText(Exact.double(bits: cell.dropFirst(5)))
        })
        let accepted = acceptedPositions()
        for step in transcript.steps {
            for statement in step.statements {
                for (index, argument) in statement.decodedArguments.enumerated() {
                    guard case .real(let text) = argument, significantDigits(text) >= 15 else { continue }
                    if storedReals.contains(canonicalReal(text)) { continue }
                    let position = (transcript.scenario, step.call, statement.index, index + 1)
                    if accepted.contains(where: { ($0.scenario, $0.step, $0.statement, $0.parameter) == position }) { continue }
                    Issue.record(
                        "\(transcript.scenario) / \(step.call) / statement \(statement.index) / parameter \(index + 1): REAL \(text) may be cut and has no witness",
                        sourceLocation: sourceLocation)
                }
            }
        }
    }

    static func acceptedPositions() -> [LossyPosition] {
        guard let data = try? Data(contentsOf: Goldens.bundled("Goldens", "lossy-positions.json")) else { return [] }
        return (try? JSONDecoder().decode([LossyPosition].self, from: data)) ?? []
    }

    /// SQLite's `%!.15g` digits, as a canonical number text for comparing.
    static func expandedText(_ value: Double) -> String {
        canonicalReal(String(format: "%.15g", value))
    }

    static func canonicalReal(_ text: String) -> String {
        Double(text).map { "\($0)" } ?? text
    }

    static func significantDigits(_ text: String) -> Int {
        let mantissa = text.split(whereSeparator: { $0 == "e" || $0 == "E" }).first.map(String.init) ?? text
        let digits = mantissa.filter(\.isNumber).drop { $0 == "0" }
        return digits.reversed().drop { $0 == "0" }.count
    }
}
