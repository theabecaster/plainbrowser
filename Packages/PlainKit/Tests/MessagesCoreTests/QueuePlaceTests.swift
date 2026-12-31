import Foundation
@testable import MessagesCore
import Testing

/// A place in the queue of a phone whose queue never began again.
extension QueuePlace: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: UInt64) { self.init(count: 1, number: value) }
}

extension ListSource {
    static func queueRow(q: UInt64) -> ListSource { .queueRow(QueuePlace(count: 1, number: q)) }
}

/// Places of two queues compare by the queue's count, then by the row's number.
@Suite struct QueuePlaceTests {
    private func place(_ count: UInt64, _ number: UInt64) -> QueuePlace { QueuePlace(count: count, number: number) }

    @Test func theCountComesFirst() {
        #expect(place(1, 60) < place(2, 3) && place(2, 3) < place(2, 4) && place(0, 9) < place(1, 1))
        #expect(QueuePlace.arriving(1) > place(7, .max) && QueuePlace.start < place(0, 1))
    }

    /// Ana's first phone left at 60 of the queue counted `count`.
    private func left(_ count: UInt64) throws -> (pin: ContactTrust, first: ID16) {
        var ana = TestAccount(1)
        let first = ana.firstDevice
        ana.publish(adding: [id(0x21)])
        var pin = try ContactTrust(firstContact: ana.head)
        _ = pin.offer([ana.publish(removing: [first])], source: .queueRow(place(count, 60)))
        return (pin, first)
    }

    @Test(arguments: [0, 1, 5] as [UInt64]) func aRowTakenNowIsAfterEveryKnownPlace(_ count: UInt64) throws {
        let (pin, first) = try left(count)
        #expect(pin.senderDevice(first, queue: .arriving(1), nowMs: 9) == .unknown)
        #expect(pin.commitActorKey(first, queue: .arriving(1), nowMs: 9) == nil)
        #expect(pin.senderDevice(id(0x21), queue: .arriving(1), nowMs: 9) != .unknown)
    }

    @Test func aRowThatWaitedIsJudgedInItsOwnQueue() throws {
        let (pin, first) = try left(2)
        for at in [place(0, 99), place(1, 99), place(2, 59)] { #expect(pin.senderDevice(first, queue: at, nowMs: 9) != .unknown) }
        for at in [place(2, 60), place(3, 1)] { #expect(pin.senderDevice(first, queue: at, nowMs: 9) == .unknown) }
    }

    // MARK: Two places for one list

    /// A waiting change keeps the row it first came with, also when a later queue has a lower number.
    @Test func aWaitingChangeKeepsItsEarlierRow() throws {
        var ana = TestAccount(1)
        let first = ana.firstDevice
        var pin = try ContactTrust(firstContact: ana.head)
        let next = ana.replaceKey(newDevice: id(0x77))
        _ = pin.offer([next], source: .queueRow(place(1, 60)))
        #expect({ pin.offer([next], source: .queueRow(place(2, 3))) == .unchanged }())
        pin.accept(verified: false)
        #expect(pin.removed[first] == .atQueue(place(1, 60)))
    }

    /// A fork that takes the place of a waiting change: the earlier of the two rows counts.
    @Test func aForkKeepsTheEarlierRow() throws {
        var ana = TestAccount(1, device: id(0x11))
        let start = ana.head
        var other = ana
        let waiting = ana.replaceKey(newDevice: id(0x12))
        let fork = other.replaceKey(newDevice: id(0x13))
        var pin = try ContactTrust(firstContact: start)
        _ = pin.offer([waiting], source: .queueRow(place(1, 60)))
        guard case .changed = pin.hold(fork: [start, fork], places: ListPlaces(source: .queueRow(place(2, 3)), row: fork.listHash)) else {
            Issue.record("no change")
            return
        }
        pin.accept(verified: false)
        #expect(pin.removed[id(0x11)] == .atQueue(place(1, 60)))
    }

    /// The row of a fork's own list comes while it waits, earlier than its head's.
    @Test func aForksOwnListKeepsTheEarlierRow() throws {
        var ana = TestAccount(1, device: id(0x11))
        let start = ana.publish(adding: [id(0x12)])
        var other = ana
        _ = ana.publish(adding: [id(0x14)])
        let drops = other.publish(removing: [id(0x11)])
        let last = other.publish(adding: [id(0x15)])
        var pin = try ContactTrust(firstContact: start)
        _ = pin.offer([ana.head], source: .queueRow(place(1, 10)))
        guard case .changed = pin.hold(fork: [start, drops, last], places: ListPlaces(source: .queueRow(place(2, 3)))) else {
            Issue.record("no change")
            return
        }
        _ = pin.offer([drops], source: .queueRow(place(1, 60)))
        pin.accept(verified: false)
        #expect(pin.removed[id(0x11)] == .atQueue(place(1, 60)))
    }

    // MARK: The stored pin

    /// The record as builds without counts read and write it: no `n` anywhere.
    private func withoutCounts(_ record: Data) throws -> Data {
        func strip(_ value: Any) -> Any {
            if let map = value as? [String: Any] {
                let isPlace = map["q"] != nil
                return map.filter { !(isPlace && $0.key == "n") }.mapValues(strip)
            }
            return (value as? [Any])?.map(strip) ?? value
        }
        return try JSONSerialization.data(withJSONObject: strip(try JSONSerialization.jsonObject(with: record)), options: [.sortedKeys, .withoutEscapingSlashes])
    }

    @Test func thePinKeepsTheCounts() throws {
        let (pin, first) = try left(2)
        #expect(try ContactTrust(record: pin.record()) == pin)
        var waiting = pin, ana = TestAccount(3)
        waiting = try ContactTrust(firstContact: ana.head)
        _ = waiting.offer([ana.replaceKey(newDevice: id(0x77))], source: .queueRow(place(4, 8)))
        let back = try ContactTrust(record: waiting.record())
        #expect(back == waiting && back.candidate?.source == .queueRow(place(4, 8)) && back.candidate?.positions[2] == .queueRow(place(4, 8)))
        #expect(pin.removed[first] == .atQueue(place(2, 60)))
    }

    /// Read as count 0, and written back as it was.
    @Test func aPinWithoutCountsStaysAsItIs() throws {
        let (pin, first) = try left(2)
        let old = try ContactTrust(record: try withoutCounts(pin.record()))
        #expect(old.removed[first] == .atQueue(place(0, 60)))
        #expect(!String(decoding: old.record(), as: UTF8.self).contains(#""n":"#))
        #expect(try ContactTrust(record: old.record()) == old)
        // Two rows with no count compare by their numbers.
        #expect(old.senderDevice(first, queue: place(0, 59), nowMs: 9) != .unknown)
        #expect(old.senderDevice(first, queue: place(0, 60), nowMs: 9) == .unknown)
    }

    /// What a build without counts reads of a pin with them.
    @Test func thePinReadsWithoutCounts() throws {
        struct Place: Codable, Equatable { var q: UInt64?, at: UInt64? }
        struct Record: Codable { var v: Int, removed: [String: Place] }
        let (pin, first) = try left(2)
        let read = try JSONDecoder().decode(Record.self, from: pin.record())
        #expect(read.v == 1 && read.removed == [first.uuidString: Place(q: 60)])
    }
}
