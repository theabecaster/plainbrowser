import Foundation
@testable import PlainSQLite
import PlainTestSupport
import Synchronization
import Testing

/// Behavior of GRDB 7.12 that a differential fuzzer found the native backend must follow, each as
/// its smallest reproducer.
@Suite struct FuzzFindingsTests {
    /// A statement that fails outside a transaction rolls its implicit transaction back. As on
    /// GRDB, `afterNextTransaction` callbacks do not hear of it: they wait for the next real
    /// transaction.
    @Test(arguments: WriterKind.allCases)
    func aFailedStatementLeavesCallbacksPending(_ kind: WriterKind) async throws {
        let database = try TestDatabase(kind)
        try database.writer.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE t (id INTEGER PRIMARY KEY); INSERT INTO t VALUES (1)") }
        let log = Mutex<[String]>([])
        try await database.writer.writeWithoutTransaction { db in
            db.afterNextTransaction(onCommit: { _ in log.withLock { $0.append("commit") } }, onRollback: { _ in log.withLock { $0.append("rollback") } })
            _ = try? db.execute(sql: "INSERT INTO t VALUES (1)") // UNIQUE constraint failed
            try db.execute(sql: "INSERT INTO t VALUES (2)")
        }
        #expect(log.withLock { $0 } == ["commit"])
    }

    /// A statement that rolls the whole transaction back by failing (`INSERT OR ROLLBACK`,
    /// `RAISE(ROLLBACK)`) is not reported either, and the write's own ROLLBACK then finds no
    /// transaction: the callback stays pending until the next one commits.
    @Test func aStatementThatRollsBackByFailingLeavesCallbacksPending() async throws {
        let database = try TestDatabase(.memory)
        try database.writer.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE t (id INTEGER PRIMARY KEY); INSERT INTO t VALUES (1)") }
        let log = Mutex<[String]>([])
        _ = try? await database.writer.write { db in
            db.afterNextTransaction(onCommit: { _ in log.withLock { $0.append("commit") } }, onRollback: { _ in log.withLock { $0.append("rollback") } })
            try db.execute(sql: "INSERT OR ROLLBACK INTO t VALUES (1)")
        }
        try await database.writer.write { db in try db.execute(sql: "INSERT INTO t VALUES (2)") }
        #expect(log.withLock { $0 } == ["commit"])
    }

    /// A cached statement that SQLite prepares again after a schema change, run outside a
    /// transaction: SQLite rolls the first attempt back and commits the second.
    /// `afterNextTransaction` must hear a commit.
    @Test(arguments: WriterKind.allCases)
    func aCommitAfterAReprepareIsReportedAsACommit(_ kind: WriterKind) async throws {
        let database = try TestDatabase(kind)
        try database.writer.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE t (id INTEGER PRIMARY KEY, x); CREATE TABLE other (y)") }
        let log = Mutex<[String]>([])
        try await database.writer.writeWithoutTransaction { db in
            try db.cachedStatement(sql: "INSERT INTO t (x) VALUES (?)").execute(arguments: [1])
            try db.execute(sql: "ALTER TABLE other ADD COLUMN z")
            db.afterNextTransaction(onCommit: { _ in log.withLock { $0.append("commit") } }, onRollback: { _ in log.withLock { $0.append("rollback") } })
            try db.cachedStatement(sql: "INSERT INTO t (x) VALUES (?)").execute(arguments: [2])
        }
        #expect(try await database.writer.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM t") } == 2)
        #expect(log.withLock { $0 } == ["commit"])
    }

    /// The same as an observation sees it, on a file database: an in-memory one prepares again
    /// without the rollback.
    @Test func aCommitAfterAReprepareReachesObservations() async throws {
        let database = try TestDatabase(.pool)
        try database.writer.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE t (id INTEGER PRIMARY KEY, x); CREATE TABLE other (y)") }
        let counts = Collector(database.writer.observe(tracking: ["t"], removeDuplicates: false) { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM t")!
        })
        try await counts.wait { $0 == [0] }
        // As Storage writes: a cached statement, here inside a transaction.
        try await database.writer.write { db in try db.cachedStatement(sql: "INSERT INTO t (x) VALUES (?)").execute(arguments: [1]) }
        try await counts.wait { $0.last == 1 }
        try await database.writer.write { db in try db.execute(sql: "ALTER TABLE other ADD COLUMN z") }
        try await database.writer.writeWithoutTransaction { db in try db.cachedStatement(sql: "INSERT INTO t (x) VALUES (?)").execute(arguments: [2]) }
        let values = try await counts.wait(timeout: 5) { $0.last == 2 }
        #expect(values.last == 2)
    }

    /// `Row.fetchAll` on a cached `SELECT *` reads the column names before the first step, and
    /// SQLite prepares the statement again at that step: the first fetch must not return rows with
    /// the old columns.
    @Test(arguments: WriterKind.allCases)
    func fetchAllOnACachedStatementFollowsSchemaChanges(_ kind: WriterKind) async throws {
        let database = try TestDatabase(kind)
        try database.writer.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE t (id INTEGER PRIMARY KEY, x); INSERT INTO t VALUES (1, 'a')") }
        let read: @Sendable (Database) throws -> [String] = { db in
            try Row.fetchAll(db.cachedStatement(sql: "SELECT * FROM t")).first?.columnNames ?? []
        }
        #expect(try await database.writer.write(read) == ["id", "x"])
        let columns = try await database.writer.write { db in
            try db.execute(sql: "ALTER TABLE t ADD COLUMN y DEFAULT 'new'")
            return try read(db)
        }
        #expect(columns == ["id", "x", "y"])
    }

    /// A statement run after its `write` was rolled back from inside (`INSERT OR ROLLBACK`) throws
    /// "Transaction was aborted", yet `PRAGMA foreign_keys = OFF` takes effect: SQLite applies a
    /// flag pragma when it prepares it. A later insert that breaks the foreign key must go through,
    /// so a cached statement compiled with the check must be dropped when it fails.
    @Test func cachedStatementsFollowAForeignKeysPragma() async throws {
        // On the fuzzer's schema (seed 7893): a two-table schema does not show it.
        let writer = try InMemoryDatabase(label: "PlainSQLiteFuzz", prepare: FuzzEnv().prepare)
        try writer.bootstrapWrite { db in try db.execute(sql: FuzzSchema.all) }
        let insert: @Sendable (Database) throws -> Void = { db in
            try db.cachedStatement(sql: "INSERT INTO historyVisit (placeID, date, kind) VALUES (?, ?, ?)").execute(arguments: [999, 1, 2])
        }
        await #expect(throws: DatabaseError.self) { try await writer.write(insert) }
        _ = try? await writer.write { db in
            _ = try? db.makeStatement(sql: "INSERT OR ROLLBACK INTO tab (id, position) VALUES (?, ?)").execute(arguments: ["t2", 5])
            _ = try? db.execute(sql: "PRAGMA foreign_keys = OFF")
        }
        #expect(try await writer.writeWithoutTransaction { db in try Int.fetchOne(db, sql: "PRAGMA foreign_keys") } == 0)
        try await writer.write(insert)
    }

    /// Registered after that callback's write committed (seed 150).
    @Test(arguments: WriterKind.allCases)
    func aCallbackRegisteredFromACallbackWaitsForTheNextTransaction(_ kind: WriterKind) async throws {
        let database = try TestDatabase(kind)
        try database.writer.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE t (x)") }
        let log = Mutex<[String]>([])
        try await database.writer.write { db in
            db.afterNextTransaction(onCommit: { db in
                log.withLock { $0.append("first") }
                try? db.execute(sql: "INSERT INTO t VALUES (1)")
            }, onRollback: { _ in })
            db.afterNextTransaction(onCommit: { db in
                log.withLock { $0.append("second") }
                db.afterNextTransaction(onCommit: { _ in log.withLock { $0.append("nested") } }, onRollback: { _ in })
            }, onRollback: { _ in })
            try db.execute(sql: "INSERT INTO t VALUES (0)")
        }
        #expect(log.withLock { $0 }.sorted() == ["first", "second"])
        try await database.writer.write { db in try db.execute(sql: "INSERT INTO t VALUES (2)") }
        #expect(log.withLock { $0 }.sorted() == ["first", "nested", "second"])
    }

    /// Seed 293: the commit of a callback's own write is reported although a later statement of the
    /// same operation fails.
    @Test(arguments: WriterKind.allCases)
    func aCallbackWriteIsReportedBeforeALaterFailure(_ kind: WriterKind) async throws {
        let database = try TestDatabase(kind)
        try database.writer.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE t (x PRIMARY KEY)") }
        let log = Mutex<[String]>([])
        try await database.writer.writeWithoutTransaction { db in
            db.afterNextTransaction(onCommit: { db in
                db.afterNextTransaction(onCommit: { _ in log.withLock { $0.append("nested commit") } }, onRollback: { _ in })
                try? db.execute(sql: "INSERT INTO t VALUES (2)")
            }, onRollback: { _ in })
            try db.execute(sql: "INSERT INTO t VALUES (1)")
            _ = try? db.execute(sql: "INSERT INTO t VALUES (1)") // UNIQUE constraint failed
        }
        #expect(log.withLock { $0 } == ["nested commit"])
    }

}
