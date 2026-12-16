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
/// this package and no port wired by each host. Its block parks one dispatch thread while it runs,
/// so the process holds ONE such assertion at a time, shared by every hold (`AssertionHub`): the
/// first hold starts it, the others join it by a count, the last to leave ends it. Many waits at
/// once never use up the thread pool.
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

    /// A place in the process's shared background assertion for locking `fd`, and the lock once
    /// taken. It covers every try of a wait (`tryLock()` again while `.busy`). `release()` lets go
    /// of the lock if it is held, then leaves the assertion (the last to leave ends it); it never
    /// closes the descriptor: the caller does that after `release()`.
    public final class Hold: @unchecked Sendable {
        public let fd: Int32
        private let mutex = NSLock()
        private var locked = false
        private var ended = false
        private var expired = false
        private var forced = false
        private var place: (hub: AssertionHub, session: AssertionHub.Session)?
        private let letGo = DispatchSemaphore(value: 0)

        fileprivate init(fd: Int32) { self.fd = fd }

        /// True when the assertion ran out during the hold and the lock was dropped for the holder:
        /// what the lock protects must not be changed any more; leave it owed.
        public var lostLock: Bool { mutex.withLock { forced } }

        #if DEBUG
        /// Test hook: the shared assertion's expiry has reached this hold.
        var isExpired: Bool { mutex.withLock { expired } }
        #endif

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

        /// Lets go of the lock if held (once; later calls do nothing), then leaves the assertion.
        public func release() {
            let place: (hub: AssertionHub, session: AssertionHub.Session)? = mutex.withLock {
                guard !ended else { return nil }
                ended = true
                if locked && !forced { _ = flock(fd, LOCK_UN) }
                let p = self.place
                self.place = nil
                return p
            }
            letGo.signal()
            if let place { place.hub.leave(self, place.session) }
        }

        fileprivate func attach(_ hub: AssertionHub, _ session: AssertionHub.Session) {
            mutex.withLock { place = (hub, session) }
        }

        // At the shared assertion's expiry (any thread). A hold that never locked, or has let go,
        // is left alone (its fd may be closed and reused by then).
        /// First pass of an expiry: no new lock from now on. True when a lock is held.
        fileprivate func markExpired() -> Bool {
            mutex.withLock { () -> Bool in
                expired = true
                return locked && !ended
            }
        }

        /// Second pass: a held lock may be let go until `deadline`, then is dropped.
        fileprivate func dropAfterGrace(deadline: DispatchTime) {
            if letGo.wait(timeout: deadline) == .timedOut {
                mutex.withLock {
                    if locked && !ended && !forced {
                        forced = true
                        _ = flock(fd, LOCK_UN)
                    }
                }
            }
        }
    }

    /// Joins the process's background assertion for locking `fd` (nothing is locked yet),
    /// starting it if none runs. Nil when the system gives no time: take no lock. Off the main
    /// thread: a start waits for the system.
    public static func begin(fd: Int32, reason: String) -> Hold? {
        let hub = assertionPort.port(for: fd).hub
        let hold = Hold(fd: fd)
        guard let session = hub.join(hold, reason: reason) else { return nil }
        hold.attach(hub, session)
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
        var port: any SharedLockAssertionPort = ProcessInfoAssertionPort.shared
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

/// Starts background assertions for `SharedFileLock`, through its `hub`.
protocol SharedLockAssertionPort: AnyObject, Sendable {
    /// Nil when the system refuses. `onExpire` runs at most once, on any thread, when time is out;
    /// the assertion lasts until it returns or `end()` is called, whichever is later.
    func begin(name: String, onExpire: @escaping @Sendable () -> Void) -> (any SharedLockAssertion)?
    /// The one shared assertion of this port.
    var hub: AssertionHub { get }
    /// The port that serves a lock on `fd` (tests route their own files to themselves).
    func port(for fd: Int32) -> any SharedLockAssertionPort
}

extension SharedLockAssertionPort {
    func port(for fd: Int32) -> any SharedLockAssertionPort { self }
}

protocol SharedLockAssertion: AnyObject, Sendable {
    func end()
}

/// One background assertion at a time, shared by every hold. Under one condition lock: the first
/// hold starts it (others that arrive meanwhile wait for that same start, and are refused with it),
/// later holds join by a count, the last to leave ends it. At expiry every hold in it gets one
/// common grace, then loses its lock; that assertion takes no new holds, and the next hold asks the
/// system for a fresh one (refused if there is no time).
final class AssertionHub: @unchecked Sendable {
    final class Session: @unchecked Sendable {
        fileprivate var assertion: (any SharedLockAssertion)?
        fileprivate var holds: [ObjectIdentifier: SharedFileLock.Hold] = [:]
        fileprivate var expired = false
        fileprivate var ended = false
    }

    private let start: @Sendable (String, @escaping @Sendable () -> Void) -> (any SharedLockAssertion)?
    private let condition = NSCondition()
    private var current: Session?
    private var starting = false
    private var startCount = 0
    /// Waiters per start number (starts never overlap, so a waiter's start is the one after the
    /// count it saw), and whether each awaited start was refused, kept until its last waiter reads it.
    private var waitersByStart: [Int: Int] = [:]
    private var refusedByStart: [Int: Bool] = [:]

    init(start: @escaping @Sendable (String, @escaping @Sendable () -> Void) -> (any SharedLockAssertion)?) {
        self.start = start
    }

    func join(_ hold: SharedFileLock.Hold, reason: String) -> Session? {
        let id = ObjectIdentifier(hold)
        condition.lock()
        if starting {
            let awaited = startCount + 1
            waitersByStart[awaited, default: 0] += 1
            while starting { condition.wait() }
            let refused = refusedByStart[awaited] ?? false
            waitersByStart[awaited, default: 1] -= 1
            if waitersByStart[awaited] == 0 {
                waitersByStart[awaited] = nil
                refusedByStart[awaited] = nil
            }
            if refused {
                condition.unlock()
                return nil
            }
        }
        if let session = current, !session.expired, !session.ended {
            session.holds[id] = hold
            condition.unlock()
            return session
        }
        let session = Session()
        session.holds[id] = hold
        starting = true
        condition.unlock()
        let assertion = start(reason) { [weak self, session] in self?.expire(session) }
        condition.lock()
        starting = false
        startCount += 1
        if waitersByStart[startCount] != nil { refusedByStart[startCount] = assertion == nil }
        if let assertion {
            session.assertion = assertion
            if !session.expired { current = session }
        } else {
            session.holds.removeAll()
        }
        condition.broadcast()
        condition.unlock()
        return assertion == nil ? nil : session
    }

    func leave(_ hold: SharedFileLock.Hold, _ session: Session) {
        condition.lock()
        session.holds[ObjectIdentifier(hold)] = nil
        let end = session.holds.isEmpty && !session.ended && session.assertion != nil
        if end {
            session.ended = true
            if current === session { current = nil }
        }
        let assertion = end ? session.assertion : nil
        condition.unlock()
        assertion?.end()
    }

    private func expire(_ session: Session) {
        condition.lock()
        session.expired = true
        if current === session { current = nil }
        let holds = Array(session.holds.values)
        condition.unlock()
        // Every hold first stops taking locks, then all share one grace.
        let holding = holds.filter { $0.markExpired() }
        let deadline = DispatchTime.now() + .milliseconds(Int(CountdownChoices.sharedLockExpiryGraceMs))
        for hold in holding { hold.dropAfterGrace(deadline: deadline) }
    }
}

/// `ProcessInfo.performExpiringActivity`: its block is called once with `false` (the activity runs
/// until the block returns: it parks until `end()`), and once more with `true` if time runs out.
/// A first call with `true` is the system's refusal. On macOS (the package's `swift test`), which
/// has no expiring activity, `beginActivity` holds the process's background activity instead.
final class ProcessInfoAssertionPort: SharedLockAssertionPort, @unchecked Sendable {
    static let shared = ProcessInfoAssertionPort()
    let hub = AssertionHub(start: ProcessInfoAssertionPort.start)

    func begin(name: String, onExpire: @escaping @Sendable () -> Void) -> (any SharedLockAssertion)? {
        Self.start(name: name, onExpire: onExpire)
    }

    private static func start(name: String, onExpire: @escaping @Sendable () -> Void) -> (any SharedLockAssertion)? {
        #if os(macOS)
        return ActivityTokenAssertion(token: ProcessInfo.processInfo.beginActivity(options: [.background], reason: name))
        #else
        let assertion = ExpiringActivityAssertion(onExpire: onExpire)
        ProcessInfo.processInfo.performExpiringActivity(withReason: name) { expired in
            if expired { assertion.expire() } else { assertion.run() }
        }
        let start = DispatchTime.now() + .milliseconds(Int(CountdownChoices.sharedLockAssertionStartMs))
        if assertion.started.wait(timeout: start) == .timedOut { assertion.abandon() }
        return assertion.isRunning ? assertion : nil
        #endif
    }
}

#if os(macOS)
final class ActivityTokenAssertion: SharedLockAssertion, @unchecked Sendable {
    private let mutex = NSLock()
    private var token: (any NSObjectProtocol)?
    init(token: any NSObjectProtocol) { self.token = token }
    func end() {
        if let token = mutex.withLock({ () -> (any NSObjectProtocol)? in defer { self.token = nil }; return self.token }) {
            ProcessInfo.processInfo.endActivity(token)
        }
    }
}
#endif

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
