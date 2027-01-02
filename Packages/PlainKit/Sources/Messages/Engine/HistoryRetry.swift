import BrowserCore
import Foundation
import PlainSQLite
import SQLite3

/// Backoff for failed history writes (`FixedChoices.messagesHistoryRetryBackoff`): one ladder and
/// one timer per pass kind. After the last wait both stop until the app returns to the foreground;
/// a terminal error stops both until the next start.
struct HistoryRetry: Sendable {
    enum Pass: Hashable, Sendable {
        case read
        case flush
    }

    enum Verdict: Equatable, Sendable {
        case retry(after: TimeInterval)
        case waiting
        case stop
    }

    private(set) var failures: [Pass: Int] = [:]
    private(set) var pending: Set<Pass> = []
    private(set) var stopped = false
    private(set) var terminal = false
    var first = FirstHistoryRead()
    /// A stop holds for every pass, whatever timer still waits.
    var firstState: MessagesHistoryState {
        !first.isOwed ? .here : stopped || first.hasStopped ? .stopped : .coming
    }

    init() {}

    /// SQLITE_IOERR_VNODE (6922): the file was removed or replaced under an open connection. A
    /// compound C macro, which Swift does not import.
    private static let ioErrVnode: Int32 = SQLITE_IOERR | (27 << 8)

    /// The store is closed or retired, its file is gone, or SQLite says the file cannot be used
    /// again. Everything else (`SQLITE_BUSY`, `SQLITE_LOCKED`, `SQLITE_FULL`) may pass.
    static func isTerminal(_ error: (any Error)?, fileGone: Bool) -> Bool {
        if fileGone { return true }
        guard let error else { return false }
        if error is StoreRetired { return true }
        guard let dbError = error as? DatabaseError else { return false }
        if dbError.extendedResultCode == ioErrVnode { return true }
        switch dbError.resultCode {
        case SQLITE_MISUSE, SQLITE_CANTOPEN, SQLITE_READONLY, SQLITE_NOTADB, SQLITE_CORRUPT:
            return true
        default:
            return false
        }
    }

    /// `.waiting` when a timer for `pass` is already pending, else the next wait, or `.stop` past
    /// the ladder's last one.
    mutating func failed(_ error: (any Error)?, fileGone: Bool, pass: Pass) -> Verdict {
        if Self.isTerminal(error, fileGone: fileGone) {
            stopped = true
            terminal = true
            return .stop
        }
        if stopped { return .stop }
        if pending.contains(pass) { return .waiting }
        let count = failures[pass, default: 0] + 1
        failures[pass] = count
        let ladder = FixedChoices.messagesHistoryRetryBackoff
        if count > ladder.count {
            stopped = true
            return .stop
        }
        pending.insert(pass)
        return .retry(after: ladder[count - 1])
    }

    mutating func timerFired(_ pass: Pass) {
        pending.remove(pass)
    }

    /// Pending marks clear (a timer may have been lost), and a stop that is not terminal ends.
    mutating func resumeInForeground() {
        guard !terminal else { return }
        pending.removeAll()
        guard stopped else { return }
        stopped = false
        failures.removeAll()
    }

    /// Does not clear `stopped`.
    mutating func succeeded(_ pass: Pass) {
        failures.removeValue(forKey: pass)
    }
}

/// The first read of the account's log after this phone signed in: until it has reached the end, an
/// empty list or chat may only be one whose history is still to come.
struct FirstHistoryRead: Sendable {
    /// In `engine_value` from the enrollment's `history.resend-deletions` to the read's end. A phone
    /// enrolled by an older build has neither, and so owes nothing.
    static let key = "history.first"
    private(set) var isOwed = false
    /// The queue brings the chats: without its end, the log's end does not say that there are none.
    var hasQueue = false
    /// The last pass failed, and nothing tries again by itself before the next connect.
    private(set) var hasStopped = false

    init(isOwed: Bool = false) { self.isOwed = isOwed }

    static func isOwed(in db: Database) throws -> Bool {
        try db.engineValue("history.resend-deletions") != nil || db.engineValue(key) != nil
    }

    mutating func began() { hasStopped = false }
    mutating func stopped() { hasStopped = isOwed && hasQueue }
    mutating func ended() { (isOwed, hasStopped) = (false, false) }
}

/// Backoff for history reads refused with a 429 (`FixedChoices.messagesHistoryReadLimitBackoff`):
/// each wait at least what the server asked. While a timer waits, other reads ask the server
/// nothing, so the read budget is not spent on refusals. Uploads never wait on it.
struct HistoryReadLimit: Sendable {
    private(set) var refusals = 0
    private(set) var pending = false

    init() {}

    mutating func refused(retryAfter: TimeInterval?) -> TimeInterval? {
        if pending { return nil }
        let ladder = FixedChoices.messagesHistoryReadLimitBackoff
        guard refusals < ladder.count else { return nil }
        let wait = max(retryAfter ?? 0, ladder[refusals])
        refusals += 1
        pending = true
        return wait
    }

    mutating func timerFired() {
        pending = false
    }

    /// A read got to the log's head, or the app came back to the foreground. A waiting timer keeps
    /// waiting (the server asked for it).
    mutating func reset() {
        refusals = 0
    }
}
