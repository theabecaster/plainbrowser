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
    /// `cutAt`: the rows asked for by the last page cut off since one arrived.
    private let large = Mutex<(cutAt: Int?, isNext: Bool)>((nil, false))

    /// Tries whose connection never came up, over the whole run.
    private let unreached = Mutex(0)

    init(whole: Int, quick: Duration? = nil) {
        self.quick = quick
        steps = [whole] + FixedChoices.messagesSmallerPages.filter { $0 < whole }
        current = Mutex(whole)
    }

    var rows: Int { current.withLock { $0 } }
    /// What was cut off can only be one large row: the next try gets the time such a row needs
    /// (`FixedChoices.messagesLargeRowSilence`), or it would be cut off for ever. Told by the second
    /// cut-off in a row: one alone is far more often a link that went silent for a moment, and the
    /// long wait would hold the texts after its return.
    var needsTime: Bool { large.withLock { $0.isNext } }

    var neverConnected: Int { unreached.withLock { $0 } }
    func hasNotConnected() { unreached.withLock { $0 += 1 } }

    /// `asked`, not the size of now: two reads cut off together count once. `bytes`: what the page
    /// was to have at most.
    func wasCutOff(asked: Int, bytes: Int? = nil) {
        large.withLock { large in
            let isSecond = large.cutAt.map { asked < $0 || asked == 1 } ?? false
            if isSecond, asked == 1 || (bytes ?? .max) <= FixedChoices.messagesFirstPageBytes { large.isNext = true }
            large.cutAt = min(large.cutAt ?? asked, asked)
        }
        let smaller = quick == nil ? steps.first { $0 < asked } ?? 1 : 1
        current.withLock { $0 = min($0, smaller) }
    }

    /// One step up when that page would come in time at the speed `rows` rows just had. One, since
    /// a few short rows say little of 200 others; on a good link the steps cost three quick pages.
    func arrived(rows: Int, after time: Duration) {
        large.withLock { $0 = (nil, false) }
        guard rows > 0 else { return }
        current.withLock { size in
            guard let larger = steps.last(where: { $0 > size }),
                  quick.map({ time <= $0 }) ?? (time / rows * larger <= FixedChoices.messagesPageRoom)
            else { return }
            size = larger
        }
    }

    /// In a cut-off's `userInfo`: the connection never came up, so nothing was asked and it says
    /// nothing of the page's size.
    static let neverConnectedKey = "PlainNeverConnected"

    static func isOfThePage(_ error: any Error) -> Bool {
        isCutOff(error) && (error as? URLError)?.userInfo[neverConnectedKey] == nil
    }

    /// Whether `error` ended an answer for want of speed or of a steady link. No network at all, or
    /// a cancelled request, says nothing of the page's size.
    static func isCutOff(_ error: any Error) -> Bool {
        [.timedOut, .networkConnectionLost].contains((error as? URLError)?.code)
    }
}

/// How many bytes a page of the queue or of the history log may have, by the speed the last one came
/// with: texts then show after seconds on a weak link, not after a page of 200. With nothing known
/// the first page is small, so a good link pays one request more. For the network, whichever account
/// is signed in.
final class PagePace: Sendable {
    /// The size one page asks for, and the network it was asked on.
    struct Ask: Sendable {
        /// Nil: a whole page.
        let bytes: Int?
        fileprivate let network: Int
    }

    private enum Seen {
        case nothing
        /// A whole page comes in time.
        case whole
        /// It may, but the page was too short to tell the round trip from the speed. This one surely
        /// comes in time.
        case unsure(bytes: Int)
        case slow(bytes: Int)
    }

    private struct State {
        var seen = Seen.nothing
        var at: ContinuousClock.Instant?
        /// Raised with each network: an answer to an older one says nothing of this one.
        var network = 0
        /// Bytes a second, the least the link can do, and bytes a row, by the last page.
        var last: (perSecond: Double, perRow: Double)?
    }

    private let now: @Sendable () -> ContinuousClock.Instant
    private let state = Mutex(State())

    init(now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) { self.now = now }

    private func seen(_ state: State) -> Seen {
        guard let at = state.at, now() - at < FixedChoices.messagesPageSpeedKept else { return .nothing }
        return state.seen
    }

    var queuePage: Ask { queuePage(rowsLeft: nil) }

    /// `rowsLeft`: how many rows wait at most, where a page told.
    func queuePage(rowsLeft: UInt64?) -> Ask {
        state.withLock { state in
            let bytes: Int? = switch seen(state) {
            case .nothing: FixedChoices.messagesFirstPageBytes
            case .whole: nil
            case .unsure(let bytes), .slow(let bytes): Self.withRest(bytes, rowsLeft: rowsLeft, perRow: state.last?.perRow)
            }
            return Ask(bytes: bytes, network: state.network)
        }
    }

    private static func withRest(_ bytes: Int, rowsLeft: UInt64?, perRow: Double?) -> Int {
        guard let rowsLeft, let perRow else { return bytes }
        let room = Double(bytes) * FixedChoices.messagesLastPageRoom
        return Double(rowsLeft) * perRow <= room ? Int(room) : bytes
    }

    /// Half of the queue's on a slow link, so a text waits half as long behind it. Else whole: the
    /// queue is read first, and a first page here that crawls or is cut off tells.
    var historyPage: Ask {
        state.withLock { state in
            var bytes: Int?
            if case .slow(let most) = seen(state) { bytes = max(most / 2, FixedChoices.messagesPageBytesLeast) }
            return Ask(bytes: bytes, network: state.network)
        }
    }

    var isSlow: Bool {
        state.withLock { state in
            if case .slow = seen(state) { return true }
            return false
        }
    }

    /// Whether the page after a small one comes within `bound`, so both can show as one. Never on a
    /// link known to be slow. Where one page cannot tell, what is left is reckoned with rows like the
    /// last page's, at the least speed.
    func nextComes(within bound: Duration, rowsLeft: UInt64) -> Bool {
        state.withLock { state in
            let most: Int
            switch seen(state) {
            case .whole: return true
            case .slow: return false
            case .nothing: most = FixedChoices.messagesFirstPageBytes
            case .unsure(let bytes): most = bytes
            }
            guard let last = state.last else { return false }
            return min(Double(rowsLeft) * last.perRow, Double(most)) / last.perSecond <= bound / .seconds(1)
        }
    }

    /// A page of `count` bytes came.
    func arrived(_ count: Int, rows: Int = 1, to ask: Ask, in time: AnswerTime) {
        let elapsed = max((time.wait + time.transfer) / .seconds(1), 0.001)
        state.withLock { state in
            guard ask.network == state.network, rows > 0 else { return }
            state.last = (Double(count) / elapsed, Double(count) / Double(rows))
        }
        // A page asked for smaller than that tells with half of what was asked.
        guard count >= min(FixedChoices.messagesPageSpeedBytes, (ask.bytes ?? .max) / 2) else { return }
        let whole = Double(FixedChoices.messagesWholePageBytes), room = FixedChoices.messagesSmallPageTime / .seconds(1)
        let wait = time.wait / .seconds(1), transfer = max(time.transfer / .seconds(1), 0.001)
        // The least the link can do. A TLS record shows its first byte with its last, so the wait may
        // hide all of a short page.
        let least = Double(count) / (wait + transfer)
        // The most: the wait was the round trip, as far as one is usual.
        let most = Double(count) / (transfer + max(0, wait - FixedChoices.messagesUsualRoundTrip / .seconds(1)))
        let bytes = max(Int(min(least * room, whole)), FixedChoices.messagesPageBytesLeast)
        state.withLock { state in
            guard ask.network == state.network else { return }
            var next = bytes, isSlow = most * room < whole
            // A link that was slow is believed step by step.
            if case .slow(let last) = seen(state) {
                next = min(bytes, (ask.bytes ?? last) * 4)
                isSlow = true
            }
            state.seen = next >= FixedChoices.messagesWholePageBytes ? .whole : isSlow ? .slow(bytes: next) : .unsure(bytes: next)
            state.at = now()
        }
    }

    func wasCutOff(_ ask: Ask) {
        state.withLock { state in
            guard ask.network == state.network else { return }
            state.seen = .slow(bytes: ask.bytes.map { max($0 / 2, FixedChoices.messagesPageBytesLeast) } ?? FixedChoices.messagesFirstPageBytes)
            state.at = now()
        }
    }

    /// Another network, or nobody watches whether it is.
    func forget() { state.withLock { $0 = State(network: $0.network + 1) } }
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

/// A page of the queue on its way.
struct QueuePageAsk: Sendable {
    let id = UUID()
    let after: UInt64
    let resets: Int
    let isSmall: Bool
    let page: Task<(Wire.QueuePage, isHere: ContinuousClock.Instant), any Error>
    let start: AnswerStart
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
