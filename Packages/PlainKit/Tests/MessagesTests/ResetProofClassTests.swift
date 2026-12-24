import Foundation
@testable import Messages
import MessagesCore
import Testing

/// The class Codex rounds 14 and 15 found one case of each: an older build left a token the
/// server will take as a reset proof somewhere this build does not look, and a later step
/// destroyed it. Every place an older build can leave one (`ResetProofModelTests.Row`, inventory
/// rows T1 to T5, T8 and T9 in build/new-device-journey-proof/reset-extra-inventory.md) runs against every
/// ordered pair of the steps that can destroy one (`steps`, inventory S1 to S6), offline, so no
/// answer settles it on the way. After each step the token must still be where the phone looks;
/// once the network is back and the phone has started twice, it must be a proof in the vault
/// (row T9 with no sign-in: one to ask about under its account, which its Start Fresh sends).
/// With no fault set, each sign-in and Sign Out must also go through: a guard that stops one
/// keeps the token but leaves the person stuck.
/// A new row or step adds its cases here by itself.
struct ResetProofClassTests {
    typealias Row = ResetProofModelTests.Row
    typealias Step = ResetProofModelTests.Step

    /// The steps that can destroy a place, as the model runs them: a launch (S1), the session's
    /// end heard (S2), signing in again (S3), Sign Out (S4), the pending sign-outs tried again
    /// (S5) and a reinstall (S6).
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

    /// Row T8 at a launch whose vault cannot take the token (review rx-code16): the list's id
    /// says the token is pending elsewhere, but its item is gone, so the erase that finishes the
    /// Sign Out must not run before the vault has it.
    @Test func anInterruptedCleanupIsNeverErasedBeforeTheVaultHasItsToken() async throws {
        let plan: [Step] = [.faults(read: [], write: ["vault"], delete: []), .restart, .faults(read: [], write: [], delete: [])]
        try await ResetProofModelTests.run(plan, row: .interruptedCleanup, note: "T8, vault refused at launch")
    }
}
