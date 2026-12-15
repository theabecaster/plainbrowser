import BrowserCore
import Foundation
import PlainSQLite
import SQLite3

/// How failed history writes are retried (`FixedChoices.messagesHistoryRetryBackoff`): each pass
/// kind (read or flush) backs off along its own ladder with at most one retry timer pending at a
/// time, and stops both until the app returns to the foreground after the last wait; terminal
/// errors and a gone database file stop at once until the next start.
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

    init() {}

    /// SQLITE_IOERR_VNODE (6922): the file was removed or replaced under an open connection. A compound C macro that Swift does not import.
    private static let ioErrVnode: Int32 = SQLITE_IOERR | (27 << 8)

    /// Terminal: the store is closed or retired (`StoreRetired`, `DatabaseError` with primary code
    /// `SQLITE_MISUSE` from a closed connection), its file is gone, or SQLite says the file cannot
    /// be used again (`SQLITE_IOERR_VNODE`, `SQLITE_CANTOPEN`, `SQLITE_READONLY`, `SQLITE_NOTADB`,
    /// `SQLITE_CORRUPT`). Everything else (`SQLITE_BUSY`, `SQLITE_LOCKED`, `SQLITE_FULL`, an
    /// injected failure) may pass.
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

    /// One more failure for `pass`: a terminal error always stops until the next start; a transient
    /// failure returns `.waiting` when a timer for `pass` is already pending, otherwise returns the
    /// next wait and marks `pass` pending, or `.stop` past the last wait of the ladder.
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

    /// The retry timer for `pass` fired: clears its pending mark so another failure can advance the
    /// ladder and schedule the next wait.
    mutating func timerFired(_ pass: Pass) {
        pending.remove(pass)
    }

    /// The app came back to the foreground: pending marks clear (a timer may have been lost), and
    /// a non-terminal stop ends with both ladders reset; a terminal stop stays.
    mutating func resumeInForeground() {
        guard !terminal else { return }
        pending.removeAll()
        guard stopped else { return }
        stopped = false
        failures.removeAll()
    }

    /// A `pass` went through: that pass's ladder starts over (does not clear `stopped`).
    mutating func succeeded(_ pass: Pass) {
        failures.removeValue(forKey: pass)
    }
}

/// How a history read the server refused as too many (429) is tried again
/// (`FixedChoices.messagesHistoryReadLimitBackoff`): one timer at a time, each wait at least what
/// the server asked, and no more timers past the last wait until a read gets through or the app
/// comes back to the foreground. While a timer waits, other reads ask the server nothing, so the
/// read budget is not spent on refusals. Uploads (flush) never wait on it.
struct HistoryReadLimit: Sendable {
    private(set) var refusals = 0
    private(set) var pending = false

    init() {}

    /// A 429: the wait before the one retry; nil when a retry already waits or the ladder ran out.
    mutating func refused(retryAfter: TimeInterval?) -> TimeInterval? {
        if pending { return nil }
        let ladder = FixedChoices.messagesHistoryReadLimitBackoff
        guard refusals < ladder.count else { return nil }
        let wait = max(retryAfter ?? 0, ladder[refusals])
        refusals += 1
        pending = true
        return wait
    }

    /// The retry timer fired: its read may ask the server.
    mutating func timerFired() {
        pending = false
    }

    /// A read got to the log's head, or the app came back to the foreground: the ladder starts
    /// over. A waiting timer keeps waiting (the server asked for it).
    mutating func reset() {
        refusals = 0
    }
}
