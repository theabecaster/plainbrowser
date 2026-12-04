// PlainSQLite on its step 2 backend (the default `DatabasePool`), same workloads as GRDBBench.

import Foundation
import PlainSQLite

private struct NativeItem: StoredRecord {
    var id: Int64
    var tag: String
    var name: String
    var score: Double?

    static let table = RecordTable(name: "item", columns: ["id", "tag", "name", "score"], primaryKey: ["id"], updateColumns: ["tag", "name", "score"])

    init(row: Row) throws {
        id = try row.decode(Int64.self, at: 0)
        tag = try row.decode(String.self, at: 1)
        name = try row.decode(String.self, at: 2)
        score = try row.decodeIfPresent(Double.self, at: 3)
    }

    func encode(into values: inout ContiguousArray<DatabaseValue>) {
        values += [id.databaseValue, tag.databaseValue, name.databaseValue, score.databaseValue]
    }
}

struct NativeBench: BenchBackend {
    let name = "PlainSQLite"

    private func pool(_ directory: URL, seeded: Bool = true) async throws -> DatabasePool {
        let pool = try DatabasePool(path: directory.appending(path: "plain.sqlite").path, label: "Bench") { _ in }
        if seeded {
            try await pool.write { db in
                if try !db.tableExists("item") {
                    try db.execute(sql: Workload.createItem)
                    try db.execute(sql: Workload.seedItems)
                }
            }
        }
        return pool
    }

    func cursorDecode(_ directory: URL) async throws -> Double {
        let pool = try await pool(directory)
        return try await medianOfWarmReads {
            try await pool.read { db in
                let cursor = try Row.fetchCursor(db, sql: "SELECT id, name, score FROM item")
                var total = 0.0
                while let row = try cursor.next() {
                    total += Double(row[0] as Int64) + (row[2] as Double) + Double((row[1] as String).utf8.count)
                }
                precondition(total > 0)
            }
        }
    }

    func recordFetchAll(_ directory: URL) async throws -> Double {
        let pool = try await pool(directory)
        return try await medianOfWarmReads {
            let items = try await pool.read { db in try NativeItem.fetchAll(db, sql: "SELECT id, tag, name, score FROM item").count }
            precondition(items == Workload.rowCount)
        }
    }

    func cachedInserts(_ directory: URL) async throws -> Double {
        let pool = try await pool(directory, seeded: false)
        try await pool.write { db in try db.execute(sql: Workload.createBench) }
        let start = ContinuousClock.now
        try await pool.write { db in
            for index in 0..<20_000 {
                try db.cachedStatement(sql: Workload.insertBench).execute(arguments: [index, "name \(index)", Double(index)])
            }
        }
        return milliseconds(since: start)
    }

    func cachedUpdates(_ directory: URL) async throws -> Double {
        let pool = try await pool(directory, seeded: false)
        try await pool.write { db in
            try db.execute(sql: Workload.createBench)
            try db.execute(sql: Workload.seedBench)
        }
        let start = ContinuousClock.now
        try await pool.write { db in
            for index in 0..<20_000 {
                try db.cachedStatement(sql: Workload.updateBench).execute(arguments: ["name \(index)", Double(index), index])
            }
        }
        return milliseconds(since: start)
    }

    func thousandStatementWrite(_ directory: URL) async throws -> Double {
        let pool = try await pool(directory)
        let start = ContinuousClock.now
        try await pool.write { db in
            for index in 0..<1_000 {
                try db.cachedStatement(sql: "UPDATE item SET score = ? WHERE id = ?").execute(arguments: [Double(index), index + 1])
            }
        }
        return milliseconds(since: start)
    }

    func readLatencies(_ directory: URL) async throws -> [Double] {
        let pool = try await pool(directory)
        _ = try await pool.read { db in try Int.fetchOne(db, sql: "SELECT 1") }
        var latencies: [Double] = []
        for _ in 0..<2_000 {
            let start = ContinuousClock.now
            _ = try await pool.read { db in try Int.fetchOne(db, sql: "SELECT 1") }
            latencies.append(microseconds(since: start))
        }
        return latencies
    }

    func lookups(_ directory: URL) async throws -> Double {
        let pool = try await pool(directory)
        _ = try await pool.read { db in try Int.fetchOne(db, sql: "SELECT 1") }
        let start = ContinuousClock.now
        let total = try await pool.read { db in
            let statement = try db.cachedStatement(sql: Workload.lookup)
            var total = 0
            for index in 0..<20_000 {
                total += try String.fetchOne(statement, arguments: [index % Workload.rowCount + 1])!.utf8.count
            }
            return total
        }
        precondition(total > 0)
        return milliseconds(since: start)
    }

    func observationLatencies(_ directory: URL) async throws -> [Double] {
        let pool = try await pool(directory, seeded: false)
        try await pool.write { db in try db.execute(sql: "CREATE TABLE syncOutbox (entity TEXT PRIMARY KEY, op TEXT)") }
        let observation = pool.observe(tracking: ["syncOutbox"], removeDuplicates: false) { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM syncOutbox")!
        }
        var iterator = observation.makeAsyncIterator()
        let first = try await iterator.next()
        precondition(first == 0)
        var latencies: [Double] = []
        for index in 1...200 {
            try await pool.write { db in try db.execute(sql: "INSERT INTO syncOutbox VALUES (?, 'x')", arguments: ["e\(index)"]) }
            let start = ContinuousClock.now
            while true {
                let value = try await iterator.next()
                if value == index { break }
            }
            latencies.append(microseconds(since: start))
        }
        return latencies
    }

    func contention(_ directory: URL) async throws -> Double {
        let pool = try await pool(directory)
        let start = ContinuousClock.now
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    for _ in 0..<250 { _ = try await pool.read { db in try Row.fetchOne(db, sql: Workload.contentionQuery) != nil } }
                }
            }
            try await group.waitForAll()
        }
        return milliseconds(since: start)
    }

    func openAndMigrate(_ directory: URL) async throws -> Double {
        let start = ContinuousClock.now
        let pool = try DatabasePool(path: directory.appending(path: "open.sqlite").path, label: "Bench") { _ in }
        var migrator = Migrator()
        for (identifier, sql) in Workload.migrations {
            migrator.registerMigration(identifier) { db in try db.execute(sql: sql) }
        }
        try migrator.migrate(pool)
        _ = try await pool.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM tab") }
        let elapsed = milliseconds(since: start)
        try pool.close()
        return elapsed
    }

    func mixedWorkloadMemory(_ directory: URL) async throws -> Double {
        let before = physicalFootprintMB()
        let pool = try await pool(directory)
        try await pool.write { db in try db.execute(sql: Workload.createBench) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for task in 0..<5 {
                group.addTask {
                    for round in 0..<40 {
                        _ = try await pool.read { db in try NativeItem.fetchAll(db, sql: "SELECT id, tag, name, score FROM item WHERE id % 5 = ?", arguments: [task]).count }
                        try await pool.write { db in
                            for index in 0..<50 {
                                let id = task * 100_000 + round * 100 + index
                                try db.cachedStatement(sql: Workload.insertBench).execute(arguments: [id, "x", 1.0])
                            }
                        }
                        _ = try await pool.read { db in try String.fetchAll(db, sql: "SELECT name FROM item WHERE name LIKE ?", arguments: ["item \(round)%"]) }
                    }
                }
            }
            try await group.waitForAll()
        }
        if ProcessInfo.processInfo.environment["BENCH_HOLD"] != nil {
            FileHandle.standardError.write(Data("open files: \(openFileCount(in: directory))\n".utf8))
            try await Task.sleep(for: .seconds(3)) // `heap <pid>` with the pool open
        }
        return physicalFootprintMB() - before
    }

    func profileReads(_ directory: URL) async throws {
        let pool = try await pool(directory)
        for _ in 0..<4_000 {
            _ = try await pool.read { db in
                let cursor = try Row.fetchCursor(db, sql: "SELECT id, name, score FROM item")
                var total = 0.0
                while let row = try cursor.next() {
                    total += Double(row[0] as Int64) + (row[2] as Double) + Double((row[1] as String).utf8.count)
                }
                return Int(total)
            }
        }
    }
}
