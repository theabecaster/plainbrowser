// BACKEND CONTRACT (design section 1). See Database.swift for the change rule.

import Foundation
import GRDB

/// A file database in WAL mode: one writer, up to `databaseReaderCount` (5) concurrent readers.
///
/// `prepare` runs on every connection, writer and readers, right after it opens and before any
/// other statement (Plain registers `plain_sync_tracking` there and sets `synchronous`). Queue
/// labels are `<label>.writer` and `<label>.reader.N`.
///
/// Step 1: a `GRDB.DatabasePool` with `Configuration.label` and `prepareDatabase`, and GRDB's
/// defaults otherwise, as `AppDatabase` builds it today.
///
/// Step 2: `NativeDatabasePool`: a writer connection and a lazy pool of READONLY readers, each on
/// its own serial queue.
package final class DatabasePool: DatabaseWriter {
    /// The backend this writer forwards to: `GRDBWriterAdapter` (step 1) or the native writer.
    let base: any DatabaseWriter

    package convenience init(path: String, label: String, prepare: @escaping @Sendable (Database) throws -> Void) throws {
        try self.init(path: path, label: label, backend: .default, prepare: prepare)
    }

    /// Lane K: both backends side by side; tests choose one.
    init(path: String, label: String, backend: BackendKind, prepare: @escaping @Sendable (Database) throws -> Void) throws {
        switch backend {
        case .native:
            base = try NativeDatabasePool(path: path, label: label, prepare: prepare)
        case .grdb:
            var configuration = Configuration()
            configuration.label = label
            configuration.prepareDatabase { db in try prepare(Database(grdb: db)) }
            base = GRDBWriterAdapter(pool: try mapGRDBErrors { try GRDB.DatabasePool(path: path, configuration: configuration) })
        }
    }

    /// Lane K tests: a native pool with test hooks.
    init(native: NativeDatabasePool) {
        base = native
    }

    package func read<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await base.read(body)
    }

    package func write<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await base.write(body)
    }

    package func writeWithoutTransaction<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await base.writeWithoutTransaction(body)
    }

    package func bootstrapWrite<T>(_ body: (Database) throws -> T) throws -> T {
        try base.bootstrapWrite(body)
    }

    package func bootstrapRead<T>(_ body: (Database) throws -> T) throws -> T {
        try base.bootstrapRead(body)
    }

    package func observe<Value: Sendable & Equatable>(
        tracking tables: Set<String>, removeDuplicates: Bool, fetch: @escaping @Sendable (Database) throws -> Value
    ) -> DatabaseObservation<Value> {
        base.observe(tracking: tables, removeDuplicates: removeDuplicates, fetch: fetch)
    }

    package func releaseMemory() async {
        await base.releaseMemory()
    }

    package func close() throws {
        try base.close()
    }
}
