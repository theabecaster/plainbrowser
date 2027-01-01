import BrowserCore
import Foundation
import Synchronization

/// What the server has of an upload in parts, on the grid it named (api §9 "Parts").
struct StoredParts: Equatable, Sendable {
    let size: Int
    private let unit: Int
    private let most: Int
    /// In order, joined, none empty.
    private(set) var ranges: [Range<Int>] = []

    /// Nil for numbers that make no grid. `received`: `[start, end)` each.
    init?(size: Int, unit: UInt64, max most: UInt64, received: [[UInt64]] = []) {
        guard size > 0, let unit = Int(exactly: unit), let most = Int(exactly: most), unit > 0, most >= unit else { return nil }
        (self.size, self.unit, self.most) = (size, unit, most)
        for pair in received {
            guard pair.count == 2, let from = Int(exactly: pair[0]), let to = Int(exactly: pair[1]), from < to, to <= size,
                  from % unit == 0, to % unit == 0 || to == size
            else { return nil }
            add(from ..< to)
        }
    }

    var bytes: Int { ranges.reduce(0) { $0 + $1.count } }

    mutating func add(_ range: Range<Int>) {
        var joined: [Range<Int>] = []
        for next in (ranges + [range]).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = joined.last, last.upperBound >= next.lowerBound {
                joined[joined.count - 1] = last.lowerBound ..< Swift.max(last.upperBound, next.upperBound)
            } else {
                joined.append(next)
            }
        }
        ranges = joined
    }

    /// The start of the first gap, about `wanted` bytes of it: whole units, at least one, except at the
    /// end of the object. Nil without a gap.
    func next(_ wanted: Int) -> Range<Int>? {
        let start = ranges.first?.lowerBound == 0 ? ranges[0].upperBound : 0
        guard start < size else { return nil }
        let end = ranges.first { $0.lowerBound > start }?.lowerBound ?? size
        let length = Swift.max(unit, Swift.min(wanted, most) / unit * unit)
        return start ..< Swift.min(start + length, end)
    }
}

/// How large the next part may be, from how long the last one took.
final class PartPace: Sendable {
    private struct Seen {
        var last: (bytes: Int, seconds: Double)?
        /// Answered on this network.
        var answered = 0
        /// Parts still to go at most `messagesPartCrowdedBytes` large.
        var crowded = 0
    }
    private let seen = Mutex(Seen())

    /// 0: one unit.
    var bytes: Int {
        seen.withLock { seen in
            guard let last = seen.last else { return 0 }
            let growth = seen.answered < FixedChoices.messagesPartsUntilKnown ? FixedChoices.messagesPartFirstGrowth : FixedChoices.messagesPartGrowth
            let aimed = Double(last.bytes) * min(FixedChoices.messagesPartAim / max(last.seconds, 0.001), Double(growth))
            return min(Int(aimed), seen.crowded > 0 ? FixedChoices.messagesPartCrowdedBytes : .max)
        }
    }

    /// How long a part of `bytes` may hear nothing. One chosen by a pace that is known takes
    /// `messagesPartAim` at most, so the usual limit leaves a link that stands still 10 s and more. Any
    /// other, as a unit larger than the pace, has the time its size needs on a slow link.
    func timeLimit(of bytes: Int) -> TimeInterval {
        let isKnown = seen.withLock { $0.last != nil && $0.answered >= FixedChoices.messagesPartsUntilKnown }
        return isKnown && bytes <= self.bytes ? FixedChoices.messagesRequestTimeout : FixedChoices.messagesRequestTimeout(bytes: bytes)
    }

    func stored(_ bytes: Int, in time: Duration) {
        seen.withLock { seen in
            seen.last = (bytes, time / .seconds(1))
            seen.answered += 1
            seen.crowded = max(0, seen.crowded - 1)
        }
    }

    /// A part without an answer, or one that came cut.
    func lost() { seen.withLock { $0.last = nil } }

    func crowded() { seen.withLock { $0.crowded = FixedChoices.messagesPartsUntilKnown } }

    /// Another network, or it may be another.
    func forget() { seen.withLock { $0 = Seen() } }
}

/// Whether an upload starts in parts: the last text, part or whole object this phone sent was slow, not
/// long ago and on this network. Not known is not slow: parts cost a good link round trips.
final class UploadPace: Sendable {
    private struct Seen {
        var last: (isSlow: Bool, at: ContinuousClock.Instant)?
        /// When this network, as far as is known, began.
        var network: ContinuousClock.Instant?
        /// Whole objects and parts of this phone that are under way, and when the last one ended.
        var uploads = (now: 0, ended: ContinuousClock.Instant?.none)
    }
    private let slow: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private let seen = Mutex(Seen())

    init(slow: Duration, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) { (self.slow, self.now) = (slow, now) }

    var isSlow: Bool {
        seen.withLock { seen in
            guard let last = seen.last, now() - last.at < FixedChoices.messagesUploadSpeedKept else { return false }
            return last.isSlow
        }
    }

    /// `bytes` went up in `time`, until now, a new connection's set-up left out of a text's: that takes
    /// seconds at 50 kbit/s too. Few bytes tell of the round trip and the server, not of the speed.
    /// - Parameter text: how long a text took in all. Beside an upload of this phone it waits for the
    ///   upload's bytes on a good link too, so that it was slow says nothing; the upload's own time does.
    func sent(_ bytes: Int, in time: Duration, text: Duration? = nil) {
        let isSlow = time > slow && Double(bytes) / (time / .seconds(1)) < FixedChoices.messagesUploadSlowBytes
        if isSlow, let text {
            let start = now() - text
            guard seen.withLock({ $0.uploads.now == 0 && $0.uploads.ended.map { $0 <= start } ?? true }) else { return }
        }
        note(bytes, in: time, isSlow: isSlow)
    }

    /// A whole object or a part is under way while `body` runs.
    func uploading<T>(isolation: isolated (any Actor)? = #isolation, _ body: () async throws -> T) async rethrows -> T {
        seen.withLock { $0.uploads.now += 1 }
        defer {
            let end = now()
            seen.withLock { $0.uploads = ($0.uploads.now - 1, end) }
        }
        return try await body()
    }

    /// The link cut it off after `time`. At once, it is an old connection that had ended.
    func wasCutOff(_ bytes: Int, after time: Duration) {
        if time > slow { note(bytes, in: time, isSlow: true) }
    }

    private func note(_ bytes: Int, in time: Duration, isSlow: Bool) {
        guard bytes >= FixedChoices.messagesQuickPostBytes else { return }
        let end = now()
        seen.withLock { seen in
            // What began on the network before says nothing of this one.
            if let network = seen.network, end - time < network { return }
            seen.last = (isSlow, end)
        }
    }

    /// Another network, or it may be another.
    func forget() {
        let time = now()
        seen.withLock { $0 = Seen(network: time, uploads: $0.uploads) }
    }

    func setSlowForTest(_ isSlow: Bool) { // test seam
        let time = now()
        seen.withLock { $0.last = (isSlow, time) }
    }
}

/// Which of several uploads is next: the smallest, and every few times the one that waited longest.
struct FairPick {
    private var picks = 0

    /// - Parameter sizes: in the order they came. Nil without any.
    mutating func next(_ sizes: [Int]) -> Int? {
        guard let smallest = sizes.min() else { return nil }
        picks += 1
        return picks % FixedChoices.messagesUploadFairTurn == 0 ? 0 : sizes.firstIndex(of: smallest)
    }
}

/// One part is under way at a time, whichever upload it belongs to.
final class PartTurn: Sendable {
    private struct Line {
        var holder: UUID?
        var waiting: [(id: UUID, left: Int, turn: CheckedContinuation<Bool, Never>)] = []
        var pick = FairPick()

        /// The next one's continuation, when the turn is free.
        mutating func advance() -> CheckedContinuation<Bool, Never>? {
            guard holder == nil, let index = pick.next(waiting.map(\.left)) else { return nil }
            let next = waiting.remove(at: index)
            holder = next.id
            return next.turn
        }
    }
    private let line = Mutex(Line())

    /// Throws only when cancelled; then there is no turn to give.
    /// - Parameters:
    ///   - left: the bytes its upload still has to send.
    ///   - earlier: its last turn, which ends as it joins the line: so it is among those to pick from.
    /// - Returns: the turn, for `give`.
    func take(left: Int, after earlier: UUID? = nil) async throws -> UUID {
        let id = UUID()
        let isMine = await withTaskCancellationHandler {
            await withCheckedContinuation { turn in
                let (isGone, next) = line.withLock { line in
                    let isGone = Task.isCancelled
                    if !isGone { line.waiting.append((id, left, turn)) }
                    if let earlier, line.holder == earlier { line.holder = nil }
                    return (isGone, line.advance())
                }
                if isGone { turn.resume(returning: false) }
                next?.resume(returning: true)
            }
        } onCancel: {
            let left = line.withLock { line in
                line.waiting.firstIndex { $0.id == id }.map { line.waiting.remove(at: $0).turn }
            }
            left?.resume(returning: false)
        }
        guard isMine else { throw CancellationError() }
        return id
    }

    var waitingForTest: Int { line.withLock { $0.waiting.count } } // test seam

    /// Nothing when the turn is another's by now.
    func give(_ id: UUID) {
        let next = line.withLock { line -> CheckedContinuation<Bool, Never>? in
            guard line.holder == id else { return nil }
            line.holder = nil
            return line.advance()
        }
        next?.resume(returning: true)
    }
}

/// The few items that go up in parts, and those that wait for it. An item has its place from before it
/// is sealed until it is finalized or given up, also between its tries. By the prepared file's name,
/// which no other item ever has.
struct UploadPlaces {
    struct Item: Equatable {
        let name: String
        let row: Int64
        /// Of the sealed object.
        let size: Int
        let message: Int64
        let client: Data
    }
    struct Held {
        let item: Item
        /// Its upload is kept on its row. Else it has the place only while a try, or what that left, goes on.
        var isOpen: Bool
        /// The try that runs.
        var by: UUID?
    }

    /// False until the kept uploads of the last launch have theirs back.
    var isReady = false
    private(set) var held: [String: Held] = [:]
    /// In the order they came.
    private(set) var waiting: [Item] = []
    private var pick = FairPick()

    /// - Parameter name: one that would leave.
    func fits(_ size: Int, without name: String? = nil) -> Bool {
        let others = held.filter { $0.key != name }.values, small = FixedChoices.messagesUploadSmallBytes
        return others.count < FixedChoices.messagesUploadPlaces && (size <= small || others.allSatisfy { $0.item.size <= small })
    }

    func isWaiting(message: Int64, client: Data? = nil) -> Bool {
        waiting.contains { $0.message == message && (client == nil || $0.client == client) }
    }

    /// An upload that is on its row has its place, whatever else is held.
    mutating func hold(_ item: Item) {
        waiting.removeAll { $0.name == item.name }
        held[item.name] = Held(item: item, isOpen: true, by: held[item.name]?.by)
    }

    mutating func wait(_ item: Item) {
        guard held[item.name] == nil, !waiting.contains(where: { $0.name == item.name }) else { return }
        waiting.append(item)
    }

    /// Gives what is free to those that wait. Returns the names.
    mutating func grant() -> [String] {
        var granted: [String] = []
        while isReady {
            let fitting = waiting.filter { fits($0.size) }
            guard let index = pick.next(fitting.map(\.size)) else { break }
            let item = fitting[index]
            waiting.removeAll { $0.name == item.name }
            held[item.name] = Held(item: item, isOpen: false)
            granted.append(item.name)
        }
        return granted
    }

    /// A try begins, and has the place from any earlier one. False without a place.
    @discardableResult mutating func enter(_ name: String, by id: UUID) -> Bool {
        guard held[name] != nil else { return false }
        held[name]?.by = id
        return true
    }

    /// That try ended. The place stays with an open upload, or with what the try left (`keeps`). One
    /// that ends late takes nothing from the try after it. True when the place is free.
    mutating func leave(_ name: String, by id: UUID, keeps: Bool) -> Bool {
        guard let place = held[name], place.by == id else { return false }
        guard place.isOpen || keeps else {
            held[name] = nil
            return true
        }
        held[name]?.by = nil
        return false
    }

    mutating func askAnew() { waiting = [] }

    mutating func end(row: Int64) { held = held.filter { $0.value.item.row != row } }

    /// True when it held one.
    @discardableResult mutating func end(_ name: String) -> Bool {
        waiting.removeAll { $0.name == name }
        return held.removeValue(forKey: name) != nil
    }

    /// The place to take away so that one that waits fits. `idle`: those nobody is sending.
    func toGiveUp(among idle: Set<String>) -> Item? {
        let blocked = waiting.filter { !fits($0.size) }
        return held.values.map(\.item).filter { item in
            idle.contains(item.name) && blocked.contains { fits($0.size, without: item.name) }
        }.min { $0.row < $1.row }
    }
}

/// How far an open upload in parts got, as this launch has seen it.
struct UploadReach: Sendable {
    let serverID: String
    /// The most the server ever had.
    var bytes: Int
    /// `bytes` when a try was last counted.
    var counted: Int
    /// When the server ends it without a new part: as it named it, or as counted from a part since.
    var ends: UInt64
    /// The server puts it together, and wants no finalize before.
    var finalAfter: UInt64?

    /// The end after a part that was stored `now` and made it `bytes` of `size` (api §9 "Parts").
    static func end(bytes: Int, of size: Int, now: UInt64) -> UInt64 {
        let isMuch = bytes * FixedChoices.messagesPartsKeepShare >= size || bytes >= FixedChoices.messagesPartsKeepBytes
        return now + UInt64((isMuch ? FixedChoices.messagesPartsKeep : FixedChoices.messagesPartsKeepFew) * 1000)
    }
}
