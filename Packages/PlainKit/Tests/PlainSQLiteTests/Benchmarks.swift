import Foundation
import PlainSQLite
import PlainTestSupport
import XCTest

/// Design section 10, P4: PlainSQLite's micro benchmarks (clock, CPU, memory). `measure` has no
/// baseline here, so they can't fail; they are a measuring tool and run only with
/// PLAIN_SLOW_TESTS=1 (each seeds 10k rows).
final class Benchmarks: XCTestCase {
    var database: TestDatabase!

    override func setUpWithError() throws {
        try XCTSkipUnless(SlowTests.enabled, SlowTests.reason)
        database = try TestDatabase(.memory)
        try database.writer.bootstrapWrite { db in
            try db.execute(sql: Item.createSQL)
            let insert = try db.cachedStatement(sql: "INSERT INTO item (tag, name, score) VALUES (?, ?, ?)")
            try db.execute(sql: "BEGIN")
            for index in 0..<10_000 {
                try insert.execute(arguments: [UUID().uuidString, "item \(index)", Double(index)])
            }
            try db.execute(sql: "COMMIT")
        }
    }

    override func tearDown() {
        database = nil
    }

    var metrics: [any XCTMetric] { [XCTClockMetric(), XCTCPUMetric(), XCTMemoryMetric()] }

    func testCursorDecodeTenThousandRows() throws {
        measure(metrics: metrics) {
            let total = try? database.writer.bootstrapRead { db in
                let cursor = try Row.fetchCursor(db, sql: "SELECT id, name, score FROM item")
                var total = 0.0
                while let row = try cursor.next() {
                    total += Double(row[0] as Int64) + (row[2] as Double) + Double((row[1] as String).utf8.count)
                }
                return total
            }
            XCTAssertNotNil(total)
        }
    }

    func testRecordFetchAll() throws {
        measure(metrics: metrics) {
            let items = try? database.writer.bootstrapRead { db in
                try Item.fetchAll(db, sql: "SELECT \(Item.table.projection) FROM item")
            }
            XCTAssertEqual(items?.count, 10_000)
        }
    }

    func testThousandStatementWriteTransaction() throws {
        let writer = database.writer
        measure(metrics: metrics) {
            let done = expectation(description: "write")
            Task {
                try? await writer.write { db in
                    for index in 0..<1_000 {
                        try db.cachedStatement(sql: "UPDATE item SET score = ? WHERE id = ?").execute(arguments: [Double(index), index + 1])
                    }
                }
                done.fulfill()
            }
            wait(for: [done], timeout: 30)
        }
    }

    // Lane K additions.

    /// Runs `body` as one awaited unit inside `measure`.
    func measureAsync(_ body: @escaping @Sendable () async throws -> Void) {
        measure(metrics: metrics) {
            let done = expectation(description: "done")
            Task {
                do { try await body() } catch { XCTFail("\(error)") }
                done.fulfill()
            }
            wait(for: [done], timeout: 60)
        }
    }

    /// 1,000 awaited trivial reads, one after the other: the per-read hop and transaction cost.
    func testThousandAwaitedTrivialReads() throws {
        let writer = database.writer
        measureAsync {
            for _ in 0..<1_000 { _ = try await writer.read { db in try Int.fetchOne(db, sql: "SELECT 1") } }
        }
    }

    /// The same on a file pool, where reads run on a reader connection.
    func testThousandAwaitedTrivialPoolReads() throws {
        let pool = try TestDatabase(.pool)
        // XCTest runs on main, where a file pool's bootstrap traps (P1): set up asynchronously.
        let writer = pool.writer
        let created = expectation(description: "created")
        Task {
            do { try await writer.write { db in try db.execute(sql: "CREATE TABLE t (x)") } } catch { XCTFail("\(error)") }
            created.fulfill()
        }
        wait(for: [created], timeout: 10)
        measureAsync {
            for _ in 0..<1_000 { _ = try await writer.read { db in try Int.fetchOne(db, sql: "SELECT 1") } }
        }
    }

    /// 20,000 lookups by id in one read, through a cached statement.
    func testTwentyThousandLookupsByIDInOneRead() throws {
        let writer = database.writer
        measureAsync {
            let total = try await writer.read { db in
                let statement = try db.cachedStatement(sql: "SELECT name FROM item WHERE id = ?")
                var total = 0
                for index in 0..<20_000 {
                    total += try String.fetchOne(statement, arguments: [index % 10_000 + 1])!.utf8.count
                }
                return total
            }
            XCTAssertGreaterThan(total, 0)
        }
    }

    /// 20,000 cached inserts, then 20,000 cached updates, each in one write transaction.
    func testTwentyThousandCachedInserts() throws {
        let writer = database.writer
        try database.writer.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE bench (id INTEGER PRIMARY KEY, a, b)") }
        measureAsync {
            try await writer.write { db in
                try db.execute(sql: "DELETE FROM bench")
                for index in 0..<20_000 {
                    try db.cachedStatement(sql: "INSERT INTO bench (id, a, b) VALUES (?, ?, ?)").execute(arguments: [index, "name \(index)", Double(index)])
                }
            }
        }
    }

    func testTwentyThousandCachedUpdates() throws {
        let writer = database.writer
        try database.writer.bootstrapWrite { db in
            try db.execute(sql: "CREATE TABLE bench (id INTEGER PRIMARY KEY, a, b)")
            try db.execute(sql: "WITH RECURSIVE c(x) AS (SELECT 0 UNION ALL SELECT x + 1 FROM c LIMIT 20000) INSERT INTO bench SELECT x, 'a', 0 FROM c")
        }
        measureAsync {
            try await writer.write { db in
                for index in 0..<20_000 {
                    try db.cachedStatement(sql: "UPDATE bench SET a = ?, b = ? WHERE id = ?").execute(arguments: ["name \(index)", Double(index), index])
                }
            }
        }
    }
}
