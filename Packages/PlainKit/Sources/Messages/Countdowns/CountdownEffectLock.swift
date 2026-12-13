import Darwin
import Foundation
import MessagesCore

/// Per `(accountTag, key)` cooperative async effect lock paired with an optional timed cross-process
/// `flock` on an App Group lock file (build/l2-design-plan.md §5.3; docs/research/chat-timer-plan.md
/// §13.3, §13.7). Lock-free at-once removals (`CountdownWork.now`) never acquire this lock.
///
/// Mirrors `MessagesSessionEndMark.withLock` in `MessagesSharedEnvironment.swift`: `flock` is owned
/// by the open file descriptor (released by the kernel on crash) and all file operations run off
/// the main thread on a detached utility executor.
public final class CountdownEffectLock: @unchecked Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case timedOut
    }

    /// Builds the per-account, per-countdown lock key (`accountTag:key`).
    public static func lockKey(accountTag: String, key: String) -> String {
        "\(accountTag):\(key)"
    }

    /// Deterministic lock file path `<directory>/<base64url(sha256(key)[0..<16])>.lock`.
    public static func lockFileURL(in directory: URL, for key: String) -> URL {
        let digest = Crypto.sha256(Data(key.utf8)).raw.prefix(16)
        return directory.appending(path: Base64URL.encode(digest) + ".lock")
    }

    private final class WaiterSlot: @unchecked Sendable {
        enum State {
            case pending
            case cancelledBeforeRegister
            case waiting(CheckedContinuation<Void, any Error>)
            case resolved
        }

        let id: UInt64
        var state: State = .pending
        var timeoutTask: Task<Void, Never>?

        init(id: UInt64) { self.id = id }
    }

    private let lockDirectory: URL?
    private let mutex = NSLock()
    private var held = Set<String>()
    private var waiters: [String: [WaiterSlot]] = [:]
    private var nextWaiterID: UInt64 = 1

    /// - Parameter lockDirectory: Optional directory for cross-process `flock` files (e.g.
    ///   `<appGroup>/countdowns/locks/`). When `nil`, enforces in-process exclusion only.
    public init(lockDirectory: URL? = nil) {
        self.lockDirectory = lockDirectory
    }

    /// True while `key` is currently held in-process.
    public func isLocked(key: String) -> Bool {
        mutex.withLock { held.contains(key) }
    }

    /// Acquires the lock for `key` (and its cross-process `flock` when configured), waiting at most
    /// `deadlineMs` milliseconds when non-nil, then executes `operation`. Throws `Failure.timedOut`
    /// if the deadline expires before both locks are held.
    public func withLock<T: Sendable>(
        key: String,
        deadlineMs: UInt64? = nil,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        let deadline: ContinuousClock.Instant? = deadlineMs.map { ContinuousClock.now + .milliseconds(Int64(clamping: $0)) }
        try await acquireInProcess(key: key, deadline: deadline)

        let fd: Int32?
        do {
            fd = try await acquireFileLock(key: key, deadline: deadline)
        } catch {
            releaseInProcess(key: key)
            throw error
        }

        do {
            let value = try await operation()
            if let fd { await Self.unlockAndClose(fd) }
            releaseInProcess(key: key)
            return value
        } catch {
            if let fd { await Self.unlockAndClose(fd) }
            releaseInProcess(key: key)
            throw error
        }
    }

    /// Convenience overload building the lock key from `(accountTag, key)`.
    public func withLock<T: Sendable>(
        accountTag: String,
        key: String,
        deadlineMs: UInt64? = nil,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        try await withLock(key: Self.lockKey(accountTag: accountTag, key: key), deadlineMs: deadlineMs, operation: operation)
    }

    // MARK: In-Process FIFO Async Lock

    private func acquireInProcess(key: String, deadline: ContinuousClock.Instant?) async throws {
        try Task.checkCancellation()

        let acquiredFast = mutex.withLock { () -> Bool in
            guard !held.contains(key) else { return false }
            held.insert(key)
            return true
        }
        if acquiredFast { return }

        if let deadline, ContinuousClock.now >= deadline {
            throw Failure.timedOut
        }

        let waiterID = mutex.withLock { () -> UInt64 in
            let id = nextWaiterID
            nextWaiterID &+= 1
            return id
        }
        let slot = WaiterSlot(id: waiterID)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Action {
                    case resumeSuccess
                    case resumeError(any Error)
                    case queued
                }
                let action = mutex.withLock { () -> Action in
                    if case .cancelledBeforeRegister = slot.state {
                        slot.state = .resolved
                        return .resumeError(CancellationError())
                    }
                    if !held.contains(key) {
                        held.insert(key)
                        slot.state = .resolved
                        return .resumeSuccess
                    }
                    if let deadline, ContinuousClock.now >= deadline {
                        slot.state = .resolved
                        return .resumeError(Failure.timedOut)
                    }
                    slot.state = .waiting(continuation)
                    waiters[key, default: []].append(slot)
                    if let deadline {
                        let remaining = ContinuousClock.now.duration(to: deadline)
                        let timeoutTask = Task { [weak self] in
                            if remaining > .zero {
                                try? await Task.sleep(for: remaining)
                            }
                            guard !Task.isCancelled else { return }
                            self?.failWaiter(key: key, slot: slot, error: Failure.timedOut)
                        }
                        slot.timeoutTask = timeoutTask
                    }
                    return .queued
                }
                switch action {
                case .resumeSuccess:
                    continuation.resume()
                case .resumeError(let error):
                    continuation.resume(throwing: error)
                case .queued:
                    break
                }
            }
        } onCancel: {
            self.cancelWaiter(key: key, slot: slot)
        }
    }

    private func cancelWaiter(key: String, slot: WaiterSlot) {
        let toResume = mutex.withLock { () -> CheckedContinuation<Void, any Error>? in
            switch slot.state {
            case .pending:
                slot.state = .cancelledBeforeRegister
                return nil
            case .waiting(let continuation):
                slot.state = .resolved
                slot.timeoutTask?.cancel()
                slot.timeoutTask = nil
                removeWaiterLocked(key: key, id: slot.id)
                return continuation
            case .cancelledBeforeRegister, .resolved:
                return nil
            }
        }
        toResume?.resume(throwing: CancellationError())
    }

    private func failWaiter(key: String, slot: WaiterSlot, error: any Error) {
        let toResume = mutex.withLock { () -> CheckedContinuation<Void, any Error>? in
            guard case .waiting(let continuation) = slot.state else { return nil }
            slot.state = .resolved
            slot.timeoutTask = nil
            removeWaiterLocked(key: key, id: slot.id)
            return continuation
        }
        toResume?.resume(throwing: error)
    }

    private func releaseInProcess(key: String) {
        let next = mutex.withLock { () -> CheckedContinuation<Void, any Error>? in
            guard var queue = waiters[key] else {
                held.remove(key)
                return nil
            }
            while !queue.isEmpty {
                let slot = queue.removeFirst()
                slot.timeoutTask?.cancel()
                slot.timeoutTask = nil
                if case .waiting(let continuation) = slot.state {
                    slot.state = .resolved
                    if queue.isEmpty {
                        waiters.removeValue(forKey: key)
                    } else {
                        waiters[key] = queue
                    }
                    return continuation
                }
            }
            waiters.removeValue(forKey: key)
            held.remove(key)
            return nil
        }
        next?.resume()
    }

    private func removeWaiterLocked(key: String, id: UInt64) {
        guard var queue = waiters[key] else { return }
        queue.removeAll { $0.id == id }
        if queue.isEmpty {
            waiters.removeValue(forKey: key)
        } else {
            waiters[key] = queue
        }
    }

    // MARK: Cross-Process Timed `flock` (Off Main Thread)

    private func acquireFileLock(key: String, deadline: ContinuousClock.Instant?) async throws -> Int32? {
        guard let lockDirectory else { return nil }
        let fileURL = Self.lockFileURL(in: lockDirectory, for: key)
        let fd = await Task.detached(priority: .utility) { () -> Int32 in
            try? FileManager.default.createDirectory(at: lockDirectory, withIntermediateDirectories: true)
            let descriptor = Darwin.open(fileURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            #if os(iOS)
            if descriptor >= 0 {
                try? FileManager.default.setAttributes(
                    [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                    ofItemAtPath: fileURL.path
                )
            }
            #endif
            return descriptor
        }.value
        guard fd >= 0 else { return nil }

        while true {
            let attempt = await Task.detached(priority: .utility) { () -> (acquired: Bool, retryable: Bool) in
                if Darwin.flock(fd, LOCK_EX | LOCK_NB) == 0 {
                    return (true, false)
                }
                let code = errno
                return (false, code == EWOULDBLOCK || code == EINTR)
            }.value
            if attempt.acquired { return fd }
            guard attempt.retryable else {
                await Self.closeOnly(fd)
                return nil
            }
            if let deadline, ContinuousClock.now >= deadline {
                await Self.closeOnly(fd)
                throw Failure.timedOut
            }
            let waitSlice: Duration
            if let deadline {
                let remaining = ContinuousClock.now.duration(to: deadline)
                if remaining <= .zero {
                    await Self.closeOnly(fd)
                    throw Failure.timedOut
                }
                waitSlice = remaining < .milliseconds(10) ? remaining : .milliseconds(10)
            } else {
                waitSlice = .milliseconds(10)
            }
            do {
                try await Task.sleep(for: waitSlice)
            } catch {
                await Self.closeOnly(fd)
                throw error
            }
        }
    }

    private static func unlockAndClose(_ fd: Int32) async {
        await Task.detached(priority: .utility) {
            _ = Darwin.flock(fd, LOCK_UN)
            _ = Darwin.close(fd)
        }.value
    }

    private static func closeOnly(_ fd: Int32) async {
        await Task.detached(priority: .utility) {
            _ = Darwin.close(fd)
        }.value
    }
}
