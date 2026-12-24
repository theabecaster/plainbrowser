// The SQLite backend, private to Backend/. Design section 2, "One owner per connection".

import Foundation
import SQLite3
import Synchronization

/// Counts queue hops for one database (design P4: 1 per read or write, 2 when a reader opens).
/// Debug builds only; tests read it.
final class HopCounter: Sendable {
    let value = Atomic<Int>(0)

    @inline(__always)
    func hop() {
        #if DEBUG
        value.add(1, ordering: .relaxed)
        #endif
    }
}

/// Pairs one connection with one serial queue.
///
/// Invariant: `connection` is touched only on `queue`. Everything else is immutable.
final class SerialConnection: @unchecked Sendable {
    let queue: DispatchQueue
    private var connection: NativeConnection!
    let hops: HopCounter

    private init(label: String, hops: HopCounter) {
        queue = DispatchQueue(label: label, qos: .userInitiated)
        self.hops = hops
    }

    /// Opens the connection on its own queue, blocking the caller (bootstrap and reader opens from
    /// synchronous paths).
    static func openSync(label: String, hops: HopCounter, open: () throws -> NativeConnection) throws -> SerialConnection {
        let serial = SerialConnection(label: label, hops: hops)
        hops.hop()
        try serial.queue.sync { serial.connection = try open() }
        return serial
    }

    /// Opens the connection on its own queue and reports the result there.
    static func open(
        label: String,
        hops: HopCounter,
        open: @escaping @Sendable () throws -> NativeConnection,
        completion: @escaping @Sendable (Result<SerialConnection, any Error>) -> Void
    ) {
        let serial = SerialConnection(label: label, hops: hops)
        hops.hop()
        serial.queue.async {
            do {
                serial.connection = try open()
                completion(.success(serial))
            } catch {
                completion(.failure(error))
            }
        }
    }

    /// Runs `body` as one operation on the queue. `after` runs on the queue once the operation
    /// ended (statements reset, cancellation uninstalled), before the caller resumes.
    func run<T: Sendable>(
        _ kind: OperationKind,
        _ body: @escaping @Sendable (Database) throws -> T,
        after: (@Sendable () -> Void)? = nil
    ) async throws -> T {
        let cancellation = OperationCancellation()
        return try await withTaskCancellationHandler {
            try await withUnsafeThrowingContinuation { continuation in
                hops.hop()
                queue.async {
                    let result = Result { try self.perform(kind, cancellation, body) }
                    after?()
                    continuation.resume(with: result)
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    /// The synchronous hop of the bootstrap path. Never cancelled.
    func runSync<T>(_ kind: OperationKind, _ body: (Database) throws -> T, after: (() -> Void)? = nil) throws -> T {
        dispatchPrecondition(condition: .notOnQueue(queue))
        hops.hop()
        return try queue.sync {
            defer { after?() }
            return try perform(kind, OperationCancellation(), body)
        }
    }

    /// Work outside any operation (memory release, close), serialized with operations.
    func onQueue<T: Sendable>(_ body: @escaping @Sendable (NativeConnection) -> T) async -> T {
        await withUnsafeContinuation { continuation in
            queue.async { continuation.resume(returning: body(self.connection)) }
        }
    }

    /// Like `onQueue`, without waiting for `body` to run.
    func onQueueLater(_ body: @escaping @Sendable (NativeConnection) -> Void) {
        queue.async { body(self.connection) }
    }

    /// Like `onQueue`, from the queue itself (the pool's release path).
    func onQueueNow<T>(_ body: (NativeConnection) throws -> T) rethrows -> T {
        dispatchPrecondition(condition: .onQueue(queue))
        return try body(connection)
    }

    func closeSync() throws {
        try queue.sync { try connection.close() }
    }

    private func perform<T>(_ kind: OperationKind, _ cancellation: OperationCancellation, _ body: (Database) throws -> T) throws -> T {
        let connection = connection!
        guard !connection.isClosed else { throw DatabaseError.connectionIsClosed() }
        try cancellation.install(connection.handle)
        defer { cancellation.uninstall() }
        return try connection.perform(kind, cancellation, body)
    }
}
