import BrowserCore
import Foundation
import MessagesCore
import Synchronization

/// How many rows go in one page of a list read in order (the queue, the history log), or in one
/// upload to the history log. A page the link cut off is asked for smaller, since the same one would
/// be cut off again. The size stays for the run, so a reconnect does not pay for the whole page again.
final class PageSize: Sendable {
    /// From the whole page down.
    private let steps: [Int]
    private let current: Mutex<Int>
    /// For uploads, which share the way up with the texts: a cut-off goes straight to the smallest,
    /// and only one that arrived within this makes the next larger.
    private let quick: Duration?

    init(whole: Int, quick: Duration? = nil) {
        self.quick = quick
        steps = [whole] + FixedChoices.messagesSmallerPages.filter { $0 < whole }
        current = Mutex(whole)
    }

    var rows: Int { current.withLock { $0 } }

    /// `asked`, not the size of now: two reads cut off together count once.
    func wasCutOff(asked: Int) {
        let smaller = quick == nil ? steps.first { $0 < asked } ?? 1 : 1
        current.withLock { $0 = min($0, smaller) }
    }

    /// One step up when that page would come in time at the speed `rows` rows just had. One, since
    /// a few short rows say little of 200 others; on a good link the steps cost three quick pages.
    func arrived(rows: Int, after time: Duration) {
        guard rows > 0 else { return }
        current.withLock { size in
            guard let larger = steps.last(where: { $0 > size }),
                  quick.map({ time <= $0 }) ?? (time / rows * larger <= FixedChoices.messagesPageRoom)
            else { return }
            size = larger
        }
    }

    /// Whether `error` ended an answer for want of speed or of a steady link. No network at all, or
    /// a cancelled request, says nothing of the page's size.
    static func isCutOff(_ error: any Error) -> Bool {
        [.timedOut, .networkConnectionLost].contains((error as? URLError)?.code)
    }
}

/// Whether history has to start small: a POST was slow, or none large enough to tell has been timed on
/// this network yet. A quick one does not take a slow one back. Told once: the uploads find out by
/// themselves when the link is quick again.
final class LinkPace: Sendable {
    private enum Seen { case nothing, quick, slow }
    private let slow: Duration
    private let seen = Mutex(Seen.nothing)

    init(slow: Duration) { self.slow = slow }

    /// `time` nil: cut off.
    func posted(_ bytes: Int, in time: Duration?) {
        seen.withLock { seen in
            if time.map({ $0 > slow }) ?? true {
                seen = .slow
            } else if seen == .nothing, bytes >= FixedChoices.messagesQuickPostBytes {
                seen = .quick
            }
        }
    }

    /// Another network, or it may be another.
    func forget() { seen.withLock { $0 = .nothing } }

    func takeSlow() -> Bool {
        seen.withLock { seen in
            defer { seen = .quick }
            return seen != .quick
        }
    }
}

/// Single history records sent in the hour since the first.
struct HistorySingles {
    private var began: ContinuousClock.Instant?
    private var count = 0
    /// The link cut a small batch off: one record goes alone before the next.
    var isOneNext = false

    mutating func isSpent(at now: ContinuousClock.Instant) -> Bool {
        if let began, now - began >= .seconds(3_600) { self = HistorySingles() }
        return count >= FixedChoices.messagesHistorySingles
    }

    mutating func sent(at now: ContinuousClock.Instant) {
        if began == nil { began = now }
        count += 1
    }
}

/// An answer that is one page of a list.
protocol PagedAnswer: Decodable {
    var rowCount: Int { get }
}

extension Wire.QueuePage: PagedAnswer {
    var rowCount: Int { rows.count }
}

extension MessagesEngine.HistoryWire.Page: PagedAnswer {
    var rowCount: Int { records.count }
}
