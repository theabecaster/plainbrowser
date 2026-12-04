// Step 2 backend (lane K), private to Backend/. Design section 2, "Reader pool".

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
        /// Left when the last reader that was opening at `close()` has finished opening.
        var openingDone: DispatchGroup?

        /// The group to leave, once: when the last opening reader finished after `close()`.
        mutating func takeOpeningDone() -> DispatchGroup? {
            guard opening == 0 else { return nil }
            defer { openingDone = nil }
            return openingDone
        }
    }

    private let state = Mutex(State())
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
        open: @escaping @Sendable () throws -> NativeConnection
    ) {
        precondition(maximumCount > 0)
        self.maximumCount = maximumCount
        self.label = label
        self.afterPendingIssued = afterPendingIssued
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
                let (closed, openingDone) = state.withLock { state in
                    state.opening -= 1
                    if state.closed { return (true, state.takeOpeningDone()) }
                    state.opened += 1
                    state.inUse[ObjectIdentifier(reader)] = reader
                    return (false, nil)
                }
                if closed {
                    reader.onQueueNow { try? $0.close() }
                    openingDone?.leave()
                    resumer(.failure(CancellationError()))
                } else {
                    resumer(.success(reader))
                }
            case .failure(let error):
                // The slot is free again: let the first waiter try its own open.
                let (next, openingDone): (Resumer?, DispatchGroup?) = state.withLock { state in
                    state.opening -= 1
                    if state.closed { return (nil, state.takeOpeningDone()) }
                    guard !state.order.isEmpty else { return (nil, nil) }
                    let id = state.order.removeFirst()
                    guard case .waiting(let resumer) = state.waiters.removeValue(forKey: id) else { return (nil, nil) }
                    state.opening += 1
                    return (resumer, nil)
                }
                openingDone?.leave()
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
        case .close: reader.onQueueNow { try? $0.close() }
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
            return detached
        }
        for reader in detached {
            await reader.onQueue { try? $0.close() }
        }
    }

    /// Closes every reader and returns once all are closed, as GRDB's pool barrier does: idle
    /// readers at once, a reader in use once its read ended (its serial queue runs the close after
    /// it), a reader still opening once it opened. Every parked waiter gets `CancellationError`;
    /// `acquire()` throws from now on. Never call it from inside a read: it would wait for itself.
    func close() throws {
        let (detached, busy, resumers, openingDone) = state.withLock { state in
            state.closed = true
            let detached = state.idle
            state.idle = []
            state.opened -= detached.count
            var resumers: [Resumer] = []
            for id in state.order {
                if case .waiting(let resumer) = state.waiters.removeValue(forKey: id) { resumers.append(resumer) }
            }
            state.order = []
            if state.opening > 0 && state.openingDone == nil {
                let group = DispatchGroup()
                group.enter()
                state.openingDone = group
            }
            return (detached, Array(state.inUse.values), resumers, state.opening > 0 ? state.openingDone : nil)
        }
        for resumer in resumers { resumer(.failure(CancellationError())) }
        var firstError: (any Error)?
        // A reader in use is closed here or by its own release, whichever runs first on its queue;
        // the second close does nothing.
        for reader in detached + busy {
            do { try reader.closeSync() } catch { firstError = firstError ?? error }
        }
        openingDone?.wait()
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
