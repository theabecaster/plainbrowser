// BACKEND CONTRACT (design section 1). See Database.swift for the change rule.

import Foundation
import GRDB

/// A private in-memory database on one connection, for tests and previews. Reads run on that
/// connection with `PRAGMA query_only = 1` for their duration. May be built on the main thread.
///
/// Step 1: a `GRDB.DatabaseQueue(configuration:)`, as `AppDatabase.inMemory()` builds it today.
///
/// Step 2: `NativeInMemoryDatabase`: one connection on one serial queue.
package final class InMemoryDatabase: DatabaseWriter {
    /// The backend this writer forwards to: `GRDBWriterAdapter` (step 1) or the native writer.
    let base: any DatabaseWriter

    package convenience init(label: String = "Plain.AppDatabase", prepare: @escaping @Sendable (Database) throws -> Void = { _ in }) throws {
        try self.init(label: label, backend: .default, prepare: prepare)
    }

    /// Lane K: both backends side by side; tests choose one.
    init(label: String, backend: BackendKind, prepare: @escaping @Sendable (Database) throws -> Void) throws {
        switch backend {
        case .native:
            base = try NativeInMemoryDatabase(label: label, prepare: prepare)
        case .grdb:
            var configuration = Configuration()
            configuration.label = label
            configuration.prepareDatabase { db in try prepare(Database(grdb: db)) }
            base = GRDBWriterAdapter(queue: try mapGRDBErrors { try GRDB.DatabaseQueue(configuration: configuration) })
        }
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
