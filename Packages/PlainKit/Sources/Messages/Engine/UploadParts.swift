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

/// One part is under way at a time, whichever upload it belongs to.
final class PartTurn: Sendable {
    private struct Line {
        var isTaken = false
        var waiting: [(id: UUID, turn: CheckedContinuation<Bool, Never>)] = []
    }
    private let line = Mutex(Line())

    /// Throws only when cancelled; then there is no turn to give.
    func take() async throws {
        let id = UUID()
        let isMine = await withTaskCancellationHandler {
            await withCheckedContinuation { turn in
                let now: Bool? = line.withLock { line in
                    if Task.isCancelled { return false }
                    guard line.isTaken else {
                        line.isTaken = true
                        return true
                    }
                    line.waiting.append((id, turn))
                    return nil
                }
                if let now { turn.resume(returning: now) }
            }
        } onCancel: {
            let left = line.withLock { line in
                line.waiting.firstIndex { $0.id == id }.map { line.waiting.remove(at: $0).turn }
            }
            left?.resume(returning: false)
        }
        guard isMine else { throw CancellationError() }
    }

    func give() {
        let next = line.withLock { line -> CheckedContinuation<Bool, Never>? in
            guard !line.waiting.isEmpty else {
                line.isTaken = false
                return nil
            }
            return line.waiting.removeFirst().turn
        }
        next?.resume(returning: true)
    }
}

/// How far an open upload in parts got, as this launch has seen it.
struct UploadReach: Sendable {
    let serverID: String
    /// The most the server ever had.
    var bytes: Int
    /// `bytes` when a try was last counted.
    var counted: Int
    /// When the server ends it without a new part.
    var ends: UInt64
}
