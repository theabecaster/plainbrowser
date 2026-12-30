// BACKEND CONTRACT. See Database.swift for the change rule.

import Foundation

/// A file database in WAL mode: one writer and a lazy pool of concurrent READONLY readers, each on
/// its own serial queue (`<label>.writer`, `<label>.reader.N`).
///
/// `prepare` runs on every connection, writer and readers, right after it opens and before any
/// other statement.
package final class DatabasePool: DatabaseWriter {
    let base: any DatabaseWriter

    package init(path: String, label: String, prepare: @escaping @Sendable (Database) throws -> Void) throws {
        base = try NativeDatabasePool(path: path, label: label, prepare: prepare)
    }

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
