// BACKEND CONTRACT (design section 1). See Database.swift for the change rule.

import Foundation
import GRDB

/// A private in-memory database on one connection, for tests and previews. Reads run on that
/// connection with `PRAGMA query_only = 1` for their duration. May be built on the main thread.
///
/// Step 1: a `GRDB.DatabaseQueue(configuration:)`, as `AppDatabase.inMemory()` builds it today.
package final class InMemoryDatabase: DatabaseWriter {
    private let adapter: GRDBWriterAdapter

    package init(label: String = "Plain.AppDatabase", prepare: @escaping @Sendable (Database) throws -> Void = { _ in }) throws {
        var configuration = Configuration()
        configuration.label = label
        configuration.prepareDatabase { db in try prepare(Database(grdb: db)) }
        adapter = GRDBWriterAdapter(queue: try mapGRDBErrors { try GRDB.DatabaseQueue(configuration: configuration) })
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
