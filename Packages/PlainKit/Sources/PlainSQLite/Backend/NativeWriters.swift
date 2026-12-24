// The SQLite backend, private to Backend/. The two `DatabaseWriter`s over the C API that
// `DatabasePool` and `InMemoryDatabase` forward to (design sections 2 to 4).

import Foundation

/// `FixedChoices.databaseReaderCount`: GRDB's default; the most concurrent reads seen is 3.
let defaultReaderCount = 5

/// A WAL file database: one writer, up to `readerCount` lazily opened READONLY readers.
///
/// Invariant: `writer` and `readers` are thread-safe owners; everything else is immutable.
final class NativeDatabasePool: DatabaseWriter {
    let writer: SerialConnection
    let readers: ReaderPool
    let hops = HopCounter()

    init(
        path: String,
        label: String,
        readerCount: Int = defaultReaderCount,
        writerBusyTimeout: Int32 = writerBusyTimeoutMilliseconds,
        afterPendingIssued: (@Sendable (UInt64) async -> Void)? = nil,
        openReader: (@Sendable () throws -> Void)? = nil,
        beforeRetiredClose: (@Sendable () -> Void)? = nil,
        prepare: @escaping @Sendable (Database) throws -> Void
    ) throws {
        writer = try SerialConnection.openSync(label: "\(label).writer", hops: hops) {
            try NativeConnection.open(path: path, role: .writer, busyTimeout: writerBusyTimeout, prepare: prepare)
        }
        readers = ReaderPool(maximumCount: readerCount, label: label, hops: hops, afterPendingIssued: afterPendingIssued, beforeRetiredClose: beforeRetiredClose) {
            try openReader?()
            return try NativeConnection.open(path: path, role: .reader, prepare: prepare)
        }
    }

    func read<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        let reader = try await readers.acquire()
        let readers = readers
        return try await reader.run(.read, body, after: { readers.release(reader) })
    }

    func write<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await writer.run(.write, body)
    }

    func writeWithoutTransaction<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await writer.run(.writeWithoutTransaction, body)
    }

    /// P1: the main thread never waits on the database (in-memory databases are exempt).
    func bootstrapWrite<T>(_ body: (Database) throws -> T) throws -> T {
        #if DEBUG
        dispatchPrecondition(condition: .notOnQueue(.main))
        #endif
        return try writer.runSync(.writeWithoutTransaction, body)
    }

    func bootstrapRead<T>(_ body: (Database) throws -> T) throws -> T {
        #if DEBUG
        dispatchPrecondition(condition: .notOnQueue(.main))
        #endif
        let reader = try readers.acquireSync()
        let readers = readers
        return try reader.runSync(.readSync, body, after: { readers.release(reader) })
    }

    func observe<Value: Sendable & Equatable>(
        tracking tables: Set<String>, removeDuplicates: Bool, fetch: @escaping @Sendable (Database) throws -> Value
    ) -> DatabaseObservation<Value> {
        nativeObservation(writer: writer, reader: self, readsOnWriter: false, tracking: tables, removeDuplicates: removeDuplicates, fetch: fetch)
    }

    func releaseMemory() async {
        await writer.onQueue { $0.releaseMemory() }
        await readers.releaseMemory()
    }

    /// Writer first, then readers: GRDB's order.
    func close() throws {
        try writer.closeSync()
        try readers.close()
    }
}

/// One in-memory connection. Reads run on it under `PRAGMA query_only = 1`, in a deferred
/// transaction.
final class NativeInMemoryDatabase: DatabaseWriter {
    let writer: SerialConnection
    let hops = HopCounter()

    init(label: String, prepare: @escaping @Sendable (Database) throws -> Void) throws {
        writer = try SerialConnection.openSync(label: "\(label).writer", hops: hops) {
            try NativeConnection.open(path: ":memory:", role: .memory, prepare: prepare)
        }
    }

    func read<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await writer.run(.readInMemory, body)
    }

    func write<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await writer.run(.write, body)
    }

    func writeWithoutTransaction<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await writer.run(.writeWithoutTransaction, body)
    }

    /// May run on the main thread (previews, the in-memory mode).
    func bootstrapWrite<T>(_ body: (Database) throws -> T) throws -> T {
        try writer.runSync(.writeWithoutTransaction, body)
    }

    func bootstrapRead<T>(_ body: (Database) throws -> T) throws -> T {
        try writer.runSync(.readInMemory, body)
    }

    func observe<Value: Sendable & Equatable>(
        tracking tables: Set<String>, removeDuplicates: Bool, fetch: @escaping @Sendable (Database) throws -> Value
    ) -> DatabaseObservation<Value> {
        nativeObservation(writer: writer, reader: self, readsOnWriter: true, tracking: tables, removeDuplicates: removeDuplicates, fetch: fetch)
    }

    func releaseMemory() async {
        await writer.onQueue { $0.releaseMemory() }
    }

    func close() throws {
        try writer.closeSync()
    }
}

/// The observation loop (design section 4), started once per iterator (C10). Registration
/// finishes on the writer queue before the first read starts; the generation is read before each
/// fetch, so a commit after the fetch's snapshot makes the loop fetch again. Bursts coalesce.
/// `stop` cancels the loop; the observer is unregistered on the writer queue when it ends.
///
/// `readsOnWriter`: the reads run on the writer's own connection (in memory). The generation is
/// then read in the fetch's turn of the queue, where every earlier commit has bumped it and no
/// later one can have, so it is exactly the value's: a commit already in the value never fetches
/// again, and each commit gives one value (bursts still coalesce). A pool's reader cannot do that
/// (its snapshot starts apart from the writer's bump): a commit that lands between the generation
/// read and the snapshot is in the value and still fetches once more, so the same value may come
/// twice. Never a lost commit either way.
private func nativeObservation<Value: Sendable & Equatable>(
    writer: SerialConnection,
    reader: some DatabaseWriter,
    readsOnWriter: Bool,
    tracking tables: Set<String>,
    removeDuplicates: Bool,
    fetch: @escaping @Sendable (Database) throws -> Value
) -> DatabaseObservation<Value> {
    DatabaseObservation {
        let (values, continuation) = AsyncThrowingStream<Value, any Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            let box = ObserverBox()
            do {
                try await writer.run(.writeWithoutTransaction) { db in db.native.addObserver(box, tracking: tables) }
                defer { writer.queue.async { writer.onQueueNow { $0.removeObserver(box) } } }
                var last: Value?
                while true {
                    let seen: UInt64, value: Value
                    if readsOnWriter {
                        (seen, value) = try await reader.read { db in (box.current(), try fetch(db)) }
                    } else {
                        seen = box.current()
                        value = try await reader.read(fetch)
                    }
                    try Task.checkCancellation()
                    if !(removeDuplicates && value == last) { continuation.yield(value) }
                    last = value
                    try await box.wait(after: seen)
                }
            } catch is CancellationError {
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return (values, { task.cancel(); continuation.finish() })
    }
}
