// The SQLite backend, private to Backend/. Design section 2, "Reader pool".

import Foundation
import Synchronization

/// Up to `maximumCount` reader connections, opened lazily.
///
/// Invariant: all cross-thread state is in `state`. Every continuation (or synchronous waiter) is
/// removed from the state under the lock and resumed outside it, so each is resumed exactly once.
final class ReaderPool: @unchecked Sendable {
    typealias Resumer = @Sendable (Result<SerialConnection, any Error>) -> Void

    private enum Waiter {
        /// Id issued; continuation not stored yet.
        case pending
        /// `onCancel` ran before the continuation was stored.
        case cancelledEarly
        case waiting(Resumer)
    }

    private struct State {
        var idle: [SerialConnection] = []
        /// Readers handed out, by identity, so memory release can mark them.
        var inUse: [ObjectIdentifier: SerialConnection] = [:]
        var opened = 0
        var opening = 0
        var waiters: [UInt64: Waiter] = [:]
        var order: [UInt64] = []
        var nextID: UInt64 = 0
        var nextIndex = 0
        var needsMemoryRelease: Set<ObjectIdentifier> = []
        var closed = false
    }

    private let state = Mutex(State())
    /// Every handle the pool may still hold outside `idle` and `inUse`: a reader opening, or one
    /// detached to be closed (by `close`, memory release or a release after close). Entered under
    /// the lock when the handle leaves the sets (or the open is reserved), left once its open or
    /// close finished. Every `close()` waits for it, so none returns while a handle is open.
    private let retiring = DispatchGroup()
    /// Test hook: runs right before a detached reader is closed.
    private let beforeRetiredClose: (@Sendable () -> Void)?
    let maximumCount: Int
    private let label: String
    private let openConnection: @Sendable () throws -> NativeConnection
    private let hops: HopCounter
    /// Test hook: runs between issuing a waiter id and registering its continuation.
    private let afterPendingIssued: (@Sendable (UInt64) async -> Void)?

    init(
        maximumCount: Int,
        label: String,
        hops: HopCounter,
        afterPendingIssued: (@Sendable (UInt64) async -> Void)? = nil,
        beforeRetiredClose: (@Sendable () -> Void)? = nil,
        open: @escaping @Sendable () throws -> NativeConnection
    ) {
        precondition(maximumCount > 0)
        self.maximumCount = maximumCount
        self.label = label
        self.afterPendingIssued = afterPendingIssued
        self.beforeRetiredClose = beforeRetiredClose
        self.hops = hops
        openConnection = open
    }

    // MARK: Acquire

    func acquire() async throws -> SerialConnection {
        enum First { case reader(SerialConnection), open, wait(UInt64) }
        let first: First = try state.withLock { state in
            if state.closed { throw DatabaseError.connectionIsClosed() }
            if let reader = state.idle.popLast() {
                state.inUse[ObjectIdentifier(reader)] = reader
                return .reader(reader)
            }
            if state.opened + state.opening < maximumCount {
                state.opening += 1
                retiring.enter()
                return .open
            }
            let id = state.nextID
            state.nextID += 1
            state.waiters[id] = .pending
            return .wait(id)
        }
        switch first {
        case .reader(let reader):
            return reader
        case .open:
            return try await withCheckedThrowingContinuation { continuation in
                startOpen { continuation.resume(with: $0) }
            }
        case .wait(let id):
            if let afterPendingIssued { await afterPendingIssued(id) }
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let resumer: Resumer = { continuation.resume(with: $0) }
                    enum Next { case resume(Result<SerialConnection, any Error>), open, parked }
                    // Re-check everything in one critical section: a reader may have been released
                    // or a slot freed since the id was issued.
                    let next: Next = state.withLock { state in
                        switch state.waiters[id] {
                        case .cancelledEarly:
                            state.waiters[id] = nil
                            return .resume(.failure(CancellationError()))
                        case .pending:
                            if state.closed {
                                state.waiters[id] = nil
                                return .resume(.failure(CancellationError()))
                            }
                            if let reader = state.idle.popLast() {
                                state.waiters[id] = nil
                                state.inUse[ObjectIdentifier(reader)] = reader
                                return .resume(.success(reader))
                            }
                            if state.opened + state.opening < maximumCount {
                                state.waiters[id] = nil
                                state.opening += 1
                                retiring.enter()
                                return .open
                            }
                            state.waiters[id] = .waiting(resumer)
                            state.order.append(id)
                            return .parked
                        case .waiting, nil:
                            preconditionFailure("reader waiter \(id) registered twice")
                        }
                    }
                    switch next {
                    case .resume(let result): continuation.resume(with: result)
                    case .open: startOpen(for: resumer)
                    case .parked: break
                    }
                }
            } onCancel: {
                let resumer: Resumer? = state.withLock { state in
                    switch state.waiters[id] {
                    case .pending:
                        state.waiters[id] = .cancelledEarly
                        return nil
                    case .waiting(let resumer):
                        state.waiters[id] = nil
                        state.order.removeAll { $0 == id }
                        return resumer
                    case .cancelledEarly, nil:
                        return nil
                    }
                }
                resumer?(.failure(CancellationError()))
            }
        }
    }

    /// The bootstrap path: blocks until a reader is free. There is no pending phase, because the
    /// waiter registers in the same critical section as the checks.
    func acquireSync() throws -> SerialConnection {
        final class Box: @unchecked Sendable {
            let semaphore = DispatchSemaphore(value: 0)
            var result: Result<SerialConnection, any Error>?
        }
        let box = Box()
        let resumer: Resumer = { result in
            box.result = result
            box.semaphore.signal()
        }
        enum First { case reader(SerialConnection), open, wait }
        let first: First = try state.withLock { state in
            if state.closed { throw DatabaseError.connectionIsClosed() }
            if let reader = state.idle.popLast() {
                state.inUse[ObjectIdentifier(reader)] = reader
                return .reader(reader)
            }
            if state.opened + state.opening < maximumCount {
                state.opening += 1
                retiring.enter()
                return .open
            }
            let id = state.nextID
            state.nextID += 1
            state.waiters[id] = .waiting(resumer)
            state.order.append(id)
            return .wait
        }
        switch first {
        case .reader(let reader): return reader
        case .open: startOpen(for: resumer)
        case .wait: break
        }
        box.semaphore.wait()
        return try box.result!.get()
    }

    /// Opens a reader for a reserved slot ("open finished" in the design).
    private func startOpen(for resumer: @escaping Resumer) {
        let index = state.withLock { state in
            state.nextIndex += 1
            return state.nextIndex
        }
        SerialConnection.open(label: "\(label).reader.\(index)", hops: hops, open: openConnection) { [self] result in
            switch result {
            case .success(let reader):
                let closed = state.withLock { state in
                    state.opening -= 1
                    if state.closed { return true }
                    state.opened += 1
                    state.inUse[ObjectIdentifier(reader)] = reader
                    return false
                }
                if closed {
                    // Still counted in `retiring`: no `close()` returns before this handle closed.
                    retire(reader)
                    resumer(.failure(CancellationError()))
                } else {
                    // `close()` now finds it in `inUse`.
                    retiring.leave()
                    resumer(.success(reader))
                }
            case .failure(let error):
                // The slot is free again: let the first waiter try its own open.
                let next: Resumer? = state.withLock { state in
                    state.opening -= 1
                    if state.closed { return nil }
                    guard !state.order.isEmpty else { return nil }
                    let id = state.order.removeFirst()
                    guard case .waiting(let resumer) = state.waiters.removeValue(forKey: id) else { return nil }
                    state.opening += 1
                    retiring.enter()
                    return resumer
                }
                retiring.leave()
                if let next { startOpen(for: next) }
                resumer(.failure(error))
            }
        }
    }

    // MARK: Release

    /// Runs on the reader's queue, after its operation ended.
    func release(_ reader: SerialConnection) {
        let id = ObjectIdentifier(reader)
        let needsMemoryRelease = state.withLock { $0.needsMemoryRelease.remove(id) != nil }
        if needsMemoryRelease { reader.onQueueNow { $0.releaseMemory() } }
        enum Outcome { case close, handoff(Resumer), idle }
        let outcome: Outcome = state.withLock { state in
            if state.closed {
                state.inUse[id] = nil
                state.opened -= 1
                retiring.enter()
                return .close
            }
            while !state.order.isEmpty {
                let waiterID = state.order.removeFirst()
                if case .waiting(let resumer) = state.waiters.removeValue(forKey: waiterID) {
                    return .handoff(resumer)
                }
            }
            state.inUse[id] = nil
            state.idle.append(reader)
            return .idle
        }
        switch outcome {
        case .close: retire(reader)
        case .handoff(let resumer): resumer(.success(reader))
        case .idle: break
        }
    }

    // MARK: Memory and close

    /// Closes idle readers; readers in use release their memory when they are next released.
    func releaseMemory() async {
        let detached: [SerialConnection] = state.withLock { state in
            let detached = state.idle
            state.idle = []
            state.opened -= detached.count
            state.needsMemoryRelease.formUnion(state.inUse.keys)
            for _ in detached { retiring.enter() }
            return detached
        }
        guard !detached.isEmpty else { return }
        let retiring = retiring
        // Queue every close, each leaving on its reader's queue, before this task suspends: a
        // `close()` that blocks the cooperative pool's last free thread waits for these leaves,
        // so none may need this task to resume first.
        await withUnsafeContinuation { (continuation: UnsafeContinuation<Void, Never>) in
            let closed = DispatchGroup()
            for reader in detached {
                beforeRetiredClose?()
                closed.enter()
                reader.onQueueLater { connection in
                    try? connection.close()
                    retiring.leave()
                    closed.leave()
                }
            }
            closed.notify(queue: .global()) { continuation.resume() }
        }
    }

    /// Closes a reader that left `idle` and `inUse` with `retiring` entered, then leaves it.
    /// Runs on the reader's queue.
    private func retire(_ reader: SerialConnection) {
        beforeRetiredClose?()
        reader.onQueueNow { try? $0.close() }
        retiring.leave()
    }

    /// Closes every reader and returns once all are closed, as GRDB's pool barrier does: idle
    /// readers at once, a reader in use once its read ended (its serial queue runs the close after
    /// it), a reader still opening once it opened. Every parked waiter gets `CancellationError`;
    /// `acquire()` throws from now on. Concurrent calls all return only once every handle the
    /// pool held is closed, including readers another `close()` or `releaseMemory()` detached.
    /// Reentrant close is unsupported, as in GRDB: never call it from inside a read or a write,
    /// it would wait for itself. Storage never closes.
    func close() throws {
        let (detached, busy, resumers) = state.withLock { state in
            state.closed = true
            let detached = state.idle
            state.idle = []
            state.opened -= detached.count
            var resumers: [Resumer] = []
            for id in state.order {
                if case .waiting(let resumer) = state.waiters.removeValue(forKey: id) { resumers.append(resumer) }
            }
            state.order = []
            for _ in detached { retiring.enter() }
            return (detached, Array(state.inUse.values), resumers)
        }
        for resumer in resumers { resumer(.failure(CancellationError())) }
        var firstError: (any Error)?
        // A reader in use is closed here or by its own release, whichever runs first on its queue;
        // the second close does nothing.
        for reader in detached {
            beforeRetiredClose?()
            do { try reader.closeSync() } catch { firstError = firstError ?? error }
            retiring.leave()
        }
        for reader in busy {
            do { try reader.closeSync() } catch { firstError = firstError ?? error }
        }
        // Readers opening, and readers another caller detached, until their handles closed.
        retiring.wait()
        if let firstError { throw firstError }
    }

    // MARK: Test support

    struct Snapshot: Equatable {
        var idle: Int, inUse: Int, opened: Int, opening: Int, waiters: Int
    }

    var isClosed: Bool { state.withLock { $0.closed } }

    var snapshot: Snapshot {
        state.withLock {
            Snapshot(idle: $0.idle.count, inUse: $0.inUse.count, opened: $0.opened, opening: $0.opening, waiters: $0.waiters.count)
        }
    }
}
