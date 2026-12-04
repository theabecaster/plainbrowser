import Foundation
import PlainSQLite
import Synchronization
import Testing

/// Table-level observation (design section 4), on both writers.
@Suite struct ObservationTests {
    /// The schema spells the observed table `syncOutbox`; the tests track it as `SYNCOUTBOX` and
    /// `syncoutbox`, so names must compare case-insensitively.
    func make(_ kind: WriterKind) throws -> TestDatabase {
        let database = try TestDatabase(kind)
        try database.writer.bootstrapWrite { db in
            try db.execute(sql: """
                CREATE TABLE syncOutbox (entity TEXT PRIMARY KEY, op TEXT);
                CREATE TABLE source (id INTEGER PRIMARY KEY, name TEXT);
                CREATE TABLE other (x);
                CREATE TRIGGER source_out AFTER INSERT ON source BEGIN
                    INSERT OR REPLACE INTO syncOutbox (entity, op) VALUES ('source/' || NEW.id, 'upsert');
                END;
                """)
        }
        return database
    }

    func countStream(_ database: TestDatabase, tracking: Set<String>, removeDuplicates: Bool) -> Collector<Int> {
        Collector(database.writer.observe(tracking: tracking, removeDuplicates: removeDuplicates) { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM syncOutbox")!
        })
    }

    @Test(arguments: WriterKind.allCases)
    func firstValueThenOneValuePerChange(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let values = countStream(database, tracking: ["syncOutbox"], removeDuplicates: false)
        #expect(try await values.wait { $0 == [0] } == [0])
        try await database.writer.write { db in try db.execute(sql: "INSERT INTO syncOutbox VALUES ('a', 'x')") }
        #expect(try await values.wait { $0.last == 1 }.last == 1)
        try await database.writer.write { db in try db.execute(sql: "INSERT INTO syncOutbox VALUES ('b', 'x')") }
        #expect(try await values.wait { $0.last == 2 }.last == 2)
    }

    @Test(arguments: WriterKind.allCases)
    func untrackedTablesDoNotNotify(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let values = countStream(database, tracking: ["syncOutbox"], removeDuplicates: false)
        try await values.wait { $0 == [0] }
        try await database.writer.write { db in try db.execute(sql: "INSERT INTO other VALUES (1)") }
        try await database.writer.write { db in try db.execute(sql: "INSERT INTO syncOutbox VALUES ('a', 'x')") }
        #expect(try await values.wait { $0.last == 1 } == [0, 1])
    }

    /// A trigger write, `DELETE` without `WHERE` (no truncate shortcut) and a count-preserving
    /// `INSERT OR REPLACE` each notify, with the table tracked in another case.
    @Test(arguments: WriterKind.allCases)
    func camelCaseTablesTrackTriggersTruncatesAndReplaces(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let values = countStream(database, tracking: ["SYNCOUTBOX"], removeDuplicates: false)
        try await values.wait { $0 == [0] }

        try await database.writer.write { db in try db.execute(sql: "INSERT INTO source (name) VALUES ('a')") }
        #expect(try await values.wait { $0 == [0, 1] } == [0, 1])

        try await database.writer.write { db in try db.execute(sql: "INSERT OR REPLACE INTO syncoutbox VALUES ('source/1', 'delete')") }
        #expect(try await values.wait { $0 == [0, 1, 1] } == [0, 1, 1])

        try await database.writer.write { db in try db.execute(sql: "DELETE FROM syncOutbox") }
        #expect(try await values.wait { $0 == [0, 1, 1, 0] } == [0, 1, 1, 0])
    }

    @Test(arguments: WriterKind.allCases)
    func removeDuplicatesSkipsEqualValues(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let values = countStream(database, tracking: ["syncoutbox"], removeDuplicates: true)
        try await values.wait { $0 == [0] }
        try await database.writer.write { db in try db.execute(sql: "INSERT INTO syncOutbox VALUES ('a', 'x')") }
        try await database.writer.write { db in try db.execute(sql: "UPDATE syncOutbox SET op = 'y'") }
        try await database.writer.write { db in try db.execute(sql: "INSERT INTO syncOutbox VALUES ('b', 'x')") }
        // Bursts coalesce, so a loaded machine may skip the 1. The update never yields a repeat.
        let seen = try await values.wait { $0.last == 2 }
        #expect(seen == [0, 1, 2] || seen == [0, 2])
    }

    @Test(arguments: WriterKind.allCases)
    func aFetchErrorEndsTheStream(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let values = Collector(database.writer.observe(tracking: ["other"], removeDuplicates: false) { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM missing")!
        })
        let deadline = Date().addingTimeInterval(5)
        while values.error == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(values.error is DatabaseError)
        #expect(values.snapshot.isEmpty)
    }

    /// An iterator dropped early, or a loop that breaks, stops the observation: later writes to
    /// the tracked table run no fetch.
    @Test(arguments: WriterKind.allCases)
    func earlyExitStopsFetching(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let fetches = Mutex(0)
        let observation = database.writer.observe(tracking: ["syncOutbox"], removeDuplicates: false) { db in
            fetches.withLock { $0 += 1 }
            return try Int.fetchOne(db, sql: "SELECT count(*) FROM syncOutbox")!
        }

        // A dropped iterator.
        do {
            var iterator = observation.makeAsyncIterator()
            #expect(try await iterator.next() == 0)
        }
        // A loop that breaks after one change.
        for try await count in observation where count == 0 {
            try await database.writer.write { db in try db.execute(sql: "INSERT INTO syncOutbox VALUES ('a', 'x')") }
            break
        }
        // A cancelled consumer.
        let consumer = Task { for try await _ in observation {} }
        try await Task.sleep(for: .milliseconds(100))
        consumer.cancel()
        _ = try? await consumer.value

        try await Task.sleep(for: .milliseconds(200)) // let the producers wind down
        let before = fetches.withLock { $0 }
        for index in 0..<5 {
            try await database.writer.write { db in try db.execute(sql: "INSERT INTO syncOutbox VALUES ('b\(index)', 'x')") }
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(fetches.withLock { $0 } == before)
    }

    @Test func eachIteratorObservesOnItsOwn() async throws {
        let database = try make(.memory)
        let observation = database.writer.observe(tracking: ["syncOutbox"], removeDuplicates: false) { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM syncOutbox")!
        }
        let first = Collector(observation)
        let second = Collector(observation)
        try await first.wait { $0 == [0] }
        try await second.wait { $0 == [0] }
        try await database.writer.write { db in try db.execute(sql: "INSERT INTO syncOutbox VALUES ('a', 'x')") }
        #expect(try await first.wait { $0.last == 1 } == [0, 1])
        #expect(try await second.wait { $0.last == 1 } == [0, 1])
    }
}
