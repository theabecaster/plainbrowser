import Foundation
import GRDB
@testable import Storage
import Testing

/// The query plan of every distinct application SELECT the transcripts captured, on a copy of
/// `current.sqlite`, with the statement's first captured arguments bound as parameters (not
/// literals) and no `ANALYZE`, as production plans today (`Goldens/plans/plans.json`).
@Suite struct QueryPlanTests {
    struct Plan: Codable, Equatable {
        var sql: String
        /// `detail` of each row, indented by its depth (`id` and `parent` dropped).
        var plan: [String]
    }

    static func selects() throws -> [(String, [CapturedValue])] {
        let folder = Goldens.bundled("Goldens", "transcripts")
        var seen: [String: [CapturedValue]] = [:]
        var order: [String] = []
        for file in try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() where file.hasSuffix(".json") {
            let transcript = try JSONDecoder().decode(Transcript.self, from: Data(contentsOf: folder.appending(path: file)))
            for step in transcript.steps {
                for statement in step.statements {
                    let head = statement.sql.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                    guard head.hasPrefix("SELECT") || head.hasPrefix("WITH"), seen[statement.sql] == nil else { continue }
                    seen[statement.sql] = statement.decodedArguments
                    order.append(statement.sql)
                }
            }
        }
        return order.sorted().map { ($0, seen[$0]!) }
    }

    static func databaseValue(_ value: CapturedValue) -> DatabaseValue {
        switch value {
        case .null: .null
        case .integer(let v): v.databaseValue
        case .real(let text): (Double(text) ?? 0).databaseValue
        case .text(let v): v.databaseValue
        case .blob(let hex): Data(Exact.bytes(hex: hex)).databaseValue
        }
    }

    @Test(.disabled(if: Goldens.regeneratingFixtures)) func plansMatchTheGolden() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-s0-plans-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appending(path: "Plain.sqlite")
        try FileManager.default.copyItem(at: Goldens.bundled("Fixtures", "current.sqlite"), to: path)
        let pool = try DatabasePool(path: path.path, configuration: HarnessBackend.configuration())
        let selects = try Self.selects()
        #expect(selects.count > 50)
        let plans = try await pool.read { db in
            try selects.map { sql, arguments in
                let rows = try Row.fetchAll(
                    db, sql: "EXPLAIN QUERY PLAN " + sql, arguments: StatementArguments(arguments.map(Self.databaseValue)))
                var depth: [Int64: Int] = [0: -1]
                let lines = rows.map { row -> String in
                    let id: Int64 = row["id"], parent: Int64 = row["parent"]
                    let level = (depth[parent] ?? -1) + 1
                    depth[id] = level
                    return String(repeating: "  ", count: level) + (row["detail"] as String)
                }
                return Plan(sql: sql, plan: lines)
            }
        }
        try Goldens.check(plans, "plans/plans.json")
    }
}
