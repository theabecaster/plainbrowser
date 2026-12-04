import Foundation
import PlainSQLite
import Synchronization
import Testing

/// The two kinds of writer the contract serves: a file pool (WAL, readers) and an in-memory one.
enum WriterKind: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case memory, pool
    var testDescription: String { rawValue }
}

/// A writer plus the temporary folder of a pool, removed on deinit.
final class TestDatabase: Sendable {
    let writer: any DatabaseWriter
    let directory: URL?

    init(_ kind: WriterKind, prepare: @escaping @Sendable (Database) throws -> Void = { _ in }) throws {
        switch kind {
        case .memory:
            writer = try InMemoryDatabase(label: "PlainSQLiteTests", prepare: prepare)
            directory = nil
        case .pool:
            let directory = FileManager.default.temporaryDirectory
                .appending(path: "PlainSQLiteTests-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            writer = try DatabasePool(path: directory.appending(path: "db.sqlite").path, label: "PlainSQLiteTests", prepare: prepare)
            self.directory = directory
        }
    }

    var path: String? { directory?.appending(path: "db.sqlite").path }

    deinit {
        try? writer.close()
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }
}

/// A one-shot signal from a database closure (sync, on the connection's queue) to the test.
final class Signal: Sendable {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        (stream, continuation) = AsyncStream<Void>.makeStream()
    }

    func fire() { continuation.yield() }

    func wait() async {
        for await _ in stream { return }
    }
}

/// Collects an observation's values in the background.
final class Collector<Value: Sendable>: Sendable {
    private final class State: Sendable {
        let values = Mutex<[Value]>([])
        let failure = Mutex<(any Error)?>(nil)
    }

    private let state = State()
    private let task: Task<Void, Never>

    init(_ stream: AsyncThrowingStream<Value, any Error>) {
        let state = state
        task = Task {
            do {
                for try await value in stream { state.values.withLock { $0.append(value) } }
            } catch {
                state.failure.withLock { $0 = error }
            }
        }
    }

    var snapshot: [Value] { state.values.withLock { $0 } }
    var error: (any Error)? { state.failure.withLock { $0 } }

    /// Waits until `condition` holds on the values, up to `timeout` seconds. Returns the values.
    @discardableResult
    func wait(timeout: Double = 5, until condition: ([Value]) -> Bool) async throws -> [Value] {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let current = snapshot
            if condition(current) { return current }
            try await Task.sleep(for: .milliseconds(10))
        }
        return snapshot
    }

    func cancel() { task.cancel() }

    deinit { task.cancel() }
}

/// A read that keeps SQLite busy for tens of seconds unless it is interrupted.
let endlessCountSQL = """
    WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c LIMIT 300000000) SELECT count(*) FROM c
    """
