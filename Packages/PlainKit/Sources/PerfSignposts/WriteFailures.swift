import Foundation
import os
import Synchronization

/// The one place a failed database write is made visible (disk full, an I/O error, a lock held too
/// long, corruption). Every write site either passes its error up or reports it here.
///
/// Privacy: only the site's name (a constant in the code) and the error's domain and code are
/// logged, never a value, a statement or a message's words. SQLite's errors carry their extended
/// result code.
///
/// See them: Console, subsystem `dev.abrahamgonzalez.plainbrowser`, category `writeFailure`; or the
/// `db.writeFailed` event in Instruments' os_signpost track.
public enum WriteFailures {
    static let log = Logger(subsystem: Signposts.subsystem, category: "writeFailure")
    static let event: StaticString = "db.writeFailed"
    private static let counter = Mutex(0)

    /// Reports a failed write at `site` (a short constant such as "messages.settle"). Cheap: one log
    /// line and one signpost event, only when a write failed.
    public static func note(_ site: StaticString, _ error: any Error) {
        // A cancelled task's write rolls back on purpose: not a failure.
        if error is CancellationError {
            log.debug("write cancelled at \(site, privacy: .public)")
            return
        }
        let nsError = error as NSError
        let domain = nsError.domain, code = nsError.code
        counter.withLock { $0 += 1 }
        log.error("write failed at \(site, privacy: .public): \(domain, privacy: .public) \(code, privacy: .public)")
        Signposts.signposter.emitEvent(event, "\(site, privacy: .public) \(domain, privacy: .public) \(code, privacy: .public)")
    }

    /// Failures reported since launch, for tests and debugging only.
    public static var count: Int { counter.withLock { $0 } }
}
