import Foundation
import PlainSQLite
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
        #expect(try await values.wait { $0.last == 2 } == [0, 1, 2])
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

    @Test(arguments: WriterKind.allCases)
    func endingTheIterationStopsTheObservation(_ kind: WriterKind) async throws {
        let database = try make(kind)
        let stream = database.writer.observe(tracking: ["syncOutbox"], removeDuplicates: false) { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM syncOutbox")!
        }
        var iterator = stream.makeAsyncIterator()
        #expect(try await iterator.next() == 0)
        // Dropping the stream and its iterator terminates it; later writes must still work.
        _ = consume iterator
        try await database.writer.write { db in try db.execute(sql: "INSERT INTO syncOutbox VALUES ('a', 'x')") }
        #expect(try await database.writer.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM syncOutbox") } == 1)
    }
}
