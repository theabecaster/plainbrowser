import Foundation

/// The one way Plain takes a cross-process file lock (`flock`) on a file in the App Group
/// container. iOS kills a process that it suspends while it holds such a lock (RunningBoard
/// `0xdead10cc`, the owner's crash of 2026-12-15, TestFlight b81). So every hold runs under a
/// background assertion (`ProcessInfo.performExpiringActivity`) that starts BEFORE the lock is
/// taken and ends AFTER it is let go (docs/decisions.md, "No file lock across a suspension").
///
/// - The system refuses the assertion (the app's background time is out): the lock is not
///   taken. Callers treat that as they treat a lock timeout: the work stays owed.
/// - The assertion has not started yet: that is never a refusal; the lock reads as busy and the
///   caller polls within its own deadline, as for a lock another process holds.
/// - The assertion expires during a hold: the holder has `CountdownChoices.sharedLockExpiryGraceMs`
///   to let go by itself (holds are short: no await, no network, no photo decoding inside one);
///   after that the lock is dropped for it (`Hold.lostLock`), so the process is never suspended
///   with it.
///
/// `ProcessInfo.performExpiringActivity` rather than `UIApplication.beginBackgroundTask`: it works
/// the same in the app and in the extensions (which have no `UIApplication`), needs no UIKit in
/// this package and no port wired by each host. Its block runs on a pool thread and parks there
/// while the activity lasts, so the process runs ONE such assertion at a time, shared by every
/// hold (`AssertionHub`), and nobody waits on a thread for it to start.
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
    /// taken. Until the assertion runs, `tryLock()` answers `.busy`; a refused one answers
    /// `.expired`. It covers every try of a wait. `release()` lets go of the lock if it is held,
    /// then leaves the assertion (the last to leave ends it); it never closes the descriptor: the
    /// caller does that after `release()`.
    public final class Hold: @unchecked Sendable {
        public let fd: Int32
        fileprivate let hub: AssertionHub
        private let mutex = NSLock()
        private var locked = false
        private var ended = false
        private var expired = false
        private var forced = false
        private var joined = false
        /// The last `tryLock()` answered `.busy` because the assertion was still starting.
        private var lastBusyWasStart = false
        fileprivate var wasStarting: Bool { mutex.withLock { lastBusyWasStart } }
        private let letGo = DispatchSemaphore(value: 0)
        /// Where the hold stands in the hub; read and written only under the hub's lock.
        fileprivate var hubState: AssertionHub.HoldState = .none

        fileprivate init(fd: Int32, hub: AssertionHub) {
            self.fd = fd
            self.hub = hub
        }

        /// True when the assertion ran out during the hold and the lock was dropped for the holder:
        /// what the lock protects must not be changed any more; leave it owed.
        public var lostLock: Bool { mutex.withLock { forced } }

        #if DEBUG
        /// Test hook: the shared assertion's expiry has reached this hold.
        var isExpired: Bool { mutex.withLock { expired } }
        #endif

        /// One nonblocking `flock(LOCK_EX | LOCK_NB)` once the assertion runs: `.busy` while it has
        /// not started (or another holder has the lock), `.expired` when it was refused or ran out.
        public func tryLock() -> Try {
            let needsJoin = mutex.withLock { () -> Try? in
                if locked { return .locked }
                if expired || ended { return .expired }
                return joined ? nil : .busy
            }
            if needsJoin == .busy {
                switch hub.standing(of: self) {
                case .pending:
                    mutex.withLock { lastBusyWasStart = true }
                    return .busy
                case .refused: return .expired
                case .joined: mutex.withLock { joined = true }
                }
            } else if let needsJoin {
                return needsJoin
            }
            return mutex.withLock { () -> Try in
                lastBusyWasStart = false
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

        /// Lets go of the lock if held (once; later calls do nothing), then leaves the assertion
        /// (or stops waiting for it).
        public func release() {
            let first = mutex.withLock { () -> Bool in
                guard !ended else { return false }
                ended = true
                if locked && !forced { _ = flock(fd, LOCK_UN) }
                return true
            }
            guard first else { return }
            letGo.signal()
            hub.leave(self)
        }

        /// The last `tryLock()` answered `.busy` only because the assertion was still starting:
        /// `awaitStart(extending:)` then waits for its answer with no thread held.
        public var isStarting: Bool { wasStarting }

        /// Suspends until the assertion's start answers, bounded by its own
        /// `CountdownChoices.sharedLockAssertionStartMs`, never by the caller's lock deadline:
        /// `deadline` moves later by the time the start took. Then `tryLock()` again at once.
        /// False when the start did not answer within its bound (a timeout for the caller).
        public func awaitStart(extending deadline: inout ContinuousClock.Instant?) async -> Bool {
            let began = ContinuousClock.now
            let startBound = began + .milliseconds(Int64(CountdownChoices.sharedLockAssertionStartMs))
            await hub.awaitAnswer(for: self, deadline: startBound)
            if let lockDeadline = deadline { deadline = lockDeadline + (ContinuousClock.now - began) }
            return hub.standing(of: self) != .pending || Task.isCancelled
        }

        /// `awaitStart(extending:)` for a caller whose lock deadline is always set.
        public func awaitStart(extending deadline: inout ContinuousClock.Instant) async -> Bool {
            var optional: ContinuousClock.Instant? = deadline
            let answered = await awaitStart(extending: &optional)
            deadline = optional ?? deadline
            return answered
        }

        /// Spins briefly (well under a millisecond each) until the start answers, within the
        /// start's own bound, for synchronous callers (no continuation to suspend). `deadline` (the
        /// caller's lock deadline) moves later by the time spent. False when the start did not answer.
        fileprivate func spinForStart(extending deadline: inout ContinuousClock.Instant) -> Bool {
            let began = ContinuousClock.now
            let startBound = began + .milliseconds(Int64(CountdownChoices.sharedLockAssertionStartMs))
            while hub.standing(of: self) == .pending, ContinuousClock.now < startBound { usleep(50) }
            deadline = deadline + (ContinuousClock.now - began)
            return hub.standing(of: self) != .pending
        }

        /// First pass of an expiry: no new lock from now on. True when a lock is held.
        fileprivate func markExpired() -> Bool {
            mutex.withLock { () -> Bool in
                expired = true
                return locked && !ended
            }
        }

        /// Second pass: a held lock may be let go until `deadline`, then is dropped. A hold that
        /// never locked, or has let go, is left alone (its fd may be closed and reused by then).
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

    /// The hold a lock's owner works under, for checks right before each write the lock protects:
    /// a hold whose lock was dropped at expiry must write nothing more (the work stays owed).
    public final class CurrentHold: @unchecked Sendable {
        private let mutex = NSLock()
        private var hold: Hold?
        public init() {}
        public func set(_ hold: Hold?) { mutex.withLock { self.hold = hold } }
        /// False once the current hold lost its lock.
        public var intact: Bool { mutex.withLock { !(hold?.lostLock ?? false) } }
    }

    /// A place in the process's background assertion for locking `fd` (nothing is locked yet):
    /// it joins the running one, or asks the system for one without waiting for its answer.
    public static func begin(fd: Int32, reason: String) -> Hold {
        let hub = assertionPort.port(for: fd).hub
        let hold = Hold(fd: fd, hub: hub)
        hub.request(hold, reason: reason)
        return hold
    }

    /// One try, under its own place in the assertion. If the assertion is still starting it waits
    /// for that, within `CountdownChoices.sharedLockAssertionStartMs` (polling, never parked on
    /// the start). Off the main thread.
    public static func tryLock(fd: Int32, reason: String) -> Attempt {
        let hold = begin(fd: fd, reason: reason)
        var deadline = ContinuousClock.now
        var spun = false
        while true {
            switch hold.tryLock() {
            case .locked:
                return .locked(hold)
            case .busy where hold.wasStarting && !spun:
                // Still starting (a start is never a refusal): short spins within the start's own
                // bound, then one try at once.
                spun = true
                _ = hold.spinForStart(extending: &deadline)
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
    }

    /// Takes the lock on `fd` within `wait` (polling, never blocking in the kernel or on the
    /// assertion's start), runs `body`, lets go. Nil when the lock was not had in time, the system
    /// gave no time, or `flock` failed. Synchronous: never call it on the main thread.
    public static func withLock<T>(fd: Int32, reason: String, wait: Duration, _ body: () throws -> T) rethrows -> T? {
        let hold = begin(fd: fd, reason: reason)
        defer { hold.release() }
        var deadline = ContinuousClock.now + wait
        while true {
            switch hold.tryLock() {
            case .locked:
                return try body()
            case .busy:
                guard ContinuousClock.now < deadline else { return nil }
                if hold.wasStarting {
                    guard hold.spinForStart(extending: &deadline) else { return nil }
                } else {
                    usleep(useconds_t(CountdownChoices.fileLockPollIntervalMs * 1000))
                }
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
    /// Asks for an assertion without waiting: `completion` runs once, on any thread (perhaps before
    /// this returns), with the assertion, or nil when the system refused. `onExpire` runs at most
    /// once, when a granted assertion's time is out; it lasts until `onExpire` returns or `end()`
    /// is called, whichever is later.
    func start(
        name: String,
        onExpire: @escaping @Sendable () -> Void,
        completion: @escaping @Sendable ((any SharedLockAssertion)?) -> Void
    )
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

/// One background assertion at a time, shared by every hold, under one lock that nobody holds
/// while waiting. A hold joins the running assertion, or waits (polling) for the start in flight,
/// or asks for one; a start's answer joins every hold still waiting, or refuses them all, or, with
/// nobody left, ends at once. The last hold to leave ends it. At expiry every hold in it first stops
/// taking locks, then all share one grace before their locks are dropped; that assertion takes no
/// new holds, and the next hold asks the system for a fresh one.
final class AssertionHub: @unchecked Sendable {
    enum HoldState {
        case none, pending
        case joined(Session)
        case refused
    }

    enum Standing: Equatable { case pending, joined, refused }

    final class Session: @unchecked Sendable {
        fileprivate var assertion: (any SharedLockAssertion)?
        fileprivate var holds: [ObjectIdentifier: SharedFileLock.Hold] = [:]
        fileprivate var expired = false
        fileprivate var ended = false
        /// Bumped at each last leave: a linger timer ends the session only if no hold came since.
        fileprivate var lingerToken = 0
    }

    /// Set once, right after the port is made, before any hold.
    weak var port: (any SharedLockAssertionPort)?
    /// `CountdownChoices.sharedLockLingerMs`; tests set it before any hold (0: end at the last leave).
    var lingerMs = CountdownChoices.sharedLockLingerMs
    private let mutex = NSLock()
    private var current: Session?
    /// The session whose start is in flight, and the holds waiting for it.
    private var starting: Session?
    private var pending: [ObjectIdentifier: SharedFileLock.Hold] = [:]
    /// Async callers waiting for the start's answer, resumed the moment it comes (or when their
    /// hold leaves, their task is cancelled or their deadline passes). Each wait has its own token:
    /// its deadline timer and its cancellation resume that wait only. A timer outlives its wait,
    /// and a freed hold's `ObjectIdentifier` is reused by the next hold at the same address, so a
    /// timer keyed by the hold alone ended a later hold's wait early (a lock timeout with the
    /// start still on its way).
    private var answerWaiters: [ObjectIdentifier: AnswerWaiter] = [:]
    private var lastWaiterToken: UInt64 = 0

    private struct AnswerWaiter {
        let token: UInt64
        let continuation: CheckedContinuation<Void, Never>
    }

    #if DEBUG
    private var _onWaiterParked: (@Sendable () -> Void)?
    private var _onWaitDeadline: (@Sendable () -> Void)?
    /// Test hook: runs (outside the hub's lock) each time an async caller has started waiting for a
    /// start, its deadline timer set.
    var onWaiterParked: (@Sendable () -> Void)? {
        get { mutex.withLock { _onWaiterParked } }
        set { mutex.withLock { _onWaiterParked = newValue } }
    }
    /// Test hook: runs (outside the hub's lock) each time a wait's deadline timer has fired.
    var onWaitDeadline: (@Sendable () -> Void)? {
        get { mutex.withLock { _onWaitDeadline } }
        set { mutex.withLock { _onWaitDeadline = newValue } }
    }
    /// Test hook: an async caller is waiting for `hold`'s start.
    func isAwaitingAnswer(_ hold: SharedFileLock.Hold) -> Bool {
        mutex.withLock { answerWaiters[ObjectIdentifier(hold)] != nil }
    }
    #endif

    func request(_ hold: SharedFileLock.Hold, reason: String) {
        let id = ObjectIdentifier(hold)
        let toStart: Session? = mutex.withLock {
            if let session = current, !session.expired, !session.ended {
                session.holds[id] = hold
                hold.hubState = .joined(session)
                return nil
            }
            pending[id] = hold
            hold.hubState = .pending
            guard starting == nil else { return nil }
            let session = Session()
            starting = session
            return session
        }
        guard let session = toStart else { return }
        guard let port else {
            started(session, nil)
            return
        }
        port.start(
            name: reason,
            onExpire: { [weak self] in self?.expire(session) },
            completion: { [weak self] assertion in self?.started(session, assertion) }
        )
    }

    func standing(of hold: SharedFileLock.Hold) -> Standing {
        mutex.withLock {
            switch hold.hubState {
            case .joined: return .joined
            case .refused, .none: return .refused
            case .pending: return .pending
            }
        }
    }

    /// Suspends (no thread held) until the start `hold` waits for has answered, `deadline` has
    /// passed, or the task is cancelled. Returns at once when `hold` is not waiting for a start.
    func awaitAnswer(for hold: SharedFileLock.Hold, deadline: ContinuousClock.Instant?) async {
        let id = ObjectIdentifier(hold)
        let token = mutex.withLock { () -> UInt64 in
            lastWaiterToken &+= 1
            return lastWaiterToken
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                var displaced: AnswerWaiter?
                let resumeNow = mutex.withLock { () -> Bool in
                    guard case .pending = hold.hubState, !Task.isCancelled else { return true }
                    // One waiter per hold: a second one (never done by the callers) frees the first.
                    displaced = answerWaiters.updateValue(AnswerWaiter(token: token, continuation: continuation), forKey: id)
                    return false
                }
                displaced?.continuation.resume()
                if resumeNow {
                    continuation.resume()
                    return
                }
                if let deadline {
                    let left = ContinuousClock.now.duration(to: deadline)
                    let nanos = max(0, left.components.seconds * 1_000_000_000 + left.components.attoseconds / 1_000_000_000)
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .nanoseconds(Int(clamping: nanos))) { [weak self] in
                        self?.resumeWaiter(id, token: token)
                        #if DEBUG
                        self?.onWaitDeadline?()
                        #endif
                    }
                }
                #if DEBUG
                onWaiterParked?()
                #endif
            }
        } onCancel: {
            resumeWaiter(id, token: token)
        }
    }

    /// Resumes the wait `token` of the hold `id`, if that wait is still parked.
    private func resumeWaiter(_ id: ObjectIdentifier, token: UInt64) {
        mutex.withLock { () -> CheckedContinuation<Void, Never>? in
            guard answerWaiters[id]?.token == token else { return nil }
            return answerWaiters.removeValue(forKey: id)?.continuation
        }?.resume()
    }

    private func started(_ session: Session, _ assertion: (any SharedLockAssertion)?) {
        var toResume: [CheckedContinuation<Void, Never>] = []
        defer { for continuation in toResume { continuation.resume() } }
        let endNow: (any SharedLockAssertion)? = mutex.withLock {
            if starting === session { starting = nil }
            let waiting = pending
            pending.removeAll()
            for id in waiting.keys {
                if let waiter = answerWaiters.removeValue(forKey: id) { toResume.append(waiter.continuation) }
            }
            guard let assertion else {
                for hold in waiting.values { hold.hubState = .refused }
                return nil
            }
            session.assertion = assertion
            // A late start with nobody left (or one that already ran out) ends at once.
            guard !waiting.isEmpty, !session.expired else {
                for hold in waiting.values { hold.hubState = .refused }
                session.ended = true
                return assertion
            }
            for (id, hold) in waiting {
                session.holds[id] = hold
                hold.hubState = .joined(session)
            }
            current = session
            return nil
        }
        endNow?.end()
    }

    func leave(_ hold: SharedFileLock.Hold) {
        let id = ObjectIdentifier(hold)
        let endNow: (any SharedLockAssertion)? = mutex.withLock {
            switch hold.hubState {
            case .pending:
                pending[id] = nil
                hold.hubState = .none
                answerWaiters.removeValue(forKey: id)?.continuation.resume()
                return nil
            case .joined(let session):
                session.holds[id] = nil
                hold.hubState = .none
                guard session.holds.isEmpty, !session.ended else { return nil }
                // An expired one ends now; a running one lingers briefly, so a burst of locks
                // shares one start (each start costs a trip to the system).
                guard !session.expired, current === session, lingerMs > 0 else {
                    session.ended = true
                    if current === session { current = nil }
                    return session.assertion
                }
                session.lingerToken += 1
                let token = session.lingerToken
                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + .milliseconds(Int(lingerMs))
                ) { [weak self] in self?.endIfStillIdle(session, token: token) }
                return nil
            case .none, .refused:
                hold.hubState = .none
                return nil
            }
        }
        endNow?.end()
    }

    private func endIfStillIdle(_ session: Session, token: Int) {
        let endNow: (any SharedLockAssertion)? = mutex.withLock {
            guard session.holds.isEmpty, !session.ended, session.lingerToken == token else { return nil }
            session.ended = true
            if current === session { current = nil }
            return session.assertion
        }
        endNow?.end()
    }

    private func expire(_ session: Session) {
        let holds: [SharedFileLock.Hold] = mutex.withLock {
            session.expired = true
            if current === session { current = nil }
            // Lingering with no hold: over now (the activity ends when this handler returns).
            if session.holds.isEmpty { session.ended = true }
            return Array(session.holds.values)
        }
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
    let hub = AssertionHub()

    private init() { hub.port = self }

    func start(
        name: String,
        onExpire: @escaping @Sendable () -> Void,
        completion: @escaping @Sendable ((any SharedLockAssertion)?) -> Void
    ) {
        #if os(macOS)
        completion(ActivityTokenAssertion(token: ProcessInfo.processInfo.beginActivity(options: [.background], reason: name)))
        #else
        let assertion = ExpiringActivityAssertion(onExpire: onExpire, completion: completion)
        ProcessInfo.processInfo.performExpiringActivity(withReason: name) { expired in
            if expired { assertion.expire() } else { assertion.run() }
        }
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

/// One `performExpiringActivity` run: answers the hub from its block (granted when the block is
/// first called with `false`, refused when first called with `true`), then parks in the block
/// until `end()` or the expiry handler has run. Nobody waits for it to start.
final class ExpiringActivityAssertion: SharedLockAssertion, @unchecked Sendable {
    private enum State { case starting, running, refused, ended, expired }
    private let mutex = NSLock()
    private var state = State.starting
    private var onExpire: (@Sendable () -> Void)?
    private var completion: (@Sendable ((any SharedLockAssertion)?) -> Void)?
    private let finish = DispatchSemaphore(value: 0)

    init(onExpire: @escaping @Sendable () -> Void, completion: @escaping @Sendable ((any SharedLockAssertion)?) -> Void) {
        self.onExpire = onExpire
        self.completion = completion
    }

    fileprivate func run() {
        let answer = mutex.withLock { () -> (@Sendable ((any SharedLockAssertion)?) -> Void)? in
            guard state == .starting else { return nil }
            state = .running
            defer { completion = nil }
            return completion
        }
        guard let answer else { return }
        answer(self)
        finish.wait()
    }

    fileprivate func expire() {
        let (refusal, handler) = mutex.withLock { () -> ((@Sendable ((any SharedLockAssertion)?) -> Void)?, (@Sendable () -> Void)?) in
            switch state {
            case .starting:
                state = .refused
                defer { completion = nil }
                return (completion, nil)
            case .running:
                state = .expired
                let h = onExpire
                onExpire = nil
                return (nil, h)
            case .refused, .ended, .expired:
                return (nil, nil)
            }
        }
        if let refusal {
            refusal(nil)
            return
        }
        handler?()
        finish.signal()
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
