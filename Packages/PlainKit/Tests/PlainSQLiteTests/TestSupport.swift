import Foundation
import PlainTestSupport
@testable import PlainSQLite
import Synchronization
import Testing

/// A file pool (WAL, readers) and an in-memory one.
enum WriterKind: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case memory, pool
    var testDescription: String { rawValue }
}

/// Every temporary folder the tests make. Its owner's deinit removes a folder; an `atexit` handler
/// removes what is left, as `exit()` runs no deinit.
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

final class TestDatabase: Sendable {
    let writer: any DatabaseWriter
    let directory: URL?

    init(_ kind: WriterKind, prepare: @escaping @Sendable (Database) throws -> Void = { _ in }) throws {
        switch kind {
        case .memory:
            writer = try InMemoryDatabase(label: "PlainSQLiteTests", prepare: prepare)
            directory = nil
        case .pool:
            let directory = try TestFolders.make("PlainSQLiteTests")
            writer = try DatabasePool(path: directory.appending(path: "db.sqlite").path, label: "PlainSQLiteTests", prepare: prepare)
            self.directory = directory
        }
    }

    var path: String? { directory?.appending(path: "db.sqlite").path }

    deinit {
        try? writer.close()
        if let directory { TestFolders.remove(directory) }
    }
}

/// From a database closure (sync, on the connection's queue) to the test.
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

typealias Collector = StreamCollector

let endlessCountSQL = """
    WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c LIMIT 300000000) SELECT count(*) FROM c
    """

/// Their runtimes export these entry points only when loaded.
enum Sanitizers {
    static let active: Bool = {
        let process = dlopen(nil, RTLD_NOW)
        defer { dlclose(process) }
        return dlsym(process, "__tsan_init") != nil || dlsym(process, "__asan_init") != nil
    }()
}
