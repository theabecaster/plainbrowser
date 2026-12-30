// BACKEND CONTRACT. See Database.swift for the change rule.

/// A database: one writer connection, plus reader connections for a file database.
///
/// Every entry point is async except the two bootstrap calls. Closures run on the connection's
/// serial queue.
/// - `write`: `BEGIN IMMEDIATE TRANSACTION`, body, `COMMIT TRANSACTION`; on any error, rollback and
///   rethrow the first error.
/// - `read`: `BEGIN DEFERRED TRANSACTION` on a reader (`query_only` on an in-memory database),
///   body, `COMMIT`. Reads run concurrently with writes on a file database and see the last
///   committed snapshot.
/// - `writeWithoutTransaction`: the body alone, on the writer.
/// - **Cancellation:** a task cancelled before its turn throws `CancellationError` without touching
///   the database. Cancelled during a statement, between statements or at a write's `COMMIT`, it
///   throws `CancellationError` and the write rolls back. A read's `COMMIT` is exempt.
///   `afterNextTransaction` callbacks run with cancellation suppressed.
/// - Errors are `DatabaseError`, `RecordNotFound`, `CancellationError`, or what the body throws.
package protocol DatabaseWriter: AnyObject, Sendable {
    func read<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T
    func write<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T
    func writeWithoutTransaction<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T

    /// Synchronous access to the writer, outside any transaction, for construction only (opening,
    /// migrating). Blocks the calling thread.
    func bootstrapWrite<T>(_ body: (Database) throws -> T) throws -> T
    func bootstrapRead<T>(_ body: (Database) throws -> T) throws -> T

    /// Table-level observation: yields `fetch`'s value at start, then again after every committed
    /// transaction that changed one of `tables` (compared case-insensitively; trigger writes,
    /// `DELETE` without `WHERE` and `INSERT OR REPLACE` count). Changes may coalesce, and buffering
    /// keeps the newest value. With `removeDuplicates`, a value equal to the previous one is
    /// skipped. An error from `fetch` ends the iteration. See `DatabaseObservation` for its
    /// lifetime.
    func observe<Value: Sendable & Equatable>(
        tracking tables: Set<String>,
        removeDuplicates: Bool,
        fetch: @escaping @Sendable (Database) throws -> Value
    ) -> DatabaseObservation<Value>

    /// Frees what SQLite can (`sqlite3_db_release_memory`), clears the statement and schema caches,
    /// and closes idle readers. A connection in use is never touched mid-operation.
    func releaseMemory() async

    func close() throws
}

package enum CheckpointMode: Sendable {
    case passive, full, restart, truncate
}

/// One statement run on a traced connection (`Database.trace`).
package struct TraceEvent: Sendable {
    package var sql: String
    /// `sqlite3_expanded_sql`: the text with its bindings.
    package var expandedSQL: String

    package init(sql: String, expandedSQL: String) {
        self.sql = sql
        self.expandedSQL = expandedSQL
    }
}

/// The values of one `observe` call, as an `AsyncSequence`.
///
/// Observing starts when an iterator is made, and each iterator observes on its own. It stops when
/// the iterator and its copies are gone, when the iterating task is cancelled, or when `fetch`
/// throws. After that no `fetch` runs and nothing retains the writer.
///
/// A backend supplies `start`, which begins observing and returns the values plus a `stop` that
/// ends the observation and finishes the stream. `stop` may run more than once, from any thread.
package struct DatabaseObservation<Value: Sendable>: AsyncSequence, Sendable {
    package typealias Element = Value
    package typealias Failure = any Error

    private let start: @Sendable () -> (values: AsyncThrowingStream<Value, any Error>, stop: @Sendable () -> Void)

    package init(start: @escaping @Sendable () -> (values: AsyncThrowingStream<Value, any Error>, stop: @Sendable () -> Void)) {
        self.start = start
    }

    package func makeAsyncIterator() -> Iterator {
        let (values, stop) = start()
        return Iterator(base: values.makeAsyncIterator(), token: StopToken(stop))
    }

    package struct Iterator: AsyncIteratorProtocol {
        var base: AsyncThrowingStream<Value, any Error>.Iterator
        let token: StopToken

        package mutating func next() async throws -> Value? {
            try await base.next()
        }

        package mutating func next(isolation actor: isolated (any Actor)?) async throws(any Error) -> Value? {
            try await base.next(isolation: actor)
        }
    }

    package final class StopToken: Sendable {
        private let stop: @Sendable () -> Void
        init(_ stop: @escaping @Sendable () -> Void) { self.stop = stop }
        deinit { stop() }
    }
}

@available(*, unavailable)
extension DatabaseObservation.Iterator: Sendable {}
