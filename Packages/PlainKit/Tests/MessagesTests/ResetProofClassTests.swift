import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Every place an older build can leave a token the server will take as a reset proof
/// (`ResetProofModelTests.Row`) runs against every ordered pair of the steps that can destroy one
/// (`steps`), offline, so no answer settles it on the way. After each step the token must still be
/// where the phone looks; once the network is back and the phone has started twice, it must be a
/// proof in the vault (row T9 with no sign-in: one to ask about under its account). Each sign-in
/// and Sign Out must also go through: a guard that stops one keeps the token but leaves the person
/// stuck.
struct ResetProofClassTests {
    typealias Row = ResetProofModelTests.Row
    typealias Step = ResetProofModelTests.Step

    /// A launch, the session's end heard, signing in again, Sign Out, the pending sign-outs tried
    /// again, and a reinstall.
    static let steps: [Step] = [.restart, .hearBare, .signIn, .signOut, .retry, .reinstall]

    struct Case: Sendable, CustomStringConvertible {
        let row: Row
        let first: Int
        let second: Int
        var description: String { "\(row) \(ResetProofClassTests.steps[first]) then \(ResetProofClassTests.steps[second])" }
    }

    static let cases: [Case] = Row.allCases.flatMap { row in
        steps.indices.flatMap { first in steps.indices.map { Case(row: row, first: first, second: $0) } }
    }

    @Test(arguments: cases) func theProofSurvivesEveryPairOfSteps(_ c: Case) async throws {
        let plan: [Step] = [.offline(true), Self.steps[c.first], Self.steps[c.second]]
        try await ResetProofModelTests.run(plan, row: c.row, stepsWork: true, note: "class case \(c)")
    }

    /// Row T8 at a launch whose vault cannot take the token: the list says it is pending elsewhere,
    /// but that item is gone, so the erase that finishes the Sign Out must wait for the vault.
    @Test func anInterruptedCleanupIsNeverErasedBeforeTheVaultHasItsToken() async throws {
        let plan: [Step] = [.faults(read: [], write: ["vault"], delete: []), .restart, .faults(read: [], write: [], delete: [])]
        try await ResetProofModelTests.run(plan, row: .interruptedCleanup, note: "T8, vault refused at launch")
    }
}
