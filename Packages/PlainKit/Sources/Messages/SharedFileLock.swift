import Foundation

/// The one way Plain takes a cross-process file lock (`flock`) on a file in the App Group
/// container. iOS kills a process that it suspends while it holds such a lock (RunningBoard
/// `0xdead10cc`, the owner's crash of 2026-12-15, TestFlight b81). So every hold runs under a
/// background assertion (`ProcessInfo.performExpiringActivity`) that starts BEFORE the lock is
/// taken and ends AFTER it is let go (docs/decisions.md, "No file lock across a suspension").
///
/// - The system refuses the assertion (the app's background time is out): the lock is not
///   taken (`.refused`). Callers treat that as they treat a lock timeout: the work stays owed.
/// - The assertion expires during a hold: the holder has `CountdownChoices.sharedLockExpiryGraceMs`
///   to let go by itself (holds are short: no await, no network, no photo decoding inside one);
///   after that the lock is dropped for it (`Hold.lostLock`), so the process is never suspended
///   with it.
///
/// `ProcessInfo.performExpiringActivity` rather than `UIApplication.beginBackgroundTask`: it works
/// the same in the app and in the extensions (which have no `UIApplication`), needs no UIKit in
/// this package and no port wired by each host. Its cost is one parked dispatch thread per hold.
public enum SharedFileLock {
    public enum Attempt {
        case locked(Hold)
        /// Another holder has it; nothing is held and the assertion is over.
        case busy
        /// No background time: nothing was tried and nothing is held.
        case refused
        /// `flock` failed with this `errno` (not contention); nothing is held.
        case failed(Int32)
    }

    public enum Try: Equatable {
        case locked
        /// Another holder has it; try again later under the same assertion.
        case busy
        /// The assertion ran out (or was ended): no lock may be taken under it.
        case expired
        case failed(Int32)
    }

    /// One background assertion over `fd`, and the lock once taken. One assertion covers every try
    /// of a wait (`tryLock()` again while `.busy`), so a wait costs one parked thread, not one per
    /// poll. `release()` lets go of the lock if it is held, then ends the assertion; it never
    /// closes the descriptor: the caller does that after `release()`.
    public final class Hold: @unchecked Sendable {
        public let fd: Int32
        private let mutex = NSLock()
        private var locked = false
        private var ended = false
        private var expired = false
        private var forced = false
        private var assertion: (any SharedLockAssertion)?
        private let letGo = DispatchSemaphore(value: 0)

        fileprivate init(fd: Int32) { self.fd = fd }

        /// True when the assertion ran out during the hold and the lock was dropped for the holder:
        /// what the lock protects must not be changed any more; leave it owed.
        public var lostLock: Bool { mutex.withLock { forced } }

        /// One nonblocking `flock(LOCK_EX | LOCK_NB)`, unless the assertion has run out.
        public func tryLock() -> Try {
            mutex.withLock { () -> Try in
                if locked { return .locked }
                if expired || ended { return .expired }
                while true {
                    if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                        locked = true
                        return .locked
                    }
                    let code = errno
                    if code == EINTR { continue }
                    return code == EWOULDBLOCK || code == EAGAIN ? .busy : .failed(code)
                }
            }
        }

        /// Lets go of the lock if held (once; later calls do nothing), then ends the assertion.
        public func release() {
            let assertion: (any SharedLockAssertion)? = mutex.withLock {
                guard !ended else { return nil }
                ended = true
                if locked && !forced { _ = flock(fd, LOCK_UN) }
                let a = self.assertion
                self.assertion = nil
                return a
            }
            letGo.signal()
            assertion?.end()
        }

        fileprivate func attach(_ assertion: any SharedLockAssertion) {
            mutex.withLock { self.assertion = assertion }
        }

        /// The assertion's time is out (any thread): no new lock; a held one gets its grace, then
        /// is dropped. A hold that never locked, or has let go, is left alone (its fd may be closed
        /// and reused by then).
        fileprivate func expire() {
            let holding = mutex.withLock { () -> Bool in
                expired = true
                return locked && !ended
            }
            guard holding else { return }
            let grace = DispatchTime.now() + .milliseconds(Int(CountdownChoices.sharedLockExpiryGraceMs))
            if letGo.wait(timeout: grace) == .timedOut {
                mutex.withLock {
                    if locked && !ended && !forced {
                        forced = true
                        _ = flock(fd, LOCK_UN)
                    }
                }
            }
        }
    }

    /// Starts the background assertion for locking `fd` (nothing is locked yet). Nil when the
    /// system gives no time: take no lock. Off the main thread: starting waits for the system.
    public static func begin(fd: Int32, reason: String) -> Hold? {
        let hold = Hold(fd: fd)
        guard let assertion = assertionPort.begin(name: reason, fd: fd, onExpire: { hold.expire() }) else {
            return nil
        }
        hold.attach(assertion)
        return hold
    }

    /// One try under its own assertion, begun first and ended at once unless the lock was taken.
    public static func tryLock(fd: Int32, reason: String) -> Attempt {
        guard let hold = begin(fd: fd, reason: reason) else { return .refused }
        switch hold.tryLock() {
        case .locked:
            return .locked(hold)
        case .busy:
            hold.release()
            return .busy
        case .expired:
            hold.release()
            return .refused
        case .failed(let code):
            hold.release()
            return .failed(code)
        }
    }

    /// Takes the lock on `fd` within `wait` (polling under one assertion, never blocking in the
    /// kernel), runs `body`, lets go. Nil when the lock was not had in time, the system gave no
    /// time, or `flock` failed. Synchronous: never call it on the main thread.
    public static func withLock<T>(fd: Int32, reason: String, wait: Duration, _ body: () throws -> T) rethrows -> T? {
        guard let hold = begin(fd: fd, reason: reason) else { return nil }
        defer { hold.release() }
        let deadline = ContinuousClock.now + wait
        while true {
            switch hold.tryLock() {
            case .locked:
                return try body()
            case .busy:
                guard ContinuousClock.now < deadline else { return nil }
                usleep(useconds_t(CountdownChoices.fileLockPollIntervalMs * 1000))
            case .expired, .failed:
                return nil
            }
        }
    }

    #if DEBUG
    /// Device proof only (`-PlainSuspendLockProbe raw`): holds the lock on `fd` for `seconds`
    /// WITHOUT an assertion, as every App Group lock did before this helper, so a suspension in the
    /// middle of it shows the 0xdead10cc kill. Never used by app code.
    public static func debugHoldWithoutAssertion(fd: Int32, seconds: UInt32) {
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return }
        sleep(seconds)
        _ = flock(fd, LOCK_UN)
    }
    #endif

    // MARK: Assertion port

    /// The source of background assertions: `ProcessInfo` in the app and the extensions; tests
    /// swap in a recorder (`withAssertionPort`).
    static var assertionPort: any SharedLockAssertionPort {
        portBox.mutex.withLock { portBox.port }
    }

    private final class PortBox: @unchecked Sendable {
        let mutex = NSLock()
        var port: any SharedLockAssertionPort = ProcessInfoAssertionPort()
    }
    private static let portBox = PortBox()

    #if DEBUG
    /// Test hook: runs `body` with `port` as the assertion source, then puts the real one back.
    static func withAssertionPort<T>(_ port: any SharedLockAssertionPort, _ body: () async throws -> T) async rethrows -> T {
        let previous = portBox.mutex.withLock { () -> any SharedLockAssertionPort in
            let p = portBox.port
            portBox.port = port
            return p
        }
        defer { portBox.mutex.withLock { portBox.port = previous } }
        return try await body()
    }
    #endif
}

/// Starts background assertions for `SharedFileLock`.
protocol SharedLockAssertionPort: Sendable {
    /// Nil when the system refuses. `onExpire` runs at most once, on any thread, when time is out;
    /// the assertion lasts until it returns or `end()` is called, whichever is later.
    /// `fd` is the descriptor about to be locked (tests use it to tell their own locks apart).
    func begin(name: String, fd: Int32, onExpire: @escaping @Sendable () -> Void) -> (any SharedLockAssertion)?
}

protocol SharedLockAssertion: AnyObject, Sendable {
    func end()
}

/// `ProcessInfo.performExpiringActivity`: its block is called once with `false` (the activity runs
/// until the block returns: it parks until `end()`), and once more with `true` if time runs out.
/// A first call with `true` is the system's refusal.
struct ProcessInfoAssertionPort: SharedLockAssertionPort {
    func begin(name: String, fd: Int32, onExpire: @escaping @Sendable () -> Void) -> (any SharedLockAssertion)? {
        let assertion = ExpiringActivityAssertion(onExpire: onExpire)
        #if os(macOS)
        // macOS (the package's `swift test`) never suspends a process: the activity just runs.
        DispatchQueue.global(qos: .utility).async { assertion.run() }
        #else
        ProcessInfo.processInfo.performExpiringActivity(withReason: name) { expired in
            if expired { assertion.expire() } else { assertion.run() }
        }
        #endif
        let start = DispatchTime.now() + .milliseconds(Int(CountdownChoices.sharedLockAssertionStartMs))
        if assertion.started.wait(timeout: start) == .timedOut { assertion.abandon() }
        return assertion.isRunning ? assertion : nil
    }
}

final class ExpiringActivityAssertion: SharedLockAssertion, @unchecked Sendable {
    private enum State { case starting, running, refused, ended, expired }
    private let mutex = NSLock()
    private var state = State.starting
    private var onExpire: (@Sendable () -> Void)?
    fileprivate let started = DispatchSemaphore(value: 0)
    private let finish = DispatchSemaphore(value: 0)

    init(onExpire: @escaping @Sendable () -> Void) { self.onExpire = onExpire }

    var isRunning: Bool { mutex.withLock { state == .running } }

    fileprivate func run() {
        let go = mutex.withLock { () -> Bool in
            guard state == .starting else { return false }
            state = .running
            return true
        }
        started.signal()
        guard go else { return }
        finish.wait()
    }

    fileprivate func expire() {
        let (refusedNow, handler) = mutex.withLock { () -> (Bool, (@Sendable () -> Void)?) in
            switch state {
            case .starting:
                state = .refused
                return (true, nil)
            case .running:
                state = .expired
                let h = onExpire
                onExpire = nil
                return (false, h)
            case .refused, .ended, .expired:
                return (false, nil)
            }
        }
        if refusedNow {
            started.signal()
            return
        }
        handler?()
        finish.signal()
    }

    fileprivate func abandon() {
        mutex.withLock { if state == .starting { state = .refused } }
    }

    func end() {
        let release = mutex.withLock { () -> Bool in
            guard state == .running else { return false }
            state = .ended
            onExpire = nil
            return true
        }
        if release { finish.signal() }
    }
}
