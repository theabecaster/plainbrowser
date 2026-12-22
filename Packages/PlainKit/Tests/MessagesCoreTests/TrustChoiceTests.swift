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

    /// The pin's newest list again, out of band, while another key waits: nothing new.
    @Test func theAcceptedListAgainIsNothingNewWhileAnotherWaits() throws {
        var ana = TestAccount(1, device: id(0x11))
        let first = ana.head
        var pin = try ContactTrust(firstContact: first)
        pin.markVerified()
        let second = ana.replaceKey(newDevice: id(0x12))
        _ = pin.offer([second], source: .queueRow(q: 100))
        #expect(pin.state == .changed)
        for list in [first, second] {
            let same = try TrustRule.decide(pin: pin, event: .list(list, source: .outOfBand(nowMs: 9), evidence: .init()), context: context())
            #expect(same.row == "L5" && same.outcome == .unchanged && same.pin == pin && same.need == nil)
        }
    }

    /// One list dropped two devices that this phone saw leave at 50 and at 100. The stored pin has one
    /// place for that list: the earlier one, so neither is ever trusted for longer than it was. A
    /// refused message gets the answer that one from any removed device gets.
    @Test(arguments: [true, false]) func twoDevicesDroppedByOneListLeaveAtTheEarlierPlace(isFirstEarlier: Bool) throws {
        var ana = TestAccount(1, device: id(0x11))
        let one = id(0x11), two = id(0x12), first = ana.publish(adding: [two])
        // Their own chain drops one of them at 50; the server's chain, taken at 100, drops both at once.
        var own = ana
        let early = isFirstEarlier ? one : two, late = isFirstEarlier ? two : one
        let dropped = own.publish(removing: [early])
        let second = ana.replaceKey(newDevice: id(0x13))
        var pin = try ContactTrust(firstContact: first)
        _ = pin.offer([dropped], source: .queueRow(q: 50))
        _ = pin.hold(fork: [first, second], places: ListPlaces(source: .queueRow(q: 100), row: second.listHash))
        pin.accept(verified: false)
        #expect(pin.removed[early] == .atQueue(50) && pin.removed[late] == .atQueue(100))

        let entry = TrustEntry(first.list.accountKey, .checked)
        let held = try #require(try TrustRule.decide(pin: pin, event: .record(evidence: .init()), context: context(entry)).pin)
        #expect(held.state == .changed && held.pinnedKey == first.list.accountKey)
        // As it is after a relaunch.
        let read = try ContactTrust(record: held.record())
        #expect(read == held)
        let accepted = try #require(try TrustRule.decide(pin: read, event: .accept(shown: second.listHash), context: context(entry)).pin)
        for device in [early, late] {
            #expect(accepted.removed[device] == .atQueue(50))
            #expect(accepted.senderDevice(device, queue: 49, nowMs: 9) == .trusted(try #require(first.list.device(device)).deviceKey))
            #expect(accepted.senderDevice(device, queue: 75, nowMs: 9) == pin.senderDevice(early, queue: 75, nowMs: 9), "not as any removed device")
        }
    }

    /// A device gone before the list the pin goes back to keeps its place too, and never returns.
    @Test func aDeviceGoneBeforeTheHeldListKeepsItsPlace() throws {
        var ana = TestAccount(1, device: id(0x11))
        var pin = try ContactTrust(firstContact: ana.publish(adding: [id(0x12)]))
        let key = pin.pinnedKey, gone = try #require(pin.head.list.device(id(0x11))).deviceKey
        _ = pin.offer([ana.publish(removing: [id(0x11)])], source: .queueRow(q: 50))
        let last = ana.replaceKey(newDevice: id(0x13))
        _ = pin.offer([last], source: .queueRow(q: 100))
        pin.accept(verified: false)
        let entry = TrustEntry(key, .checked)
        let held = try #require(try TrustRule.decide(pin: pin, event: .record(evidence: .init()), context: context(entry)).pin)
        #expect(held.state == .changed && held.removed[id(0x11)] == .atQueue(50))
        let accepted = try #require(try TrustRule.decide(pin: ContactTrust(record: held.record()), event: .accept(shown: last.listHash), context: context(entry)).pin)
        #expect(accepted.removed == pin.removed)
        #expect(accepted.senderDevice(id(0x11), queue: 49, nowMs: 9) == .trusted(gone))
        #expect(accepted.senderDevice(id(0x11), queue: 51, nowMs: 9) == .unknown)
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
