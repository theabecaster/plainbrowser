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
package final class DatabasePool: DatabaseWriter {
    private let adapter: GRDBWriterAdapter

    package init(path: String, label: String, prepare: @escaping @Sendable (Database) throws -> Void) throws {
        var configuration = Configuration()
        configuration.label = label
        configuration.prepareDatabase { db in try prepare(Database(grdb: db)) }
        adapter = GRDBWriterAdapter(pool: try mapGRDBErrors { try GRDB.DatabasePool(path: path, configuration: configuration) })
    }

    package func read<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await adapter.read(body)
    }

    package func write<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await adapter.write(body)
    }

    package func writeWithoutTransaction<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await adapter.writeWithoutTransaction(body)
    }

    package func bootstrapWrite<T>(_ body: (Database) throws -> T) throws -> T {
        try adapter.bootstrapWrite(body)
    }

    package func bootstrapRead<T>(_ body: (Database) throws -> T) throws -> T {
        try adapter.bootstrapRead(body)
    }

    package func observe<Value: Sendable & Equatable>(
        tracking tables: Set<String>, removeDuplicates: Bool, fetch: @escaping @Sendable (Database) throws -> Value
    ) -> AsyncThrowingStream<Value, any Error> {
        adapter.observe(tracking: tables, removeDuplicates: removeDuplicates, fetch: fetch)
    }

    package func releaseMemory() async {
        await adapter.releaseMemory()
    }

    package func close() throws {
        try adapter.close()
    }
}
