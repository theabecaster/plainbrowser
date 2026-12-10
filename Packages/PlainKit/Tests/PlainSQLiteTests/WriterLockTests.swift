import Foundation
@testable import PlainSQLite
import SQLite3
import Synchronization
import Testing

/// The writer's busy timeout (`writerBusyTimeoutMilliseconds`). A READONLY reader holds SQLite's
/// WAL write lock for a moment while it re-reads a torn WAL index header; a write that starts
/// then must wait for it, not fail. Here a second connection holds the lock on purpose.
@Suite struct WriterLockTests {
    /// A file pool and a second, raw connection on the same file.
    final class Files: Sendable {
        let directory: URL
        let pool: NativeDatabasePool
        let path: String

        init(writerBusyTimeout: Int32 = writerBusyTimeoutMilliseconds) throws {
            directory = try TestFolders.make("PlainSQLiteTests-lock")
            path = directory.appending(path: "db.sqlite").path
            pool = try NativeDatabasePool(path: path, label: "WriterLockTests", writerBusyTimeout: writerBusyTimeout, prepare: { _ in })
            try pool.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE t (x)") }
        }

        deinit {
            try? pool.close()
            TestFolders.remove(directory)
        }

        func rows() async throws -> [Int] {
            try await pool.read { db in try Int.fetchAll(db, sql: "SELECT x FROM t ORDER BY x") }
        }
    }

    /// Holds the WAL write lock from another connection (`BEGIN IMMEDIATE`) until `release`.
    final class LockHolder: @unchecked Sendable {
        private let raw: RawSQLite
        /// The timed release's own serial queue. GCD gives a serial queue's work a thread when it
        /// is due; `DispatchQueue.global()` waits until fewer of the process's pool threads than
        /// cores are busy at its priority or above. With the other suites running, a 3-core CI
        /// runner gave the release that thread seconds late: the suite took 4 to 5 s where it
        /// takes 0.4, and once all three timed releases came after the writer's 5 s limit
        /// (2026-12-10).
        private let queue = DispatchQueue(label: "WriterLockTests.release", qos: .userInteractive)
        private let failure = Mutex<String?>(nil)

        init(path: String) throws {
            raw = try RawSQLite(path: path)
            try raw.execute("BEGIN IMMEDIATE TRANSACTION")
        }

        func release() throws {
            try raw.execute("COMMIT TRANSACTION")
        }

        /// Releases the lock `seconds` from now, from another thread.
        func release(after seconds: Double) {
            queue.asyncAfter(deadline: .now() + seconds) {
                do { try self.release() } catch { self.failure.withLock { $0 = "\(error)" } }
            }
        }

        /// Why the timed release failed (the lock is then still held), or nil.
        var releaseFailure: String? { failure.withLock { $0 } }
    }

    /// The lock frees after 0.3 s: the write waits for it and commits. Without a busy timeout it
    /// failed at once with "database is locked".
    @Test func aWriteWaitsForALockHeldBriefly() async throws {
        let files = try Files()
        let holder = try LockHolder(path: files.path)
        let start = ContinuousClock.now
        holder.release(after: 0.3)
        // Also when the write throws: a release that failed is why the lock stayed.
        defer { #expect(holder.releaseFailure == nil) }
        try await files.pool.write { db in try db.execute(sql: "INSERT INTO t VALUES (1)") }
        #expect(ContinuousClock.now - start >= .milliseconds(250), "the write did not wait for the lock")
        #expect(try await files.rows() == [1])
    }

    /// The same for a write outside a transaction: its statement's own transaction waits too.
    @Test func anAutocommitWriteWaitsForALockHeldBriefly() async throws {
        let files = try Files()
        let holder = try LockHolder(path: files.path)
        let start = ContinuousClock.now
        holder.release(after: 0.3)
        // Also when the write throws: a release that failed is why the lock stayed.
        defer { #expect(holder.releaseFailure == nil) }
        try await files.pool.writeWithoutTransaction { db in try db.execute(sql: "INSERT INTO t VALUES (2)") }
        #expect(ContinuousClock.now - start >= .milliseconds(250), "the write did not wait for the lock")
        #expect(try await files.rows() == [2])
    }

    /// A lock held past the limit fails the write with SQLITE_BUSY after about the limit: an
    /// error the caller sees, never a hang and never a write that returns without committing.
    @Test func aLockHeldPastTheLimitFailsTheWrite() async throws {
        let files = try Files(writerBusyTimeout: 200)
        let holder = try LockHolder(path: files.path)
        let start = ContinuousClock.now
        do {
            try await files.pool.write { db in try db.execute(sql: "INSERT INTO t VALUES (3)") }
            Issue.record("the write returned while another connection held the lock")
        } catch let error as DatabaseError {
            #expect(error.resultCode == SQLITE_BUSY)
        }
        let waited = ContinuousClock.now - start
        #expect(waited >= .milliseconds(150) && waited < .seconds(5), "waited \(waited)")
        try holder.release()
        #expect(try await files.rows() == [], "the failed write left a row")
        // The writer is fine afterwards.
        try await files.pool.write { db in try db.execute(sql: "INSERT INTO t VALUES (4)") }
        #expect(try await files.rows() == [4])
    }

    /// A TRUNCATE checkpoint that a reader's snapshot blocks still answers SQLITE_BUSY at once
    /// (its callers retry later); it never holds the writer queue for the busy timeout.
    @Test func aBlockedCheckpointDoesNotWait() async throws {
        let files = try Files()
        try await files.pool.write { db in try db.execute(sql: "INSERT INTO t VALUES (5)") }
        let reader = try RawSQLite(path: files.path)
        try reader.execute("BEGIN DEFERRED TRANSACTION")
        _ = try reader.query("SELECT count(*) FROM t")
        try await files.pool.write { db in try db.execute(sql: "INSERT INTO t VALUES (6)") }
        let start = ContinuousClock.now
        await #expect(throws: DatabaseError.self) {
            try await files.pool.writeWithoutTransaction { db in try db.checkpoint(.truncate) }
        }
        #expect(ContinuousClock.now - start < .seconds(1), "the checkpoint waited for the reader")
        try reader.execute("COMMIT TRANSACTION")
        // The writer's own busy timeout is back after the checkpoint.
        let holder = try LockHolder(path: files.path)
        let waitStart = ContinuousClock.now
        holder.release(after: 0.3)
        // Also when the write throws: a release that failed is why the lock stayed.
        defer { #expect(holder.releaseFailure == nil) }
        try await files.pool.write { db in try db.execute(sql: "INSERT INTO t VALUES (7)") }
        #expect(ContinuousClock.now - waitStart >= .milliseconds(250), "the write did not wait for the lock")
        #expect(try await files.rows() == [5, 6, 7])
    }
}
