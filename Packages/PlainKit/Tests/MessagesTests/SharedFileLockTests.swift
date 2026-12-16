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
    /// beside this one are untouched) and checks, at begin and at end, that the file is not locked.
    final class RecordingPort: SharedLockAssertionPort, @unchecked Sendable {
        let root: String
        let real = ProcessInfoAssertionPort()
        private let mutex = NSLock()
        private var _events: [String] = []
        private var _onExpire: [@Sendable () -> Void] = []
        var refuse = false

        init(root: URL) { self.root = root.resolvingSymlinksInPath().path }

        var events: [String] { mutex.withLock { _events } }
        var expiries: [@Sendable () -> Void] { mutex.withLock { _onExpire } }

        func begin(name: String, fd: Int32, onExpire: @escaping @Sendable () -> Void) -> (any SharedLockAssertion)? {
            guard let path = Self.path(of: fd), path.hasPrefix(root) else {
                return real.begin(name: name, fd: fd, onExpire: onExpire)
            }
            let free = Self.isFree(path)
            if refuse {
                mutex.withLock { _events.append("refused") }
                return nil
            }
            mutex.withLock {
                _events.append(free ? "begin" : "begin-while-locked")
                _onExpire.append(onExpire)
            }
            return Assertion(port: self, path: path)
        }

        func ended(path: String) {
            let free = Self.isFree(path)
            mutex.withLock { _events.append(free ? "end" : "end-while-locked") }
        }

        final class Assertion: SharedLockAssertion, @unchecked Sendable {
            let port: RecordingPort
            let path: String
            init(port: RecordingPort, path: String) { self.port = port; self.path = path }
            func end() { port.ended(path: path) }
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
            guard fd >= 0 else { return false }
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
            let hold = try #require(SharedFileLock.begin(fd: fd, reason: "test"))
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
