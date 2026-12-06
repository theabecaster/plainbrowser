import Foundation
@testable import Storage
import Testing

/// The query-plan gate (`QueryPlanCheck`): every scenario runs in this test, and each SELECT it
/// ran, with its own bindings, is explained on a copy of `current.sqlite` and must plan as
/// `Goldens/plans/plans.json` froze it (S0, on GRDB). A SELECT the app no longer runs, or a new one,
/// fails too: freeze its plan on purpose with `PLAIN_REGENERATE_GOLDENS=1`. Statements the reviewed
/// SQL allowlist rewrote (a record's `*` expanded to its columns) are looked up under S0's text.
@Suite struct QueryPlanTests {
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

    @Test func everySelectPlansAsFrozen() async throws {
        let fresh = try await Self.captureEveryScenario()
        #expect(fresh.count == 16, "a scenario stopped capturing: \(fresh.keys.sorted())")
        let s0Text = Dictionary(try TranscriptGate.allowlist().map { ($0.candidate, $0.s0) }, uniquingKeysWith: { a, _ in a })
        // Every SELECT run, with its own bindings (each distinct SQL-and-bindings pair once): plans
        // may depend on the bound values. `first`: each statement's first run, in a fixed order.
        var all: [QueryPlanCheck.Candidate] = []
        var seen: Set<String> = []
        var first: [String: QueryPlanCheck.Candidate] = [:]
        for scenario in fresh.keys.sorted() {
            for step in fresh[scenario]!.steps {
                for statement in step.statements where statement.kind == .application && QueryPlanCheck.isSelect(statement.sql) {
                    let key = s0Text[statement.sql] ?? statement.sql
                    let candidate = QueryPlanCheck.Candidate(
                        s0SQL: key, sql: statement.sql, arguments: statement.decodedArguments.map(QueryPlanCheck.Binding.init))
                    guard seen.insert("\(statement.sql)\u{0}\(candidate.arguments)").inserted else { continue }
                    all.append(candidate)
                    if first[key] == nil { first[key] = candidate }
                }
            }
        }
        #expect(first.count > 50)
        if Goldens.regenerating {
            let keys = first.keys.sorted()
            var plans = try QueryPlanCheck.explain(keys.map { (first[$0]!.sql, first[$0]!.arguments) })
            for (index, key) in keys.enumerated() { plans[index].sql = key }
            try Goldens.check(plans, "plans/plans.json")
            return
        }
        let frozen = Set(try QueryPlanCheck.frozen().keys)
        #expect(Set(first.keys).subtracting(frozen).isEmpty, "SELECTs with no frozen plan: \(Set(first.keys).subtracting(frozen).sorted().prefix(5))")
        #expect(frozen.subtracting(first.keys).isEmpty, "frozen plans no scenario runs: \(frozen.subtracting(first.keys).sorted().prefix(5))")
        let problems = try QueryPlanCheck.compare(all.filter { frozen.contains($0.s0SQL) })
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
