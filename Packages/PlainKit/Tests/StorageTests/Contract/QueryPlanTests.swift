import Foundation
@testable import Storage
import Testing

/// S0's own run of the query-plan gate (`QueryPlanCheck`): every application SELECT the
/// transcripts captured, with its first captured bindings, on a copy of `current.sqlite`.
/// Regenerating freezes `Goldens/plans/plans.json`; otherwise each transcript is checked as a
/// candidate against itself, which is the call later steps make with their own capture.
@Suite struct QueryPlanTests {
    static func transcripts() throws -> [Transcript] {
        let folder = Goldens.bundled("Goldens", "transcripts")
        return try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted().filter { $0.hasSuffix(".json") }.map {
            try JSONDecoder().decode(Transcript.self, from: Data(contentsOf: folder.appending(path: $0)))
        }
    }

    @Test(.disabled(if: Goldens.regeneratingFixtures)) func plansMatchTheGolden() throws {
        var first: [String: [QueryPlanCheck.Binding]] = [:]
        var candidates: [QueryPlanCheck.Candidate] = []
        for transcript in try Self.transcripts() {
            let (pairs, problems) = QueryPlanCheck.candidates(golden: transcript, candidate: transcript)
            #expect(problems.isEmpty, "\(problems)")
            candidates += pairs
            for pair in pairs where first[pair.sql] == nil { first[pair.sql] = pair.arguments }
        }
        #expect(first.count > 50)
        if Goldens.regenerating {
            let plans = try QueryPlanCheck.explain(first.keys.sorted().map { ($0, first[$0]!) })
            try Goldens.check(plans, "plans/plans.json")
            return
        }
        #expect(Set(try QueryPlanCheck.frozen().keys) == Set(first.keys), "plans.json and the transcripts disagree")
        let problems = try QueryPlanCheck.compare(candidates)
        #expect(problems.isEmpty, "\(problems.prefix(5))")
    }

    /// A projection that loses a covering index fails the gate.
    @Test func aLostCoveringIndexFails() throws {
        let s0 = #"SELECT COUNT(*) FROM "tab" WHERE "isArchived" = ?"#
        let ok = QueryPlanCheck.Candidate(s0SQL: s0, sql: s0, arguments: [.integer(0)])
        let worse = QueryPlanCheck.Candidate(
            s0SQL: s0, sql: #"SELECT COUNT("title") FROM "tab" WHERE "isArchived" = ?"#, arguments: [.integer(0)])
        #expect(try QueryPlanCheck.compare([ok]).isEmpty)
        #expect(try !QueryPlanCheck.compare([worse]).isEmpty)
    }
}
