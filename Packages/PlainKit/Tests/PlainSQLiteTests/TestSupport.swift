import Foundation
@testable import PlainSQLite
import Synchronization
import Testing

/// The two kinds of writer the contract serves: a file pool (WAL, readers) and an in-memory one.
enum WriterKind: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case memory, pool
    var testDescription: String { rawValue }
}

/// The backend every test in this run uses: `PLAIN_SQLITE_BACKEND=grdb` (step 1) or `native`
/// (step 2, the default). The whole suite runs once per backend, so parity is proven test by test:
///
///     PLAIN_SQLITE_BACKEND=grdb swift test --filter PlainSQLiteTests
///     PLAIN_SQLITE_BACKEND=native swift test --filter PlainSQLiteTests
let testBackend: BackendKind = {
    guard let name = ProcessInfo.processInfo.environment["PLAIN_SQLITE_BACKEND"] else { return .native }
    guard let backend = BackendKind(rawValue: name) else { fatalError("PLAIN_SQLITE_BACKEND must be grdb or native, not \(name)") }
    return backend
}()

/// Every temporary folder the tests make. A folder is removed by its owner's deinit, and whatever
/// is left when the test process exits (owners still alive then, as `exit()` runs no deinit) is
/// removed by an `atexit` handler.
enum TestFolders {
    private static let live: Mutex<Set<URL>> = {
        atexit { TestFolders.removeAll() }
        return Mutex([])
    }()

    static func make(_ prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "\(prefix)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        live.withLock { _ = $0.insert(url) }
        return url
    }

    static func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        live.withLock { _ = $0.remove(url) }
    }

    private static func removeAll() {
        for url in live.withLock({ $0 }) { try? FileManager.default.removeItem(at: url) }
    }
}

/// A writer plus the temporary folder of a pool, removed on deinit.
final class TestDatabase: Sendable {
    let writer: any DatabaseWriter
    let directory: URL?

    init(
        _ kind: WriterKind, backend: BackendKind = testBackend, prepare: @escaping @Sendable (Database) throws -> Void = { _ in }
    ) throws {
        switch kind {
        case .memory:
            writer = try InMemoryDatabase(label: "PlainSQLiteTests", backend: backend, prepare: prepare)
            directory = nil
        case .pool:
            let directory = try TestFolders.make("PlainSQLiteTests")
            writer = try DatabasePool(
                path: directory.appending(path: "db.sqlite").path, label: "PlainSQLiteTests", backend: backend, prepare: prepare
            )
            self.directory = directory
        }
    }

    var path: String? { directory?.appending(path: "db.sqlite").path }

    deinit {
        try? writer.close()
        if let directory { TestFolders.remove(directory) }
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

    init(_ stream: DatabaseObservation<Value>) {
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

/// Whether this test process runs under ThreadSanitizer or AddressSanitizer: their runtimes
/// export these entry points only when loaded.
enum Sanitizers {
    static let active: Bool = {
        let process = dlopen(nil, RTLD_NOW)
        defer { dlclose(process) }
        return dlsym(process, "__tsan_init") != nil || dlsym(process, "__asan_init") != nil
    }()
}
