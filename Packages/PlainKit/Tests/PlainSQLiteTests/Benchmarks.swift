import Foundation
import PlainSQLite
import XCTest

/// Design section 10, P4: the step 1 numbers step 2 must match or beat (clock, CPU, memory).
final class Benchmarks: XCTestCase {
    var database: TestDatabase!

    override func setUpWithError() throws {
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
}
