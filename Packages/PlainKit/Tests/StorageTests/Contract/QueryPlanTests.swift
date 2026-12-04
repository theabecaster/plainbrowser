import Foundation
@testable import Storage
import Testing

/// The query-plan gate (`QueryPlanCheck`) on a fresh capture: every scenario runs again in this
/// test, on whatever backend the build has, and its SELECTs with their own bindings are explained
/// on a copy of `current.sqlite` and compared with the plans S0 froze for the statements they
/// line up with in the golden transcripts. On GRDB the fresh capture equals the goldens; later
/// steps run this same test on theirs. Regenerating freezes `Goldens/plans/plans.json` from the
/// fresh capture.
@Suite struct QueryPlanTests {
    static func transcripts() throws -> [Transcript] {
        let folder = Goldens.bundled("Goldens", "transcripts")
        return try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted().filter { $0.hasSuffix(".json") }.map {
            try JSONDecoder().decode(Transcript.self, from: Data(contentsOf: folder.appending(path: $0)))
        }
    }

    /// Every transcript scenario, run now.
    static func captureEveryScenario() async throws -> [String: Transcript] {
        try await DownloadsFaviconsScenarios().downloadsAndFavicons()
        try await FavoritesScenarios().favorites()
        try await ImportScenarios().importing()
        try await HistoryScenarios().history()
        try await HistoryScenarios().historyIndexes()
        try await MaintenanceScenarios().maintenance()
        try await InputHistoryScenarios().inputHistory()
        try await ProfilesScenarios().profiles()
        try await SettingsScenarios().settings()
        try await ReadingListScenarios().readingList()
        try await PrivacyReportScenarios().privacyReport()
        try await SyncScenarios().sync()
        try await TabsScenarios().tabs()
        try await TabsScenarios().closedTabs()
        try await SiteSettingsScenarios().siteSettings()
        return FreshCaptures.all()
    }

    @Test(.disabled(if: Goldens.regeneratingFixtures)) func freshCapturePlansAsS0Froze() async throws {
        let fresh = try await Self.captureEveryScenario()
        let goldens = try Self.transcripts()
        #expect(Set(fresh.keys) == Set(goldens.map(\.scenario)), "a scenario has no golden, or a golden no scenario")
        var candidates: [QueryPlanCheck.Candidate] = []
        for golden in goldens {
            guard let capture = fresh[golden.scenario] else { continue }
            let (pairs, problems) = QueryPlanCheck.candidates(golden: golden, candidate: capture)
            #expect(problems.isEmpty, "\(problems)")
            candidates += pairs
        }
        var first: [String: [QueryPlanCheck.Binding]] = [:]
        for pair in candidates where first[pair.s0SQL] == nil { first[pair.s0SQL] = pair.arguments }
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
