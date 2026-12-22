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

    // MARK: Lists

    private func context(_ entry: TrustEntry? = nil) -> TrustContext { TrustContext(nowMs: 9, entry: { entry }) }

    /// An answer that lacks the list asked for is final for a pin that did not move: asking again
    /// would never end.
    @Test func aGapInTheServersAnswerIsFinal() throws {
        var ana = TestAccount(1, device: id(0x11))
        let pin = try ContactTrust(firstContact: ana.head)
        _ = ana.publish(adding: [id(0x12)])
        let third = ana.publish(adding: [id(0x13)])
        let asked = try TrustRule.decide(pin: pin, event: .list(third, source: .queueRow(q: 5), evidence: .init()), context: context())
        #expect(asked.need == .lists(after: 1))
        let gap = TrustEvidence(between: .lists([third]), after: 1)
        let final = try TrustRule.decide(pin: pin, event: .list(third, source: .queueRow(q: 5), evidence: gap), context: context())
        #expect(final.need == nil && final.row == "L8" && final.pin == pin)
        // The pin went back meanwhile: the lists before the answer are missing now.
        let late = TrustEvidence(between: .lists([third]), after: 2)
        #expect(try TrustRule.decide(pin: pin, event: .list(third, source: .queueRow(q: 5), evidence: late), context: context()).need != nil)
    }

    /// The pin goes back to a checked earlier key: a device whose removal has its place in the
    /// queue keeps it, through the hold and the Accept.
    @Test func aRemovalKeepsItsPlaceWhenThePinGoesBack() throws {
        var ana = TestAccount(1, device: id(0x11))
        let first = ana.head
        var pin = try ContactTrust(firstContact: first)
        let second = ana.replaceKey(newDevice: id(0x12))
        _ = pin.offer([second], source: .queueRow(q: 100))
        pin.accept(verified: false)
        #expect(pin.removed[id(0x11)] == .atQueue(100))
        let entry = TrustEntry(first.list.accountKey, .checked)
        let held = try #require(try TrustRule.decide(pin: pin, event: .record(evidence: .init()), context: context(entry)).pin)
        #expect(held.state == .changed && held.pinnedKey == first.list.accountKey)
        let accepted = try TrustRule.decide(pin: held, event: .accept(shown: second.listHash), context: context(entry)).pin
        #expect(accepted?.removed[id(0x11)] == .atQueue(100))
    }
}
