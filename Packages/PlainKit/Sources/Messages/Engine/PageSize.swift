import BrowserCore
import Foundation
import MessagesCore
import Synchronization

/// How many rows to ask for in one page of a list read in order (the queue, the history log). A
/// page the link cut off is asked for smaller, since the same one would be cut off again. The size
/// stays for the run, so a reconnect does not pay for the whole page again.
final class PageSize: Sendable {
    /// From the whole page down.
    private let steps: [Int]
    private let current: Mutex<Int>

    init(whole: Int) {
        steps = [whole] + FixedChoices.messagesSmallerPages.filter { $0 < whole }
        current = Mutex(whole)
    }

    var rows: Int { current.withLock { $0 } }

    /// `asked`, not the size of now: two reads cut off together count once.
    func wasCutOff(asked: Int) {
        let smaller = steps.first { $0 < asked } ?? 1
        current.withLock { $0 = min($0, smaller) }
    }

    /// One step up when that page would come in time at the speed `rows` rows just had. One, since
    /// a few short rows say little of 200 others; on a good link the steps cost three quick pages.
    func arrived(rows: Int, after time: Duration) {
        guard rows > 0 else { return }
        current.withLock { size in
            guard let larger = steps.last(where: { $0 > size }), time / rows * larger <= FixedChoices.messagesPageRoom else { return }
            size = larger
        }
    }

    /// Whether `error` ended an answer for want of speed or of a steady link. No network at all, or
    /// a cancelled request, says nothing of the page's size.
    static func isCutOff(_ error: any Error) -> Bool {
        [.timedOut, .networkConnectionLost].contains((error as? URLError)?.code)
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
