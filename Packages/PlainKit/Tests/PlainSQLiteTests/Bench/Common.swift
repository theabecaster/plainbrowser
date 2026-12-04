// PlainSQLiteBench: raw GRDB 7.12 against PlainSQLite's step 2 backend, same workloads, release
// build (`swift run -c release PlainSQLiteBench`). Lane K's perf gate: step 2 must be at or below
// raw GRDB on every metric. Deleted with GRDB at step 3.

import Foundation

enum Workload {
    static let rowCount = 10_000
    static let createItem = "CREATE TABLE item (id INTEGER PRIMARY KEY, tag TEXT NOT NULL, name TEXT NOT NULL, score REAL)"
    static let seedItems = """
        WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c LIMIT 10000)
        INSERT INTO item (id, tag, name, score) SELECT x, hex(randomblob(16)), 'item ' || x, x * 1.5 FROM c
        """
    static let createBench = "CREATE TABLE bench (id INTEGER PRIMARY KEY, a, b)"
    static let seedBench = "WITH RECURSIVE c(x) AS (SELECT 0 UNION ALL SELECT x + 1 FROM c LIMIT 20000) INSERT INTO bench SELECT x, 'a', 0 FROM c"
    static let insertBench = "INSERT INTO bench (id, a, b) VALUES (?, ?, ?)"
    static let updateBench = "UPDATE bench SET a = ?, b = ? WHERE id = ?"
    static let lookup = "SELECT name FROM item WHERE id = ?"
    static let contentionQuery = "SELECT count(*), sum(score) FROM item WHERE id < 200"

    /// A Plain-like schema: tables, indexes, a trigger, an FTS table, in 12 migrations.
    static let migrations: [(String, String)] = [
        ("v1", "CREATE TABLE historyVisit (id INTEGER PRIMARY KEY AUTOINCREMENT, url TEXT NOT NULL, title TEXT, visitedAt DATETIME NOT NULL)"),
        ("v2", "CREATE INDEX historyVisit_on_url ON historyVisit(url); CREATE INDEX historyVisit_on_visitedAt ON historyVisit(visitedAt)"),
        ("v3", "CREATE TABLE historyPlace (id INTEGER PRIMARY KEY AUTOINCREMENT, url TEXT NOT NULL UNIQUE, address TEXT NOT NULL, title TEXT, visitCount INTEGER NOT NULL DEFAULT 0, lastVisitedAt DATETIME, frecency DOUBLE NOT NULL DEFAULT 0)"),
        ("v4", "CREATE INDEX historyPlace_on_address ON historyPlace(address COLLATE NOCASE); CREATE INDEX historyPlace_on_frecency ON historyPlace(frecency)"),
        ("v5", "CREATE TABLE favorite (id INTEGER PRIMARY KEY AUTOINCREMENT, url TEXT NOT NULL, title TEXT NOT NULL, position INTEGER NOT NULL)"),
        ("v6", "CREATE TABLE readingListItem (id INTEGER PRIMARY KEY AUTOINCREMENT, url TEXT NOT NULL UNIQUE, address TEXT NOT NULL, title TEXT, siteName TEXT, excerpt TEXT, addedAt DATETIME NOT NULL, readAt DATETIME, copyLength INTEGER)"),
        ("v7", "CREATE TABLE tab (id TEXT PRIMARY KEY NOT NULL, url TEXT, title TEXT, position INTEGER NOT NULL, lastActiveAt DATETIME NOT NULL, isArchived BOOLEAN NOT NULL DEFAULT 0, archivedAt DATETIME)"),
        ("v8", "CREATE INDEX tab_on_isArchived_position ON tab(isArchived, position)"),
        ("v9", "CREATE TABLE syncOutbox (entity TEXT PRIMARY KEY NOT NULL, op TEXT NOT NULL, changedAt DATETIME NOT NULL)"),
        ("v10", "CREATE TRIGGER favorite_out AFTER INSERT ON favorite BEGIN INSERT OR REPLACE INTO syncOutbox VALUES ('favorite/' || NEW.id, 'upsert', CURRENT_TIMESTAMP); END"),
        ("v11", "CREATE VIRTUAL TABLE historySearch USING fts5(title, address, content='historyPlace', content_rowid='id')"),
        ("v12", "CREATE TABLE favicon (host TEXT PRIMARY KEY NOT NULL, data BLOB NOT NULL, updatedAt DATETIME NOT NULL) WITHOUT ROWID"),
    ]
}

/// One backend under test. Each call measures one sample and returns milliseconds (or, for
/// latency benchmarks, every per-operation latency in microseconds).
protocol BenchBackend: Sendable {
    var name: String { get }
    func cursorDecode(_ directory: URL) async throws -> Double
    func recordFetchAll(_ directory: URL) async throws -> Double
    func cachedInserts(_ directory: URL) async throws -> Double
    func cachedUpdates(_ directory: URL) async throws -> Double
    func thousandStatementWrite(_ directory: URL) async throws -> Double
    func readLatencies(_ directory: URL) async throws -> [Double]
    func lookups(_ directory: URL) async throws -> Double
    func observationLatencies(_ directory: URL) async throws -> [Double]
    func contention(_ directory: URL) async throws -> Double
    func openAndMigrate(_ directory: URL) async throws -> Double
    /// Runs a mixed workload and returns the footprint growth in MB.
    func mixedWorkloadMemory(_ directory: URL) async throws -> Double
    /// For `sample`: the cursor and record reads, repeated on one pool.
    func profileReads(_ directory: URL) async throws
}

func milliseconds(since start: ContinuousClock.Instant) -> Double {
    let elapsed = ContinuousClock.now - start
    return Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
}

func microseconds(since start: ContinuousClock.Instant) -> Double {
    milliseconds(since: start) * 1000
}

/// The process's physical footprint (what iOS's memory limit counts), in MB.
func physicalFootprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
}

/// Open file descriptors under `directory`, for checking how many connections a pool opened.
func openFileCount(in directory: URL) -> Int {
    var count = 0
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    for fd in Int32(0)..<4096 where fcntl(fd, F_GETPATH, &buffer) != -1 {
        let path = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        if path.contains(directory.lastPathComponent) { count += 1 }
    }
    return count
}

/// Runs `body` once to warm the page cache and the reader, then 15 times; the median, in ms.
func medianOfWarmReads(_ body: () async throws -> Void) async throws -> Double {
    try await body()
    var samples: [Double] = []
    for _ in 0..<15 {
        let start = ContinuousClock.now
        try await body()
        samples.append(milliseconds(since: start))
    }
    return samples.sorted()[samples.count / 2]
}
