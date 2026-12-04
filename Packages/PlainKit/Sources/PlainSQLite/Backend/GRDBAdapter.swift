// Step 1 only, internal to PlainSQLite (design section 7). Lane K deletes this file when it
// replaces the backend; close-out X keeps it.

import Foundation
import GRDB
import SQLite3

/// The step 1 `DatabaseWriter`: one adapter for both GRDB writers, the `DatabasePool` that serves
/// file databases and the `DatabaseQueue` that serves in-memory ones.
///
/// GRDB 7.12 declares `releaseMemory()` only on the concrete writers (`DatabasePool.swift:164`,
/// `DatabaseQueue.swift:136`), so each initializer captures it where the concrete type is known.
/// GRDB keeps its own cancellation, transaction handling and observation; the adapter maps its
/// errors to `DatabaseError` and wraps its `Database` per closure call.
final class GRDBWriterAdapter: DatabaseWriter {
    let base: any GRDB.DatabaseWriter
    private let releaseMemoryBody: @Sendable () -> Void

    convenience init(pool: GRDB.DatabasePool) {
        self.init(pool, releaseMemory: { pool.releaseMemory() })
    }

    convenience init(queue: GRDB.DatabaseQueue) {
        self.init(queue, releaseMemory: { queue.releaseMemory() })
    }

    private init(_ writer: any GRDB.DatabaseWriter, releaseMemory: @escaping @Sendable () -> Void) {
        base = writer
        releaseMemoryBody = releaseMemory
    }

    func read<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await mapGRDBErrors { try await base.read { try body(Database(grdb: $0)) } }
    }

    func write<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await mapGRDBErrors { try await base.write { try body(Database(grdb: $0)) } }
    }

    func writeWithoutTransaction<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await mapGRDBErrors { try await base.writeWithoutTransaction { try body(Database(grdb: $0)) } }
    }

    func bootstrapWrite<T>(_ body: (Database) throws -> T) throws -> T {
        try mapGRDBErrors { try base.barrierWriteWithoutTransaction { try body(Database(grdb: $0)) } }
    }

    func bootstrapRead<T>(_ body: (Database) throws -> T) throws -> T {
        try mapGRDBErrors { try base.read { try body(Database(grdb: $0)) } }
    }

    /// GRDB's `ValueObservation` over explicit table regions, so GRDB tracks exactly the declared
    /// tables, as the step 2 registry does (see the design's Deviations, C4). Each iterator runs
    /// one producer task; dropping the iterator cancels it, which ends GRDB's observation.
    func observe<Value: Sendable & Equatable>(
        tracking tables: Set<String>,
        removeDuplicates: Bool,
        fetch: @escaping @Sendable (Database) throws -> Value
    ) -> DatabaseObservation<Value> {
        let regions: [any DatabaseRegionConvertible] = tables.sorted().map { GRDB.Table<GRDB.Row>($0) }
        let observation = ValueObservation.tracking(regions: regions) { db in
            try mapGRDBErrors { try fetch(Database(grdb: db)) }
        }
        let writer = base
        return DatabaseObservation {
            let (values, continuation) = AsyncThrowingStream<Value, any Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let task = Task {
                do {
                    if removeDuplicates {
                        for try await value in observation.removeDuplicates().values(in: writer) {
                            continuation.yield(value)
                        }
                    } else {
                        for try await value in observation.values(in: writer) {
                            continuation.yield(value)
                        }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: DatabaseError.mapping(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
            return (values, { task.cancel(); continuation.finish() })
        }
    }

    /// GRDB's `releaseMemory()` blocks until the connections are free, so it runs off the
    /// cooperative pool. It closes a pool's idle readers, whose statement metadata goes with them;
    /// the writer's is cleared here.
    func releaseMemory() async {
        let body = releaseMemoryBody
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async {
                body()
                continuation.resume()
            }
        }
        _ = try? await base.writeWithoutTransaction { db in GRDBConnectionCache.of(db).statements.removeAll() }
    }

    func close() throws {
        try mapGRDBErrors { try base.close() }
    }
}

// MARK: - Errors and values across the GRDB boundary

extension DatabaseError {
    init(grdb error: GRDB.DatabaseError) {
        self.init(resultCode: error.extendedResultCode.rawValue, message: error.message, sql: error.sql)
    }

    /// GRDB's errors become `DatabaseError`; everything else passes through.
    static func mapping(_ error: any Error) -> any Error {
        if let error = error as? GRDB.DatabaseError { return DatabaseError(grdb: error) }
        return error
    }
}

@inline(__always)
func mapGRDBErrors<T>(_ body: () throws -> T) throws -> T {
    do { return try body() } catch { throw DatabaseError.mapping(error) }
}

@inline(__always)
func mapGRDBErrors<T>(_ body: () async throws -> T) async throws -> T {
    do { return try await body() } catch { throw DatabaseError.mapping(error) }
}

extension DatabaseValue {
    var grdbValue: GRDB.DatabaseValue {
        switch self {
        case .null: .null
        case .integer(let value): value.databaseValue
        case .real(let value): value.databaseValue
        case .text(let value): value.databaseValue
        case .blob(let value): value.databaseValue
        }
    }

    init(grdb value: GRDB.DatabaseValue) {
        switch value.storage {
        case .null: self = .null
        case .int64(let value): self = .integer(value)
        case .double(let value): self = .real(value)
        case .string(let value): self = .text(value)
        case .blob(let value): self = .blob(value)
        }
    }
}

/// Per-connection state of the step 1 backend: the metadata of cached statements, keyed by SQL.
/// Attached to the `GRDB.Database` as an associated object, so it lives and dies with the
/// connection; touched only on the connection's queue, inside GRDB's closures.
final class GRDBConnectionCache {
    struct Entry {
        /// Weak: GRDB's cache owns the statement; a cleared cache ends the entry's validity.
        weak var statement: GRDB.Statement?
        let sql: String
        let parameterNames: [String?]
    }

    var statements: [String: Entry] = [:]

    nonisolated(unsafe) private static let key = UnsafeRawPointer(UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1))

    static func of(_ db: GRDB.Database) -> GRDBConnectionCache {
        if let cache = objc_getAssociatedObject(db, key) as? GRDBConnectionCache { return cache }
        let cache = GRDBConnectionCache()
        objc_setAssociatedObject(db, key, cache, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return cache
    }
}
