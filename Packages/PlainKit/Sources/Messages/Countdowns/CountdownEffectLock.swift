import Foundation
import MessagesCore

/// Per `(accountTag, key)` cooperative async effect lock paired with an optional timed cross-process
/// `flock` on an App Group lock file (plan §5.3; §13.3, §13.7). Lock-free at-once removals
/// (`CountdownWork.now`) never acquire this lock. Mirrors `MessagesSessionEndMark.withLock`: `flock`
/// belongs to the open fd (released by the kernel on crash) and all file I/O runs off the main thread.
public final class CountdownEffectLock: @unchecked Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case timedOut
        /// The cross-process lock file could not be opened or locked (`flock` non-retryable error).
        /// Ordinary ops must defer rather than running without the lock.
        case lockUnavailable
    }

    public static func lockKey(accountTag: String, key: String) -> String { "\(accountTag):\(key)" }

    /// The file lock the current op runs under (nil outside `withLock`, or with no lock directory).
    @TaskLocal static var currentHold: SharedFileLock.Hold?

    /// False once the current op's file lock was dropped for it (its background time ran out
    /// mid-op, `SharedFileLock`): the op must start no new Live Activity, which another process
    /// could then start too; the saved start intent leaves it owed for the next pass. Reminders need
    /// no check: a second add of the same request id replaces the first.
    public static var holdIntact: Bool { !(currentHold?.lostLock ?? false) }

    /// Lock key scoping account-wide delivered countdown notification cleanup on sign-out or
    /// account switch so it participates in `CountdownEffectLock` and `CountdownLockOrder`.
    public static func deliveredCleanupLockKey(accountTag: String) -> String {
        lockKey(accountTag: accountTag, key: "delivered-notifications")
    }

    private final class WaiterSlot: @unchecked Sendable {
        enum State {
            case pending, cancelledBeforeRegister, resolved
            case waiting(CheckedContinuation<Void, any Error>)
        }
        var state: State = .pending
        var timeoutTask: Task<Void, Never>?
    }

    #if DEBUG
    private final class HeldWaiterSlot: @unchecked Sendable {
        enum State {
            case pending, cancelledBeforeRegister, resolved
            case waiting(CheckedContinuation<Void, Never>)
        }
        var state: State = .pending
    }
    #endif

    private static let lockQueue = DispatchQueue(
        label: "plain.countdown.effect-lock",
        qos: .utility,
        attributes: .concurrent
    )

    private let lockDirectory: URL?
    private let mutex = NSLock()
    private var held = Set<String>()
    private var waiters: [String: [WaiterSlot]] = [:]
    #if DEBUG
    private var heldWaiters: [String: [HeldWaiterSlot]] = [:]
    #endif

    public init(lockDirectory: URL? = nil) { self.lockDirectory = lockDirectory }

    public func isLocked(key: String) -> Bool { mutex.withLock { held.contains(key) } }
    #if DEBUG
    func waiterCount(key: String) -> Int { mutex.withLock { waiters[key]?.count ?? 0 } }

    /// Test-only signal: returns immediately if `key` is already held in-process, otherwise
    /// suspends until `acquireInProcess` inserts `key` (or the calling task is cancelled).
    func waitUntilHeld(key: String) async {
        if mutex.withLock({ held.contains(key) }) { return }
        if Task.isCancelled { return }
        let slot = HeldWaiterSlot()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = mutex.withLock { () -> Bool in
                    if case .cancelledBeforeRegister = slot.state {
                        slot.state = .resolved
                        return true
                    }
                    if held.contains(key) {
                        slot.state = .resolved
                        return true
                    }
                    slot.state = .waiting(continuation)
                    heldWaiters[key, default: []].append(slot)
                    return false
                }
                if resumeNow {
                    continuation.resume()
                }
            }
        } onCancel: {
            let continuation = self.mutex.withLock { () -> CheckedContinuation<Void, Never>? in
                switch slot.state {
                case .pending:
                    slot.state = .cancelledBeforeRegister
                    return nil
                case .waiting(let cont):
                    slot.state = .resolved
                    if var list = self.heldWaiters[key] {
                        list.removeAll { $0 === slot }
                        self.heldWaiters[key] = list.isEmpty ? nil : list
                    }
                    return cont
                case .cancelledBeforeRegister, .resolved:
                    return nil
                }
            }
            continuation?.resume()
        }
    }

    private func drainHeldWaitersLocked(key: String) -> [CheckedContinuation<Void, Never>] {
        guard let slots = heldWaiters.removeValue(forKey: key) else { return [] }
        var continuations: [CheckedContinuation<Void, Never>] = []
        continuations.reserveCapacity(slots.count)
        for slot in slots {
            if case .waiting(let cont) = slot.state {
                slot.state = .resolved
                continuations.append(cont)
            }
        }
        return continuations
    }
    #endif

    public func withLock<T: Sendable>(
        key: String,
        deadlineMs: UInt64? = CountdownChoices.ordinaryEffectLockDeadlineMs,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        let deadline = deadlineMs.map { ContinuousClock.now + .milliseconds(Int64(clamping: $0)) }
        try await acquireInProcess(key: key, deadline: deadline)
        let hold: SharedFileLock.Hold?
        do {
            hold = try await acquireFileLock(key: key, deadline: deadline)
        } catch {
            releaseInProcess(key: key)
            throw error
        }
        #if DEBUG
        let nextLockLevels = CountdownLockOrder.recordAcquire(.effect)
        #endif
        let result: Result<T, any Error>
        do {
            #if DEBUG
            let value = try await Self.$currentHold.withValue(hold) {
                try await CountdownLockOrder.$heldLevels.withValue(nextLockLevels) {
                    try await operation()
                }
            }
            result = .success(value)
            #else
            result = .success(try await Self.$currentHold.withValue(hold) { try await operation() })
            #endif
        } catch {
            result = .failure(error)
        }
        #if DEBUG
        CountdownLockOrder.recordRelease(.effect)
        #endif
        if let hold { await Self.release(hold) }
        releaseInProcess(key: key)
        return try result.get()
    }

    // MARK: In-Process FIFO Async Lock

    private func acquireInProcess(key: String, deadline: ContinuousClock.Instant?) async throws {
        #if DEBUG
        CountdownLockMainThreadCheck.assertOffMainAndRecord(.effectLock)
        #endif
        try Task.checkCancellation()
        #if DEBUG
        let fastResult = mutex.withLock { () -> (inserted: Bool, heldWaiters: [CheckedContinuation<Void, Never>]) in
            let inserted = held.insert(key).inserted
            let pending = inserted ? drainHeldWaitersLocked(key: key) : []
            return (inserted, pending)
        }
        if fastResult.inserted {
            for cont in fastResult.heldWaiters { cont.resume() }
            return
        }
        #else
        if mutex.withLock({ held.insert(key).inserted }) { return }
        #endif
        if let deadline, ContinuousClock.now >= deadline { throw Failure.timedOut }

        let slot = WaiterSlot()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                #if DEBUG
                let outcome = mutex.withLock { () -> (immediate: Result<Void, any Error>?, heldWaiters: [CheckedContinuation<Void, Never>]) in
                    if case .cancelledBeforeRegister = slot.state {
                        slot.state = .resolved
                        return (.failure(CancellationError()), [])
                    }
                    if held.insert(key).inserted {
                        slot.state = .resolved
                        return (.success(()), drainHeldWaitersLocked(key: key))
                    }
                    if let deadline, ContinuousClock.now >= deadline {
                        slot.state = .resolved
                        return (.failure(Failure.timedOut), [])
                    }
                    slot.state = .waiting(continuation)
                    waiters[key, default: []].append(slot)
                    if let deadline {
                        let remaining = ContinuousClock.now.duration(to: deadline)
                        slot.timeoutTask = Task { [weak self] in
                            if remaining > .zero { try? await Task.sleep(for: remaining) }
                            guard !Task.isCancelled else { return }
                            self?.failWaiter(key: key, slot: slot, error: Failure.timedOut)
                        }
                    }
                    return (nil, [])
                }
                for cont in outcome.heldWaiters { cont.resume() }
                if let immediate = outcome.immediate { continuation.resume(with: immediate) }
                #else
                let immediate = mutex.withLock { () -> Result<Void, any Error>? in
                    if case .cancelledBeforeRegister = slot.state {
                        slot.state = .resolved
                        return .failure(CancellationError())
                    }
                    if held.insert(key).inserted {
                        slot.state = .resolved
                        return .success(())
                    }
                    if let deadline, ContinuousClock.now >= deadline {
                        slot.state = .resolved
                        return .failure(Failure.timedOut)
                    }
                    slot.state = .waiting(continuation)
                    waiters[key, default: []].append(slot)
                    if let deadline {
                        let remaining = ContinuousClock.now.duration(to: deadline)
                        slot.timeoutTask = Task { [weak self] in
                            if remaining > .zero { try? await Task.sleep(for: remaining) }
                            guard !Task.isCancelled else { return }
                            self?.failWaiter(key: key, slot: slot, error: Failure.timedOut)
                        }
                    }
                    return nil
                }
                if let immediate { continuation.resume(with: immediate) }
                #endif
            }
        } onCancel: {
            self.failWaiter(key: key, slot: slot, error: CancellationError(), beforeRegister: true)
        }
    }

    private func failWaiter(key: String, slot: WaiterSlot, error: any Error, beforeRegister: Bool = false) {
        let continuation = mutex.withLock { () -> CheckedContinuation<Void, any Error>? in
            switch slot.state {
            case .pending where beforeRegister:
                slot.state = .cancelledBeforeRegister
                return nil
            case .waiting(let cont):
                slot.state = .resolved
                slot.timeoutTask?.cancel()
                slot.timeoutTask = nil
                if var queue = waiters[key] {
                    queue.removeAll { $0 === slot }
                    waiters[key] = queue.isEmpty ? nil : queue
                }
                return cont
            default:
                return nil
            }
        }
        continuation?.resume(throwing: error)
    }

    private func releaseInProcess(key: String) {
        let next = mutex.withLock { () -> CheckedContinuation<Void, any Error>? in
            while var queue = waiters[key], !queue.isEmpty {
                let slot = queue.removeFirst()
                waiters[key] = queue.isEmpty ? nil : queue
                slot.timeoutTask?.cancel()
                slot.timeoutTask = nil
                if case .waiting(let cont) = slot.state {
                    slot.state = .resolved
                    return cont
                }
            }
            waiters[key] = nil
            held.remove(key)
            return nil
        }
        next?.resume()
    }

    // MARK: Cross-Process Timed `flock` (Off Cooperative Pool & Main Thread)

    private func acquireFileLock(key: String, deadline lockDeadline: ContinuousClock.Instant?) async throws -> SharedFileLock.Hold? {
        var deadline = lockDeadline
        guard let lockDirectory else { return nil }
        try Task.checkCancellation()
        let fileURL = lockDirectory.appending(path: Base64URL.encode(Crypto.sha256(Data(key.utf8)).raw.prefix(16)) + ".lock")
        let fd: Int32 = await withCheckedContinuation { continuation in
            Self.lockQueue.async {
                try? FileManager.default.createDirectory(at: lockDirectory, withIntermediateDirectories: true)
                let descriptor = open(fileURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
                #if os(iOS)
                if descriptor >= 0 {
                    try? FileManager.default.setAttributes(
                        [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: fileURL.path
                    )
                }
                #endif
                continuation.resume(returning: descriptor)
            }
        }
        guard fd >= 0 else { throw Failure.lockUnavailable }

        // A place in the shared background assertion over the whole wait and the op (SharedFileLock),
        // asked for before the first try. No background time counts as a timeout: the op is deferred and
        // retried, as for a busy lock. If the time runs out during the op, the file lock is dropped
        // for it after a short grace (the in-process gate stays held until the op ends) and
        // `holdIntact` turns false, so the op starts no new outside effect.
        // Never waits for the system: until the assertion runs, tries read as busy.
        let hold = SharedFileLock.begin(fd: fd, reason: "Plain countdown effect")
        let poll = Duration.milliseconds(Int64(clamping: CountdownChoices.fileLockPollIntervalMs))
        while true {
            if Task.isCancelled {
                await Self.release(hold)
                throw CancellationError()
            }
            let attempt: SharedFileLock.Try = await withCheckedContinuation { continuation in
                Self.lockQueue.async { continuation.resume(returning: hold.tryLock()) }
            }
            switch attempt {
            case .locked:
                return hold
            case .busy where hold.isStarting:
                // The shared assertion is still starting: resumed the moment it answers; the start
                // has its own bound and does not use up this lock's deadline.
                guard await hold.awaitStart(extending: &deadline) else {
                    await Self.release(hold)
                    throw Failure.timedOut
                }
                continue
            case .busy:
                break
            case .expired:
                await Self.release(hold)
                throw Failure.timedOut
            case .failed:
                await Self.release(hold)
                throw Failure.lockUnavailable
            }
            let remaining = deadline.map { ContinuousClock.now.duration(to: $0) }
            if let remaining, remaining <= .zero {
                await Self.release(hold)
                throw Failure.timedOut
            }
            do {
                try await Task.sleep(for: remaining.map { min($0, poll) } ?? poll)
            } catch {
                await Self.release(hold)
                throw error
            }
        }
    }

    private static func closeFD(_ fd: Int32) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Self.lockQueue.async {
                _ = close(fd)
                continuation.resume()
            }
        }
    }

    private static func release(_ hold: SharedFileLock.Hold) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Self.lockQueue.async {
                hold.release()
                _ = close(hold.fd)
                continuation.resume()
            }
        }
    }
}
