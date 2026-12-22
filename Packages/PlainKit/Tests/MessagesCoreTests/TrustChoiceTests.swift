import Foundation
@testable import MessagesCore
import Testing

/// A choice that reaches the account's record late (docs/research/messages-trust-serial.md §4):
/// what is there now stands unless it is what the choice meant to replace.
struct TrustChoiceTests {
    private let k = TrustEntry(key: "K", mark: .checked), j = TrustEntry(key: "J", mark: .checked)

    @Test func aCheckReplacesEverythingButAnotherPhonesLaterCheck() {
        let choice = TrustChoice(key: "K", mark: .checked, basis: nil)
        #expect(choice.applied(to: nil) == k)
        #expect(choice.applied(to: k) == k)
        #expect(choice.applied(to: TrustEntry(key: "J", mark: .accepted)) == k)
        #expect(choice.applied(to: TrustEntry(key: "J", mark: .auto)) == k)
        #expect(choice.applied(to: j) == j)
        #expect(TrustChoice(key: "K", mark: .checked, basis: j).applied(to: j) == k)
    }

    @Test func aRepairGoesOnlyWhereNothingChanged() {
        let lost = TrustEntry(key: "J", mark: .accepted)
        let choice = TrustChoice(key: "K", mark: .checked, basis: lost, isRepair: true)
        #expect(choice.applied(to: lost) == k)
        #expect(choice.applied(to: nil) == nil)
        #expect(choice.applied(to: j) == j)
        #expect(choice.applied(to: TrustEntry(key: "L", mark: .accepted)) == TrustEntry(key: "L", mark: .accepted))
    }

    @Test func anAcceptNeverTakesAwayACheckItDidNotSee() {
        let accepted = TrustEntry(key: "K", mark: .accepted)
        let choice = TrustChoice(key: "K", mark: .accepted, basis: nil)
        #expect(choice.applied(to: nil) == accepted)
        #expect(choice.applied(to: TrustEntry(key: "K", mark: .auto)) == accepted)
        #expect(choice.applied(to: k) == k)
        #expect(choice.applied(to: j) == j)
        #expect(TrustChoice(key: "K", mark: .accepted, basis: j).applied(to: j) == accepted)
        #expect(TrustChoice(key: "K", mark: .accepted, basis: k).applied(to: k) == k)
    }

    @Test func aKeyTakenByItselfNeverReplacesACheck() {
        let choice = TrustChoice(key: "K", mark: .auto, basis: j)
        #expect(choice.applied(to: j) == j)
        #expect(choice.applied(to: nil) == TrustEntry(key: "K", mark: .auto))
        #expect(choice.applied(to: TrustEntry(key: "J", mark: .accepted)) == TrustEntry(key: "K", mark: .auto))
    }
}
