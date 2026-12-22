import Darwin
import Foundation
@testable import Messages
import MessagesCore
import Testing

/// 0xdead10cc (owner's crash, TestFlight b81): every App Group `flock` runs under a background
/// assertion begun before the lock and ended after it, on every path; no assertion, no lock;
/// at expiry the lock is let go in time; and no `flock` call exists outside `SharedFileLock`.
@Suite(.serialized, .timeLimit(.minutes(1))) struct SharedFileLockTests {
    /// Records each assertion for locks under `root` (others go to the real port, so suites running
    /// beside this one are untouched) and checks, at begin and at end, that no lock file under
    /// `root` is locked (the assertion starts before any lock and ends after every one is let go).
    final class RecordingPort: SharedLockAssertionPort, @unchecked Sendable {
        let root: String
        private let mutex = NSLock()
        private var _events: [String] = []
        private var _onExpire: [@Sendable () -> Void] = []
        private var _refuse = false
        var refuse: Bool {
            get { mutex.withLock { _refuse } }
            set { mutex.withLock { _refuse = newValue } }
        }
        let hub = AssertionHub()
        /// When set, the system's answer comes this long after the ask, from another queue.
        var startDelay: DispatchTimeInterval? {
            get { mutex.withLock { _startDelay } }
            set { mutex.withLock { _startDelay = newValue } }
        }
        private var _startDelay: DispatchTimeInterval?
        /// When set, the system's answer waits until `answerStarts()`, never on a clock.
        var manualStart: Bool {
            get { mutex.withLock { _manualStart } }
            set { mutex.withLock { _manualStart = newValue } }
        }
        private var _manualStart = false
        private var _unanswered: [@Sendable () -> Void] = []
        private var _asks = 0

        /// Answers every start asked so far (manual starts).
        func answerStarts() {
            let answers = mutex.withLock { () -> [@Sendable () -> Void] in
                defer { _unanswered.removeAll() }
                return _unanswered
            }
            for answer in answers { answer() }
        }
        var asks: Int { mutex.withLock { _asks } }

        init(root: URL) {
            self.root = root.resolvingSymlinksInPath().path
            hub.port = self
            hub.lingerMs = 0  // the linger has its own test

        }

        func start(
            name: String,
            onExpire: @escaping @Sendable () -> Void,
            completion: @escaping @Sendable ((any SharedLockAssertion)?) -> Void
        ) {
            let manual = mutex.withLock { () -> Bool in
                _asks += 1
                guard _manualStart else { return false }
                _unanswered.append { completion(self.begin(name: name, onExpire: onExpire)) }
                return true
            }
            if manual { return }
            if let delay = startDelay {
                DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
                    completion(self.begin(name: name, onExpire: onExpire))
                }
            } else {
                completion(begin(name: name, onExpire: onExpire))
            }
        }

        var events: [String] { mutex.withLock { _events } }
        var expiries: [@Sendable () -> Void] { mutex.withLock { _onExpire } }

        func port(for fd: Int32) -> any SharedLockAssertionPort {
            guard let path = Self.path(of: fd), path.hasPrefix(root) else { return ProcessInfoAssertionPort.shared }
            return self
        }

        func begin(name: String, onExpire: @escaping @Sendable () -> Void) -> (any SharedLockAssertion)? {
            if refuse {
                mutex.withLock { _events.append("refused") }
                return nil
            }
            let free = allFree()
            mutex.withLock {
                _events.append(free ? "begin" : "begin-while-locked")
                _onExpire.append(onExpire)
            }
            return Assertion(port: self)
        }

        /// Off where another assertion may hold a lock under `root` when this one ends (the races).
        var checkFreeAtEnd = true

        func ended() {
            let free = checkFreeAtEnd ? allFree() : true
            mutex.withLock { _events.append(free ? "end" : "end-while-locked") }
        }

        final class Assertion: SharedLockAssertion, @unchecked Sendable {
            let port: RecordingPort
            init(port: RecordingPort) { self.port = port }
            func end() { port.ended() }
        }

        func allFree() -> Bool {
            guard let walker = FileManager.default.enumerator(atPath: root) else { return true }
            for case let name as String in walker where name.hasSuffix(".lock") {
                if !Self.isFree(root + "/" + name) { return false }
            }
            return true
        }

        static func path(of fd: Int32) -> String? {
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(fd, F_GETPATH, &buffer) != -1 else { return nil }
            return URL(fileURLWithPath: String(cString: buffer)).resolvingSymlinksInPath().path
        }

        /// True when another open file can take the lock now (flock conflicts across open files,
        /// in one process too).
        static func isFree(_ path: String) -> Bool {
            let fd = open(path, O_RDWR | O_CLOEXEC)
            guard fd >= 0 else { return true }
            defer { close(fd) }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return false }
            _ = flock(fd, LOCK_UN)
            return true
        }
    }

    private func tempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "plain-sharedlock-\(name)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Every begin had the file free (taken before the lock), every end too (after it), and they pair.
    private func expectBalanced(_ events: [String], sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(!events.contains("begin-while-locked"), sourceLocation: sourceLocation)
        #expect(!events.contains("end-while-locked"), sourceLocation: sourceLocation)
        #expect(events.filter { $0 == "begin" }.count == events.filter { $0 == "end" }.count, "\(events)", sourceLocation: sourceLocation)
    }

    // MARK: Journal

    @Test func journalHoldsRunUnderAssertion() async throws {
        let dir = try tempDir("journal")
        defer { try? FileManager.default.removeItem(at: dir) }
        let port = RecordingPort(root: dir)
        try await SharedFileLock.withAssertionPort(port) {
            let journal = CountdownIntakeJournal(directory: dir)
            _ = try await journal.appendTap(accountTag: "a", key: "k", answer: .going, momentServerMs: 10_000_000, tappedWallMs: 10_000_000)
            _ = try await journal.snapshot(for: "a")
            _ = try await Task.detached { try journal.snapshotSync(for: "a") }.value
        }
        #expect(port.events.filter { $0 == "begin" }.count >= 3)
        expectBalanced(port.events)
    }

    @Test func journalRefusedTakesNoLockAndTimesOut() async throws {
        let dir = try tempDir("journal-refused")
        defer { try? FileManager.default.removeItem(at: dir) }
        let port = RecordingPort(root: dir)
        port.refuse = true
        let journal = CountdownIntakeJournal(directory: dir)
        await SharedFileLock.withAssertionPort(port) {
            do {
                _ = try await journal.snapshot(for: "a")
                Issue.record("snapshot ran without an assertion")
            } catch let failure as CountdownIntakeJournal.Failure {
                #expect(failure == .lockTimedOut)
            } catch {
                Issue.record("unexpected \(error)")
            }
        }
        #expect(port.events.contains("refused"))
        #expect(!port.events.contains("begin"))
        let lockPath = try #require(journal.lockURL).path
        #expect(RecordingPort.isFree(lockPath))
    }

    @Test func journalTimeoutEndsEveryAssertion() async throws {
        let dir = try tempDir("journal-timeout")
        defer { try? FileManager.default.removeItem(at: dir) }
        let journal = CountdownIntakeJournal(directory: dir)
        journal.setLockTimeoutMs(60)
        let lockURL = try #require(journal.lockURL)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let holder = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        try #require(holder >= 0)
        try #require(flock(holder, LOCK_EX | LOCK_NB) == 0)
        let port = RecordingPort(root: dir)
        await SharedFileLock.withAssertionPort(port) {
            await #expect(throws: CountdownIntakeJournal.Failure.lockTimedOut) {
                _ = try await journal.snapshot(for: "a")
            }
        }
        _ = flock(holder, LOCK_UN)
        close(holder)
        // One assertion for the whole wait (begun while the holder had the lock), not one per poll.
        let events = port.events
        #expect(events.filter { $0.hasPrefix("begin") }.count == 1, "\(events)")
        #expect(events.filter { $0.hasPrefix("end") }.count == 1, "\(events)")
    }

    // MARK: Record store

    @Test func recordStoreHoldsRunUnderAssertion() async throws {
        let dir = try tempDir("record")
        defer { try? FileManager.default.removeItem(at: dir) }
        let port = RecordingPort(root: dir)
        let store = SystemCountdownRecordStore(url: dir.appending(path: "countdowns.json"))
        try await SharedFileLock.withAssertionPort(port) {
            try await store.update { rev, _ in rev += 1 }
            _ = await store.readAll()
        }
        #expect(port.events.contains("begin"))
        expectBalanced(port.events)
    }

    @Test func recordStoreRefusedTakesNoLock() async throws {
        let dir = try tempDir("record-refused")
        defer { try? FileManager.default.removeItem(at: dir) }
        let port = RecordingPort(root: dir)
        port.refuse = true
        let store = SystemCountdownRecordStore(url: dir.appending(path: "countdowns.json"))
        await SharedFileLock.withAssertionPort(port) {
            await #expect(throws: SystemCountdownRecordStore.WriteError.lockTimedOut) {
                try await store.update { rev, _ in rev += 1 }
            }
        }
        #expect(port.events.contains("refused"))
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "countdowns.json").path))
    }

    /// The record lock dropped at expiry mid-update: the update writes nothing and reports a lock
    /// timeout (the write stays owed).
    @Test func recordStoreWritesNothingAfterALostLock() async throws {
        let dir = try tempDir("record-lost")
        defer { try? FileManager.default.removeItem(at: dir) }
        let port = RecordingPort(root: dir)
        let file = dir.appending(path: "countdowns.json")
        let store = SystemCountdownRecordStore(url: file)
        await SharedFileLock.withAssertionPort(port) {
            await #expect(throws: SystemCountdownRecordStore.WriteError.lockTimedOut) {
                try await store.update { rev, _ in
                    // The system's time runs out while the update holds the lock (it returns after the grace).
                    port.expiries.last?()
                    rev += 1
                }
            }
        }
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

        // MARK: Effect lock

    @Test func effectLockSuccessFailureCancellationAndRefusal() async throws {
        let dir = try tempDir("effect")
        defer { try? FileManager.default.removeItem(at: dir) }
        let port = RecordingPort(root: dir)
        let lock = CountdownEffectLock(lockDirectory: dir)
        struct Boom: Error {}
        try await SharedFileLock.withAssertionPort(port) {
            // Success.
            let value = try await lock.withLock(key: "a:k", deadlineMs: 2_000) { 7 }
            #expect(value == 7)
            // Failure inside the hold.
            await #expect(throws: Boom.self) {
                try await lock.withLock(key: "a:k", deadlineMs: 2_000) { () async throws -> Int in throw Boom() }
            }
            // Cancellation inside the hold.
            // Cancelled only once the op runs, so under the file lock and its assertion.
            let (inside, insideContinuation) = AsyncStream<Void>.makeStream()
            let task = Task {
                try await lock.withLock(key: "a:k", deadlineMs: 2_000) { () async throws -> Int in
                    insideContinuation.yield()
                    while !Task.isCancelled { await Task.yield() }
                    throw CancellationError()
                }
            }
            for await _ in inside { break }
            task.cancel()
            _ = await task.result
        }
        expectBalanced(port.events)
        #expect(port.events.filter { $0 == "begin" }.count == 3)

        port.refuse = true
        await SharedFileLock.withAssertionPort(port) {
            await #expect(throws: CountdownEffectLock.Failure.timedOut) {
                try await lock.withLock(key: "a:k", deadlineMs: 2_000) { 1 }
            }
        }
        #expect(port.events.last == "refused")
    }

    // MARK: Expiry

    /// The system says time is out mid-hold: a holder that lets go within the grace keeps its
    /// lock to the end; one that does not has it dropped, so the process is never suspended with it.
    @Test func expiryDropsALockHeldPastTheGrace() async throws {
        let dir = try tempDir("expiry")
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appending(path: "x.lock").path
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        try #require(fd >= 0)
        defer { close(fd) }
        let port = RecordingPort(root: dir)
        try await SharedFileLock.withAssertionPort(port) {
            guard case .locked(let hold) = SharedFileLock.tryLock(fd: fd, reason: "test") else {
                Issue.record("not locked")
                return
            }
            #expect(!RecordingPort.isFree(path))
            let expire = try #require(port.expiries.last)
            let started = ContinuousClock.now
            await Task.detached { expire() }.value
            #expect(ContinuousClock.now - started >= .milliseconds(Int64(CountdownChoices.sharedLockExpiryGraceMs) - 50))
            #expect(hold.lostLock)
            #expect(RecordingPort.isFree(path))
            hold.release()
        }
        // After expiry, no new lock is taken under that hold's assertion (a fresh try begins anew).
        expectBalanced(port.events)
    }

    @Test func expiryWaitsForAHolderThatLetsGoInTime() async throws {
        let dir = try tempDir("expiry-in-time")
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appending(path: "x.lock").path
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        try #require(fd >= 0)
        defer { close(fd) }
        let port = RecordingPort(root: dir)
        try await SharedFileLock.withAssertionPort(port) {
            guard case .locked(let hold) = SharedFileLock.tryLock(fd: fd, reason: "test") else {
                Issue.record("not locked")
                return
            }
            let expire = try #require(port.expiries.last)
            // Either order (expiry first or the release first) must end with the lock let go by its
            // holder, not dropped.
            let expiring = Task.detached { expire() }
            hold.release()
            await expiring.value
            #expect(!hold.lostLock)
        }
        expectBalanced(port.events)
    }

    /// Expiry during a wait that never got the lock (another holder has it) drops nothing: the
    /// other holder keeps its lock, and no lock is taken under the ran-out assertion.
    @Test func expiryDuringAWaitTouchesNoLock() async throws {
        let dir = try tempDir("expiry-wait")
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appending(path: "x.lock").path
        let other = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        try #require(other >= 0)
        defer { close(other) }
        try #require(flock(other, LOCK_EX | LOCK_NB) == 0)
        let fd = open(path, O_RDWR | O_CLOEXEC)
        try #require(fd >= 0)
        defer { close(fd) }
        let port = RecordingPort(root: dir)
        try await SharedFileLock.withAssertionPort(port) {
            let hold = SharedFileLock.begin(fd: fd, reason: "test")
            #expect(hold.tryLock() == .busy)
            let expire = try #require(port.expiries.last)
            await Task.detached { expire() }.value
            #expect(!hold.lostLock)
            #expect(!RecordingPort.isFree(path))
            _ = flock(other, LOCK_UN)
            #expect(hold.tryLock() == .expired)
            #expect(RecordingPort.isFree(path))
            hold.release()
        }
    }

    /// An effect op whose time runs out mid-op sees `holdIntact` turn false (it then starts no
    /// new reminder or card), and the file lock is free for the other process.
    @Test func effectOpSeesALostLock() async throws {
        let dir = try tempDir("effect-lost")
        defer { try? FileManager.default.removeItem(at: dir) }
        let port = RecordingPort(root: dir)
        let lock = CountdownEffectLock(lockDirectory: dir)
        let seen = try await SharedFileLock.withAssertionPort(port) {
            try await lock.withLock(key: "a:k", deadlineMs: 2_000) { () async throws -> (Bool, Bool) in
                let before = CountdownEffectLock.holdIntact
                guard let expire = port.expiries.last else { return (before, true) }
                await Task.detached { expire() }.value
                return (before, CountdownEffectLock.holdIntact)
            }
        }
        #expect(seen.0 == true)
        #expect(seen.1 == false)
        #expect(CountdownEffectLock.holdIntact)
        expectBalanced(port.events)
    }

    /// The real `ProcessInfo` assertion grants and ends cleanly in a test process.
    @Test func processInfoAssertionGrantsAndEnds() throws {
        let dir = try tempDir("real")
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appending(path: "x.lock").path
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        try #require(fd >= 0)
        defer { close(fd) }
        let ran = SharedFileLock.withLock(fd: fd, reason: "test", wait: .seconds(1)) { !RecordingPort.isFree(path) }
        #expect(ran == true)
        #expect(RecordingPort.isFree(path))
    }

    // MARK: One shared assertion

    /// 200 holds at once (each on its own file) share one assertion: one begin, one end, and no
    /// thread parked per hold (the f9 starvation the per-hold assertion caused).
    @Test func manyConcurrentHoldsShareOneAssertion() async throws {
        let dir = try tempDir("many")
        defer { try? FileManager.default.removeItem(at: dir) }
        let port = RecordingPort(root: dir)
        let fds: [Int32] = (0..<200).map { open(dir.appending(path: "f\($0).lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600) }
        defer { for fd in fds { close(fd) } }
        try #require(fds.allSatisfy { $0 >= 0 })
        let first = try await SharedFileLock.withAssertionPort(port) { () async throws -> SharedFileLock.Hold in
            // One hold open first, so every other joins the running assertion.
            let first = SharedFileLock.begin(fd: fds[0], reason: "test")
            await withTaskGroup(of: Bool.self) { group in
                for fd in fds.dropFirst() {
                    group.addTask {
                        await Task.detached {
                            let hold = SharedFileLock.begin(fd: fd, reason: "test")
                            defer { hold.release() }
                            return hold.tryLock() == .locked
                        }.value
                    }
                }
                for await ok in group { #expect(ok) }
            }
            return first
        }
        first.release()
        #expect(port.events.filter { $0.hasPrefix("begin") }.count == 1, "\(port.events.count) events")
        #expect(port.events.filter { $0.hasPrefix("end") }.count == 1)
        expectBalanced(port.events)
    }

    /// The last release against a new join, over and over: every assertion that began ends once,
    /// never while a lock is held, and every hold got its lock.
    @Test func lastReleaseAgainstJoin() async throws {
        let dir = try tempDir("race")
        defer { try? FileManager.default.removeItem(at: dir) }
        let port = RecordingPort(root: dir)
        port.checkFreeAtEnd = false  // a new assertion may lock while the last one is ending
        let fds: [Int32] = (0..<8).map { open(dir.appending(path: "r\($0).lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600) }
        defer { for fd in fds { close(fd) } }
        await SharedFileLock.withAssertionPort(port) {
            await withTaskGroup(of: Void.self) { group in
                for fd in fds {
                    group.addTask {
                        await Task.detached {
                            for _ in 0..<200 {
                                let hold = SharedFileLock.begin(fd: fd, reason: "test")
                                // Another thread's start may be in flight: busy until it answers.
                                var result = hold.tryLock()
                                let deadline = ContinuousClock.now + .seconds(5)
                                while result == .busy, ContinuousClock.now < deadline {
                                    sched_yield()
                                    result = hold.tryLock()
                                }
                                #expect(result == .locked)
                                hold.release()
                            }
                        }.value
                    }
                }
            }
        }
        expectBalanced(port.events)
    }

    /// Expiry against a join and a release after expiry: holds of the expired assertion lose
    /// their lock and take no new one; a hold begun after it gets a fresh assertion that works;
    /// an old hold's late release does not end the new one; with no time left, a begin is refused.
    @Test func expiryJoinsAndReleases() async throws {
        let dir = try tempDir("expiry-race")
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appending(path: "a.lock").path, b = dir.appending(path: "b.lock").path
        let fdA = open(a, O_RDWR | O_CREAT | O_CLOEXEC, 0o600), fdB = open(b, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        defer { close(fdA); close(fdB) }
        let port = RecordingPort(root: dir)
        port.checkFreeAtEnd = false  // the expired assertion ends while the fresh one holds b
        try await SharedFileLock.withAssertionPort(port) {
            let old = SharedFileLock.begin(fd: fdA, reason: "test")
            #expect(old.tryLock() == .locked)
            let waiting = SharedFileLock.begin(fd: fdB, reason: "test")  // joined, not locked
            let expire = try #require(port.expiries.last)
            await Task.detached { expire() }.value
            #expect(old.lostLock)
            #expect(RecordingPort.isFree(a))
            #expect(waiting.tryLock() == .expired)
            // A fresh assertion for a new hold, while the expired one's holds are still open.
            let fresh = SharedFileLock.begin(fd: fdB, reason: "test")
            #expect(fresh.tryLock() == .locked)
            old.release()
            waiting.release()
            #expect(!RecordingPort.isFree(b))
            // The expired assertion ended with its last hold; the fresh one still runs.
            #expect(port.events.filter { $0.hasPrefix("end") }.count == 1)
            fresh.release()
            #expect(RecordingPort.isFree(b))
            // Refusal while another assertion has expired.
            let next = SharedFileLock.begin(fd: fdA, reason: "test")
            let expireNext = try #require(port.expiries.last)
            await Task.detached { expireNext() }.value
            port.refuse = true
            let refusedTry = SharedFileLock.tryLock(fd: fdB, reason: "test")
            guard case .refused = refusedTry else {
                Issue.record("not refused: \(refusedTry)")
                return
            }
            next.release()
        }
        #expect(port.events.filter { $0 == "begin" }.count == 3, "\(port.events)")
        #expect(port.events.contains("refused"))
        #expect(!port.events.contains("end-while-locked"))
    }

    /// At expiry every hold stops taking locks at once: while A sits out its grace, B (joined,
    /// polling a free file) gets `.expired`, never `.locked`.
    @Test func expiryStopsEveryHoldBeforeAnyGrace() async throws {
        let dir = try tempDir("two-pass")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fdA = open(dir.appending(path: "a.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        let fdB = open(dir.appending(path: "b.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        defer { close(fdA); close(fdB) }
        let port = RecordingPort(root: dir)
        try await SharedFileLock.withAssertionPort(port) {
            let a = SharedFileLock.begin(fd: fdA, reason: "test")
            defer { a.release() }
            try #require(a.tryLock() == .locked)
            let b = SharedFileLock.begin(fd: fdB, reason: "test")
            defer { b.release() }
            let expire = try #require(port.expiries.last)
            let expiring = Task.detached { expire() }
            // The first pass reaches both holds before any grace runs.
            let deadline = ContinuousClock.now + .seconds(5)
            while !(a.isExpired && b.isExpired), ContinuousClock.now < deadline { await Task.yield() }
            try #require(a.isExpired && b.isExpired)
            // B was stopped before A's grace began (marking is the first pass), so from here on it
            // can never lock, whether A's grace is still running or not.
            #expect(b.tryLock() == .expired)
            await expiring.value
            #expect(a.lostLock)
            #expect(b.tryLock() == .expired)
            #expect(RecordingPort.isFree(dir.appending(path: "b.lock").path))
        }
    }

        // MARK: A start that comes late

    /// 64 async waiters while the system's answer takes 700 ms (inside the start's own bound,
    /// `sharedLockAssertionStartMs`): nobody is parked on the start, all are served by one
    /// assertion (the f9 pool starvation on iOS, where the start needs a pool thread).
    @Test func slowStartServesEveryWaiter() async throws {
        let dir = try tempDir("slow-start")
        defer { try? FileManager.default.removeItem(at: dir) }
        let port = RecordingPort(root: dir)
        port.startDelay = .milliseconds(700)
        let lock = CountdownEffectLock(lockDirectory: dir)
        let served = await SharedFileLock.withAssertionPort(port) {
            await withTaskGroup(of: Bool.self) { group in
                for index in 0..<64 {
                    group.addTask {
                        (try? await lock.withLock(key: "a:k\(index)", deadlineMs: 10_000) { true }) ?? false
                    }
                }
                var count = 0
                for await ok in group where ok { count += 1 }
                return count
            }
        }
        #expect(served == 64)
        #expect(port.asks == 1)
        expectBalanced(port.events)
    }

    /// A slow start never uses up the lock deadline: with a deadline already passed (0 ms), the
    /// journal and the effect lock still get their lock when the assertion's start answers, however
    /// late. No clock decides it: each start answers only once its waiter is parked on it.
    @Test func slowStartDoesNotUseUpTheLockDeadline() async throws {
        let dir = try tempDir("short-deadline")
        defer { try? FileManager.default.removeItem(at: dir) }
        let port = RecordingPort(root: dir)
        port.manualStart = true
        port.hub.onWaiterParked = { port.answerStarts() }
        let journal = CountdownIntakeJournal(directory: dir.appending(path: "j", directoryHint: .isDirectory))
        journal.setLockTimeoutMs(0)
        let lock = CountdownEffectLock(lockDirectory: dir.appending(path: "e", directoryHint: .isDirectory))
        try await SharedFileLock.withAssertionPort(port) {
            _ = try await journal.snapshot(for: "a")
            #expect(try await lock.withLock(key: "a:k", deadlineMs: 0) { 1 } == 1)
        }
        port.hub.onWaiterParked = nil
        #expect(port.asks == 2)
        expectBalanced(port.events)
    }

    /// A wait for a start that ended (cancelled) leaves its deadline timer behind; when that timer
    /// fires during a later wait of the same hold (or of a new hold at the freed one's address), it
    /// never ends the later wait: only the start's answer does. The start answers once both the
    /// timer has fired and the later wait is parked, in either order, so nothing hangs; when the
    /// timer fires during the later wait, the check runs in the timer's own callback, right after
    /// the hub has handled it.
    @Test func anEndedWaitsTimerNeverEndsALaterWait() async throws {
        final class Gate: @unchecked Sendable {
            let mutex = NSLock()
            var fired = false, parked = false, answered = false, checked = false, stolen = false
        }
        let dir = try tempDir("stale-timer")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fd = open(dir.appending(path: "x.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        defer { close(fd) }
        let port = RecordingPort(root: dir)
        port.manualStart = true
        await SharedFileLock.withAssertionPort(port) {
            let hold = SharedFileLock.begin(fd: fd, reason: "test")
            let (parked, parkedSignal) = AsyncStream<Void>.makeStream()
            port.hub.onWaiterParked = { parkedSignal.yield() }
            let first = Task { await port.hub.awaitAnswer(for: hold, deadline: ContinuousClock.now + .milliseconds(200)) }
            for await _ in parked { break }
            let gate = Gate()
            port.hub.onWaiterParked = {
                let answer = gate.mutex.withLock { () -> Bool in
                    gate.parked = true
                    guard gate.fired, !gate.answered else { return false }
                    gate.answered = true
                    return true
                }
                if answer { port.answerStarts() }
            }
            port.hub.onWaitDeadline = {
                let answer = gate.mutex.withLock { () -> Bool in
                    gate.fired = true
                    if gate.parked {
                        gate.checked = true
                        gate.stolen = !port.hub.isAwaitingAnswer(hold)
                    }
                    guard gate.parked, !gate.answered else { return false }
                    gate.answered = true
                    return true
                }
                if answer { port.answerStarts() }
            }
            first.cancel()
            await first.value
            await port.hub.awaitAnswer(for: hold, deadline: nil)
            #expect(gate.mutex.withLock { !gate.stolen })
            #expect(port.hub.standing(of: hold) == .joined)
            #expect(hold.tryLock() == .locked)
            hold.release()
            port.hub.onWaiterParked = nil
            port.hub.onWaitDeadline = nil
        }
        #expect(port.asks == 1)
        expectBalanced(port.events)
    }

    /// A start slower than its own bound: the waiters time out (the work stays owed, as for a busy
    /// lock), no thread is parked, and the late answer, with nobody left, is ended at once.
    @Test func startPastItsBoundTimesOutAndEndsLate() async throws {
        let dir = try tempDir("start-past-bound")
        defer { try? FileManager.default.removeItem(at: dir) }
        let port = RecordingPort(root: dir)
        port.startDelay = .milliseconds(Int(CountdownChoices.sharedLockAssertionStartMs) + 800)
        let lock = CountdownEffectLock(lockDirectory: dir)
        await SharedFileLock.withAssertionPort(port) {
            await #expect(throws: CountdownEffectLock.Failure.timedOut) {
                try await lock.withLock(key: "a:k", deadlineMs: 50) { 1 }
            }
            let deadline = ContinuousClock.now + .seconds(5)
            while port.events.filter({ $0.hasPrefix("end") }).isEmpty, ContinuousClock.now < deadline { await Task.yield() }
        }
        #expect(port.events == ["begin", "end"])
    }

    /// A start that answers after its only waiter gave up is ended at once: nothing leaks, and the
    /// next hold asks for a fresh one.
    @Test func lateStartWithNobodyLeftEnds() async throws {
        let dir = try tempDir("late-start")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fd = open(dir.appending(path: "x.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        defer { close(fd) }
        let port = RecordingPort(root: dir)
        port.startDelay = .milliseconds(200)
        await SharedFileLock.withAssertionPort(port) {
            let hold = SharedFileLock.begin(fd: fd, reason: "test")
            #expect(hold.tryLock() == .busy)  // still starting: busy, never refused
            hold.release()
            let deadline = ContinuousClock.now + .seconds(5)
            while port.events.filter({ $0.hasPrefix("end") }).isEmpty, ContinuousClock.now < deadline { await Task.yield() }
            #expect(port.events == ["begin", "end"])
            port.startDelay = nil
            let next = SharedFileLock.begin(fd: fd, reason: "test")
            #expect(next.tryLock() == .locked)
            next.release()
        }
        #expect(port.asks == 2)
        expectBalanced(port.events)
    }

    /// A refusal still refuses: every hold waiting for that start gets `.expired`, no lock.
    @Test func refusedStartRefusesItsWaiters() async throws {
        let dir = try tempDir("refused-start")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fds: [Int32] = (0..<4).map { open(dir.appending(path: "q\($0).lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600) }
        defer { for fd in fds { close(fd) } }
        let port = RecordingPort(root: dir)
        port.refuse = true
        port.startDelay = .milliseconds(100)
        await SharedFileLock.withAssertionPort(port) {
            let holds = fds.map { SharedFileLock.begin(fd: $0, reason: "test") }
            let deadline = ContinuousClock.now + .seconds(5)
            while holds.contains(where: { $0.tryLock() == .busy }), ContinuousClock.now < deadline { await Task.yield() }
            for hold in holds {
                #expect(hold.tryLock() == .expired)
                hold.release()
            }
        }
        #expect(port.asks == 1)
        #expect(port.events == ["refused"])
        #expect(port.allFree())
    }

        /// After the last release the assertion lingers: a lock taken within the linger reuses it
    /// (one start for a burst); once idle past the linger it ends.
    @Test func lingerSharesOneStartAcrossABurst() async throws {
        let dir = try tempDir("linger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fd = open(dir.appending(path: "x.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        defer { close(fd) }
        let port = RecordingPort(root: dir)
        port.hub.lingerMs = 300
        await SharedFileLock.withAssertionPort(port) {
            for _ in 0..<20 {
                let hold = SharedFileLock.begin(fd: fd, reason: "test")
                #expect(hold.tryLock() == .locked)
                hold.release()
            }
            #expect(port.asks == 1)
            #expect(port.events.filter { $0.hasPrefix("end") }.isEmpty)
            let deadline = ContinuousClock.now + .seconds(5)
            while port.events.filter({ $0.hasPrefix("end") }).isEmpty, ContinuousClock.now < deadline { await Task.yield() }
        }
        #expect(port.events == ["begin", "end"])
    }

        // MARK: Source check

    /// No `flock` call outside `SharedFileLock.swift` in the package sources, the app and the
    /// extensions: every App Group lock goes through the helper (and its assertion).
    @Test func noFlockOutsideTheHelper() throws {
        let repo = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../../..").standardizedFileURL
        let roots = ["Packages/PlainKit/Sources", "Plain", "PlainNotifications", "PlainShare", "PlainWidgets"]
        var offenders: [String] = []
        let fm = FileManager.default
        for root in roots {
            guard let walker = fm.enumerator(at: repo.appending(path: root), includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker where url.pathExtension == "swift" && url.lastPathComponent != "SharedFileLock.swift" {
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                    let code = line.components(separatedBy: "//").first ?? ""
                    if code.contains("flock(") || code.contains("lockf(") {
                        offenders.append("\(root)/\(url.lastPathComponent):\(index + 1)")
                    }
                }
            }
        }
        #expect(offenders.isEmpty, "flock outside SharedFileLock: \(offenders)")
        #expect(fm.fileExists(atPath: repo.appending(path: "Packages/PlainKit/Sources/Messages/SharedFileLock.swift").path))
    }
}
