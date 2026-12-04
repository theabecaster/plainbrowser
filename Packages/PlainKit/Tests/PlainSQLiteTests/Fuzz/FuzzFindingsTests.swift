import Foundation
@testable import PlainSQLite
import Synchronization
import Testing

/// The differences from GRDB 7.12 that the differential fuzzer found in the step 2 backend, each
/// as its smallest reproducer (lane Z). Every test states GRDB's behavior and passes on the GRDB
/// backend; on the native backend it is a known issue until the backend is fixed. When a fix
/// lands, the known issue stops occurring, the test fails, and the `withKnownIssue` wrapper and
/// the matching `KNOWN (Zn)` steering in the fuzzer are to be removed.
@Suite struct FuzzFindingsTests {
    static let isNative = testBackend == .native

    /// Z1. A statement that fails outside a transaction rolls its implicit transaction back.
    /// GRDB does not report that to `afterNextTransaction` callbacks: they wait for the next real
    /// transaction. The step 2 backend calls `onRollback` and drops the callback, so the commit
    /// that follows is never reported.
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
        withKnownIssue("Z1: a failed statement delivers afterNextTransaction callbacks as a rollback") {
            #expect(log.withLock { $0 } == ["commit"])
        } when: { Self.isNative }
    }

    /// Z1, inside a transaction: a statement that rolls the whole transaction back by failing
    /// (`INSERT OR ROLLBACK`, `RAISE(ROLLBACK)`) is not reported either; GRDB reports the write's
    /// own ROLLBACK that follows... which finds no transaction, so the callback stays pending
    /// until the next transaction commits.
    @Test func aStatementThatRollsBackByFailingLeavesCallbacksPending() async throws {
        let database = try TestDatabase(.memory)
        try database.writer.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE t (id INTEGER PRIMARY KEY); INSERT INTO t VALUES (1)") }
        let log = Mutex<[String]>([])
        _ = try? await database.writer.write { db in
            db.afterNextTransaction(onCommit: { _ in log.withLock { $0.append("commit") } }, onRollback: { _ in log.withLock { $0.append("rollback") } })
            try db.execute(sql: "INSERT OR ROLLBACK INTO t VALUES (1)")
        }
        try await database.writer.write { db in try db.execute(sql: "INSERT INTO t VALUES (2)") }
        withKnownIssue("Z1: a statement that rolls back by failing delivers the callbacks as a rollback") {
            #expect(log.withLock { $0 } == ["commit"])
        } when: { Self.isNative }
    }

    /// Z3. A cached statement that SQLite prepares again (the schema changed since it was
    /// prepared), run outside a transaction: SQLite rolls the first attempt back and commits the
    /// second. The step 2 backend takes that for a rollback: `afterNextTransaction` gets
    /// `onRollback` although the row is committed.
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
        withKnownIssue("Z3: a commit after SQLite re-prepared the statement is reported as a rollback") {
            #expect(log.withLock { $0 } == ["commit"])
        } when: { Self.isNative }
    }

    /// Z3, as an observation sees it: the committed change is never delivered. On a file database
    /// it takes no more than a schema change in an earlier transaction (an in-memory database
    /// re-prepares without the rollback in that case).
    @Test func aCommitAfterAReprepareReachesObservations() async throws {
        let database = try TestDatabase(.pool)
        try database.writer.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE t (id INTEGER PRIMARY KEY, x); CREATE TABLE other (y)") }
        let counts = Collector(database.writer.observe(tracking: ["t"], removeDuplicates: false) { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM t")!
        })
        try await counts.wait { $0 == [0] }
        // A record's insert, as Storage writes: a cached statement, here inside a transaction.
        try await database.writer.write { db in try db.cachedStatement(sql: "INSERT INTO t (x) VALUES (?)").execute(arguments: [1]) }
        try await counts.wait { $0.last == 1 }
        try await database.writer.write { db in try db.execute(sql: "ALTER TABLE other ADD COLUMN z") }
        // The same cached statement, outside a transaction, after the schema changed.
        try await database.writer.writeWithoutTransaction { db in try db.cachedStatement(sql: "INSERT INTO t (x) VALUES (?)").execute(arguments: [2]) }
        let values = try await counts.wait(timeout: Self.isNative ? 1 : 5) { $0.last == 2 }
        withKnownIssue("Z3: the observation never hears of a commit that followed a re-prepare") {
            #expect(values.last == 2)
        } when: { Self.isNative }
    }

    /// Z4. `Row.fetchAll` on a cached `SELECT *` reads the column names before the first step.
    /// After a schema change SQLite prepares the statement again at that step, so the first fetch
    /// returns rows with the old columns. GRDB dropped the statement from its cache and returns
    /// the new ones.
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
        withKnownIssue("Z4: Row.fetchAll on a cached SELECT * returns the columns from before the schema change") {
            #expect(columns == ["id", "x", "y"])
        } when: { Self.isNative }
    }

    /// Z6. A statement run after its `write` was rolled back from inside (`INSERT OR ROLLBACK`)
    /// throws "Transaction was aborted" on both backends, and SQLite runs it all the same: here
    /// `PRAGMA foreign_keys = OFF` takes effect. GRDB's cached statements follow the new setting;
    /// the step 2 backend's keep enforcing the foreign key they were compiled with.
    @Test func cachedStatementsFollowAForeignKeysPragma() async throws {
        let database = try TestDatabase(.memory)
        try database.writer.bootstrapWrite { db in
            try db.execute(sql: "PRAGMA foreign_keys = ON; CREATE TABLE p (id INTEGER PRIMARY KEY); CREATE TABLE c (pid REFERENCES p(id)); CREATE TABLE u (id INTEGER PRIMARY KEY); INSERT INTO u VALUES (1)")
        }
        let insert: @Sendable (Database) throws -> Void = { db in try db.cachedStatement(sql: "INSERT INTO c VALUES (?)").execute(arguments: [5]) }
        await #expect(throws: DatabaseError.self) { try await database.writer.write(insert) }
        _ = try? await database.writer.write { db in
            _ = try? db.execute(sql: "INSERT OR ROLLBACK INTO u VALUES (1)")
            _ = try? db.execute(sql: "PRAGMA foreign_keys = OFF")
        }
        #expect(try await database.writer.read { db in try Int.fetchOne(db, sql: "PRAGMA foreign_keys") } == 0)
        try await withKnownIssue("Z6: a cached statement keeps the foreign key check it was compiled with") {
            try await database.writer.write(insert)
        } when: { Self.isNative }
    }
}
