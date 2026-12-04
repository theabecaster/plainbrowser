// Step 2 backend (lane K), private to Backend/. Design section 3, "OperationCancellation".

import SQLite3
import Synchronization

/// The cancellation state of one database operation.
///
/// - `cancelled` is a latch: once set it stays set for the rest of the operation.
/// - `sqlite3_interrupt` runs under the same lock as `install`, `uninstall` and the suppression
///   counter, so once `uninstall` returns no cancel can reach the connection, and while
///   suppressed no interrupt fires at all.
/// - The connection outlives every operation, so the installed handle never dangles.
final class OperationCancellation: Sendable {
    private struct State {
        var cancelled = false
        var handle: UInt?
        var suppressed = 0
    }

    private let state = Mutex(State())
    /// Lets the per-statement check skip the lock while nothing was cancelled (the common case).
    private let latched = Atomic<Bool>(false)

    /// `onCancel`: any thread.
    func cancel() {
        state.withLock { state in
            state.cancelled = true
            latched.store(true, ordering: .releasing)
            if state.suppressed == 0, let handle = state.handle {
                sqlite3_interrupt(OpaquePointer(bitPattern: handle))
            }
        }
    }

    /// On the connection's queue, before the database is touched. Throws when the operation was
    /// cancelled before its turn.
    func install(_ connection: OpaquePointer) throws {
        try state.withLock { state in
            if state.cancelled { throw CancellationError() }
            state.handle = UInt(bitPattern: connection)
        }
    }

    func uninstall() {
        state.withLock { $0.handle = nil }
    }

    /// Statement checks ask this: cancelled and not suppressed.
    var interruptsNow: Bool {
        guard latched.load(ordering: .acquiring) else { return false }
        return state.withLock { $0.cancelled && $0.suppressed == 0 }
    }

    var isCancelled: Bool {
        latched.load(ordering: .acquiring)
    }

    /// GRDB's `ignoringCancellation`: the latch stays set, but no interrupt fires and no statement
    /// check throws inside `body`.
    func suppressingInterrupts<T>(_ body: () throws -> T) rethrows -> T {
        state.withLock { $0.suppressed += 1 }
        defer { state.withLock { $0.suppressed -= 1 } }
        return try body()
    }
}
