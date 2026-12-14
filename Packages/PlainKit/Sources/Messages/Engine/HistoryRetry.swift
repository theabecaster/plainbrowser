import BrowserCore
import Foundation
import PlainSQLite
import SQLite3

/// How a failed history write is retried (`FixedChoices.messagesHistoryRetryBackoff`): transient
/// errors back off along the ladder and stop after the last wait until the app comes back to the
/// foreground; terminal errors and a gone database file stop at once until the next start.
struct HistoryRetry: Sendable {
    enum Verdict: Equatable, Sendable {
        case retry(after: TimeInterval)
        case stop
    }

    private(set) var failures = 0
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

    /// One more failure: the wait before the next try, or `.stop` (terminal, or past the last wait
    /// of the ladder). Once stopped it stays stopped until `resumeInForeground()` (unless terminal).
    mutating func failed(_ error: (any Error)?, fileGone: Bool) -> Verdict {
        if stopped { return .stop }
        failures += 1
        let ladder = FixedChoices.messagesHistoryRetryBackoff
        let isTerminal = Self.isTerminal(error, fileGone: fileGone)
        if isTerminal || failures > ladder.count {
            stopped = true
            if isTerminal { terminal = true }
            return .stop
        }
        return .retry(after: ladder[failures - 1])
    }

    /// The app came back to the foreground: a stop after the last wait (an error that may pass)
    /// ends and the ladder starts over; a terminal stop stays.
    mutating func resumeInForeground() {
        guard stopped, !terminal else { return }
        stopped = false
        failures = 0
    }

    /// A history write went through: the ladder starts over (does not clear `stopped`).
    mutating func succeeded() {
        failures = 0
    }
}
