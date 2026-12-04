// BACKEND CONTRACT (design section 1). See Database.swift for the change rule.

import Foundation

/// A private in-memory database on one connection, for tests and previews. Reads run on that
/// connection with `PRAGMA query_only = 1` for their duration. May be built on the main thread.
///
/// `NativeInMemoryDatabase`: one connection on one serial queue.
package final class InMemoryDatabase: DatabaseWriter {
    /// The native writer this one forwards to.
    let base: any DatabaseWriter

    package init(label: String = "Plain.AppDatabase", prepare: @escaping @Sendable (Database) throws -> Void = { _ in }) throws {
        base = try NativeInMemoryDatabase(label: label, prepare: prepare)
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
