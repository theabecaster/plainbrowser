import Foundation
@testable import PlainSQLite
import SQLite3
import Synchronization
import Testing

/// Concurrency stress (lane Z): readers against a writer, cancellation at every point of an
/// operation, `close()` and `releaseMemory()` racing work, observations starting and stopping
/// under writes, and a reader pool with more callers than readers.
///
/// Every test runs on `testBackend` (native by default, `PLAIN_SQLITE_BACKEND=grdb` to compare);
/// the checks of the step 2 backend's own state (reader slots, registered observers) apply to the
/// native backend only. A hang (a deadlock, or a continuation never resumed) stops the process
/// with a message; a continuation resumed twice traps by itself.
///
///     swift test --filter FuzzStressTests
///     swift test --sanitize=thread --filter FuzzStressTests
///     PLAIN_STRESS_SCALE=20 swift test --filter FuzzStressTests
@Suite struct FuzzStressTests {
    /// A database of `testBackend`, with the native pool's internals at hand when it is one.
    final class Stress: Sendable {
        let writer: any DatabaseWriter
        let nativePool: NativeDatabasePool?
        let nativeWriter: SerialConnection?
        private let folder: FuzzFolder?

        init(_ kind: WriterKind, readerCount: Int = 5, schema: String) throws {
            switch (kind, testBackend) {
            case (.pool, .native):
                let folder = try FuzzFolder()
                let pool = try NativeDatabasePool(path: folder.path("db.sqlite"), label: "PlainSQLiteStress", readerCount: readerCount, prepare: { _ in })
                (self.folder, nativePool, nativeWriter, writer) = (folder, pool, pool.writer, DatabasePool(native: pool))
            case (.pool, .grdb):
                let folder = try FuzzFolder()
                (self.folder, nativePool, nativeWriter) = (folder, nil, nil)
                writer = try DatabasePool(path: folder.path("db.sqlite"), label: "PlainSQLiteStress", backend: .grdb) { _ in }
            case (.memory, let backend):
                let database = try InMemoryDatabase(label: "PlainSQLiteStress", backend: backend) { _ in }
                (folder, nativePool, writer) = (nil, nil, database)
                nativeWriter = (database.base as? NativeInMemoryDatabase)?.writer
            }
            try writer.bootstrapWrite { db in try db.execute(sql: schema) }
        }

        deinit { try? writer.close() }

        /// Native pool: no reader is handed out, none is opening, nobody waits, and every open
        /// reader is idle. Polls briefly: a release may still be on its way on a reader's queue.
        func expectNoLeakedReaders(_ what: String, sourceLocation: SourceLocation = #_sourceLocation) async {
            guard let nativePool else { return }
            let deadline = Date().addingTimeInterval(5)
            var snapshot = nativePool.readers.snapshot
            while snapshot.inUse != 0 || snapshot.opening != 0 || snapshot.waiters != 0 || snapshot.opened != snapshot.idle {
                guard Date() < deadline else {
                    Issue.record("\(what): reader slots leaked: \(snapshot)", sourceLocation: sourceLocation)
                    return
                }
                try? await Task.sleep(for: .milliseconds(1))
                snapshot = nativePool.readers.snapshot
            }
            #expect(snapshot.opened <= nativePool.readers.maximumCount, "\(what)", sourceLocation: sourceLocation)
        }

        /// Native: no observer is left registered on the writer.
        func expectNoRegisteredObservers(_ what: String, sourceLocation: SourceLocation = #_sourceLocation) async {
            guard let nativeWriter else { return }
            let deadline = Date().addingTimeInterval(5)
            while true {
                let count = await nativeWriter.onQueue { $0.registry!.tables.count }
                if count == 0 { return }
                guard Date() < deadline else {
                    Issue.record("\(what): \(count) observed tables still registered", sourceLocation: sourceLocation)
                    return
                }
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
    }

    /// Keeps SQLite busy for a few milliseconds, so a cancel can land inside the statement.
    static let slowSQL = "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c LIMIT 150000) SELECT count(*) FROM c"

    static func isExpectedEnd(_ error: any Error) -> Bool { error is CancellationError || error is DatabaseError }

    /// GRDB 7.12's pool observations deadlock under load: `ValueConcurrentObserver.asyncFetch`
    /// asks the pool for a reader from inside a reader's queue, so with every reader busy
    /// re-fetching, each waits for one (seen by lane Z on the step 1 backend). The tests that put
    /// many observations on a pool therefore run on the native backend, and on GRDB in memory only.
    static func observationsSurviveLoad(_ kind: WriterKind) -> Bool { testBackend == .native || kind == .memory }

    // MARK: Snapshots

    /// Readers run against one writer whose transactions move money between accounts. A read sees
    /// each transaction wholly or not at all: the total never changes, ledger entries come in
    /// pairs, and one reader never goes back in time. Transactions that throw, or are cancelled
    /// before they return, leave nothing behind.
    @Test(arguments: WriterKind.allCases)
    func readsSeeWholeTransactions(_ kind: WriterKind) async throws {
        let database = try Stress(kind, schema: """
            CREATE TABLE account (id INTEGER PRIMARY KEY, balance INTEGER NOT NULL);
            CREATE TABLE ledger (id INTEGER PRIMARY KEY AUTOINCREMENT, attempt INTEGER NOT NULL, amount INTEGER NOT NULL);
            CREATE TABLE version (id INTEGER PRIMARY KEY CHECK (id = 1), value INTEGER NOT NULL);
            INSERT INTO version VALUES (1, 0);
            WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 8) INSERT INTO account SELECT x, 1000 FROM c;
            """)
        let writer = database.writer
        let attempts = 300 * FuzzConfig.stressScale
        let done = Atomic<Bool>(false)

        try await fuzzDeadline(120 + Double(attempts) / 10, "readsSeeWholeTransactions(\(kind))") {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for reader in 0..<6 {
                    group.addTask {
                        var lastVersion = -1
                        var reads = 0
                        while !done.load(ordering: .relaxed) || reads < 20 {
                            reads += 1
                            let (total, entries, ledgerSum, version) = try await writer.read { db in
                                // Several statements: one snapshot must serve them all.
                                let total = try Int.fetchOne(db, sql: "SELECT sum(balance) FROM account")!
                                let entries = try Int.fetchOne(db.cachedStatement(sql: "SELECT count(*) FROM ledger"))!
                                let ledgerSum = try Int.fetchOne(db, sql: "SELECT coalesce(sum(amount), 0) FROM ledger")!
                                let version = try Int.fetchOne(db, sql: "SELECT value FROM version")!
                                return (total, entries, ledgerSum, version)
                            }
                            #expect(total == 8_000, "reader \(reader) saw half a transfer")
                            #expect(entries % 2 == 0 && ledgerSum == 0, "reader \(reader) saw half a ledger pair")
                            #expect(entries == version * 2, "reader \(reader): ledger and version disagree")
                            #expect(version >= lastVersion, "reader \(reader) went back in time: \(lastVersion) then \(version)")
                            lastVersion = version
                            if total != 8_000 || version < lastVersion { break }
                        }
                    }
                }

                var rng = FuzzRNG(seed: 7)
                var succeeded: Set<Int> = []
                for attempt in 0..<attempts {
                    let from = rng.range(1...8), to = rng.range(1...8), amount = rng.range(1...50)
                    let fails = rng.chance(20)
                    let task = Task {
                        try await writer.write { db in
                            try db.execute(sql: "UPDATE account SET balance = balance - ? WHERE id = ?", arguments: [amount, from])
                            try db.execute(sql: "INSERT INTO ledger (attempt, amount) VALUES (?, ?)", arguments: [attempt, -amount])
                            try db.cachedStatement(sql: "UPDATE account SET balance = balance + ? WHERE id = ?").execute(arguments: [amount, to])
                            try db.execute(sql: "INSERT INTO ledger (attempt, amount) VALUES (?, ?)", arguments: [attempt, amount])
                            try db.execute(sql: "UPDATE version SET value = value + 1")
                            if fails { throw FuzzAbort() }
                        }
                    }
                    switch rng.below(8) {
                    case 0: task.cancel()
                    case 1:
                        await Task.yield()
                        task.cancel()
                    case 2:
                        try await Task.sleep(for: .microseconds(rng.below(300)))
                        task.cancel()
                    default: break
                    }
                    do {
                        try await task.value
                        succeeded.insert(attempt)
                        #expect(!fails, "a write that threw returned normally")
                    } catch {
                        #expect(error is CancellationError || error is FuzzAbort, "unexpected \(error)")
                    }
                }
                done.store(true, ordering: .relaxed)
                try await group.waitForAll()

                // Exactly the writes that returned are in the database.
                let (committed, version) = try await writer.read { db in
                    (try Int.fetchSet(db, sql: "SELECT DISTINCT attempt FROM ledger"), try Int.fetchOne(db, sql: "SELECT value FROM version")!)
                }
                #expect(committed == succeeded, "committed and returned writes differ: \(committed.symmetricDifference(succeeded).sorted())")
                #expect(version == succeeded.count)
            }
        }
        await database.expectNoLeakedReaders("after readsSeeWholeTransactions")
    }

    // MARK: Cancellation

    /// A write cancelled before its turn, inside a statement, between statements, at its COMMIT or
    /// during its commit callback either commits whole and returns, or leaves nothing and throws
    /// `CancellationError`. Its `afterNextTransaction` callback runs exactly once, on the side
    /// that happened, and the SQL inside a commit callback is never interrupted. The next operation is
    /// never affected.
    @Test(arguments: WriterKind.allCases)
    func cancelledWritesCommitWhollyOrNotAtAll(_ kind: WriterKind) async throws {
        let database = try Stress(kind, schema: "CREATE TABLE t (attempt INTEGER, part TEXT); CREATE TABLE callbackLog (attempt INTEGER, what TEXT)")
        let writer = database.writer
        let attempts = 240 * FuzzConfig.stressScale
        let commits = Mutex<[Int: Int]>([:]), rollbacks = Mutex<[Int: Int]>([:]), registered = Mutex<Set<Int>>([])
        var returned: Set<Int> = []
        var rng = FuzzRNG(seed: 11)

        try await fuzzDeadline(120 + Double(attempts) / 4, "cancelledWritesCommitWhollyOrNotAtAll(\(kind))") {
            for attempt in 0..<attempts {
                let mode = attempt % 8
                let reached = Signal()
                let task = Task {
                    try await writer.write { db in
                        try db.execute(sql: "INSERT INTO t VALUES (?, 'a')", arguments: [attempt])
                        registered.withLock { _ = $0.insert(attempt) }
                        db.afterNextTransaction(
                            onCommit: { db in
                                commits.withLock { $0[attempt, default: 0] += 1 }
                                if mode == 6 { reached.fire() }
                                // Cancellation is suppressed here: neither statement may throw.
                                do {
                                    if mode == 6 { _ = try Int.fetchOne(db, sql: Self.slowSQL) }
                                    try db.execute(sql: "INSERT INTO callbackLog VALUES (?, 'commit')", arguments: [attempt])
                                } catch {
                                    Issue.record("attempt \(attempt): SQL in a commit callback threw \(error)")
                                }
                            },
                            // No SQL here: after a failed `write`, SQL in a rollback callback
                            // throws "Transaction was aborted" on both backends (GRDB's rule).
                            onRollback: { _ in rollbacks.withLock { $0[attempt, default: 0] += 1 } }
                        )
                        if mode == 4 { reached.fire() }
                        if mode == 4 || mode == 3 { _ = try Int.fetchOne(db, sql: Self.slowSQL) }
                        try db.cachedStatement(sql: "INSERT INTO t VALUES (?, 'b')").execute(arguments: [attempt])
                        if mode == 5 { reached.fire() } // the cancel lands around COMMIT
                    }
                }
                switch mode {
                case 0: task.cancel() // most often before its turn
                case 1:
                    await Task.yield()
                    task.cancel()
                case 2:
                    try await Task.sleep(for: .microseconds(rng.below(400)))
                    task.cancel()
                case 3:
                    try await Task.sleep(for: .microseconds(rng.below(3_000)))
                    task.cancel()
                case 4, 5, 6:
                    await reached.wait()
                    if mode == 5 { for _ in 0..<rng.below(40) { await Task.yield() } }
                    task.cancel()
                default: break // not cancelled
                }
                do {
                    try await task.value
                    returned.insert(attempt)
                } catch {
                    #expect(error is CancellationError, "attempt \(attempt), mode \(mode): unexpected \(error)")
                    #expect(mode != 6 && mode != 7, "attempt \(attempt), mode \(mode): cancelled after its commit, or never cancelled, yet it threw")
                }
                // The next operations are never interrupted by a late cancel.
                do {
                    try await writer.write { db in try db.execute(sql: "INSERT INTO t VALUES (-1, 'probe'); DELETE FROM t WHERE attempt = -1") }
                    _ = try await writer.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM t") }
                } catch {
                    Issue.record("attempt \(attempt), mode \(mode): the next operation failed with \(error)")
                }
            }
        }

        let (rows, logged) = try await writer.read { db in
            (try Row.fetchAll(db, sql: "SELECT attempt, group_concat(part, '') FROM (SELECT * FROM t ORDER BY attempt, part) GROUP BY attempt")
                .map { (try $0.decode(Int.self, at: 0), try $0.decode(String.self, at: 1)) },
             try Row.fetchAll(db, sql: "SELECT attempt, what FROM callbackLog ORDER BY rowid")
                .map { (try $0.decode(Int.self, at: 0), try $0.decode(String.self, at: 1)) })
        }
        #expect(rows.allSatisfy { $0.1 == "ab" }, "half a transaction was committed: \(rows.filter { $0.1 != "ab" })")
        #expect(Set(rows.map(\.0)) == returned, "committed and returned writes differ: \(Set(rows.map(\.0)).symmetricDifference(returned).sorted())")
        // The callback checks hold on the step 2 backend. On GRDB, about one cancelled write in
        // ten thousand leaves its callback pending, and the next write's commit runs it (seen at
        // PLAIN_STRESS_SCALE=40 on a pool).
        guard testBackend == .native else { return }
        let commitCounts = commits.withLock { $0 }, rollbackCounts = rollbacks.withLock { $0 }
        for attempt in registered.withLock({ $0 }) {
            let expected = returned.contains(attempt) ? (1, 0) : (0, 1)
            let actual = (commitCounts[attempt] ?? 0, rollbackCounts[attempt] ?? 0)
            #expect(actual == expected, "attempt \(attempt): callbacks ran (commit, rollback) = \(actual), expected \(expected)")
        }
        // What the commit callbacks wrote: one row per committed write.
        #expect(Set(logged.map(\.0)) == returned && logged.count == returned.count, "SQL in a commit callback was lost or interrupted")
        await database.expectNoLeakedReaders("after cancelled writes")
    }

    /// Reads cancelled at random points return their value or throw `CancellationError`; the reader
    /// goes back to the pool, and an in-memory database is never left read-only.
    @Test(arguments: WriterKind.allCases)
    func cancelledReadsReleaseTheirReader(_ kind: WriterKind) async throws {
        let database = try Stress(kind, schema: "CREATE TABLE t (x); INSERT INTO t VALUES (1)")
        let writer = database.writer
        let rounds = 60 * FuzzConfig.stressScale
        await fuzzDeadline(120 + Double(rounds), "cancelledReadsReleaseTheirReader(\(kind))") {
            var rng = FuzzRNG(seed: 13)
            for round in 0..<rounds {
                var delays: [Int] = []
                for _ in 0..<12 { delays.append(rng.below(4_000)) }
                let plan = delays
                await withTaskGroup(of: Void.self) { group in
                    for (index, delay) in plan.enumerated() {
                        group.addTask {
                            let task = Task {
                                try await writer.read { db in
                                    let count = try Int.fetchOne(db.cachedStatement(sql: "SELECT count(*) FROM t"))!
                                    if index % 3 == 0 { _ = try Int.fetchOne(db, sql: Self.slowSQL) }
                                    // A cursor left half-read when the cancel arrives.
                                    let cursor = try Row.fetchCursor(db, sql: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c LIMIT 5000) SELECT x FROM c")
                                    var steps = 0
                                    while try cursor.next() != nil, steps < 200 { steps += 1 }
                                    return count
                                }
                            }
                            if index % 4 != 3 {
                                try? await Task.sleep(for: .microseconds(delay))
                                task.cancel()
                            }
                            do {
                                let count = try await task.value
                                #expect(count >= 1)
                            } catch {
                                #expect(error is CancellationError, "round \(round): unexpected \(error)")
                                #expect(index % 4 != 3, "round \(round): a read that was never cancelled threw \(error)")
                            }
                        }
                    }
                }
                // Not read-only, not interrupted, statements reset.
                do {
                    try await writer.write { db in try db.execute(sql: "INSERT INTO t VALUES (?)", arguments: [round]) }
                    let count = try await writer.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM t")! }
                    #expect(count == round + 2)
                } catch {
                    Issue.record("round \(round): the database was left unusable: \(error)")
                }
            }
        }
        await database.expectNoLeakedReaders("after cancelled reads")
    }

    // MARK: Reader pool

    /// Far more callers than readers: async reads (many cancelled while they wait) and blocking
    /// bootstrap reads together. Every caller gets a value or `CancellationError`, and when the
    /// dust settles no slot is held. Native backend only: the pool is the step 2 backend's.
    @Test(arguments: [1, 2, 3])
    func readerPoolExhaustion(_ readerCount: Int) async throws {
        guard testBackend == .native else { return }
        let database = try Stress(.pool, readerCount: readerCount, schema: "CREATE TABLE t (x); INSERT INTO t VALUES (1)")
        let pool = database.nativePool!
        let rounds = 20 * FuzzConfig.stressScale
        await fuzzDeadline(120 + Double(rounds) * 2, "readerPoolExhaustion(\(readerCount))") {
            var rng = FuzzRNG(seed: UInt64(readerCount))
            for round in 0..<rounds {
                var plan: [(hold: Int, cancelAfter: Int?)] = []
                for _ in 0..<48 { plan.append((rng.below(1_500), rng.chance(60) ? rng.below(2_500) : nil)) }
                let entries = plan
                let syncReads = DispatchGroup()
                let syncFailures = Mutex<[String]>([])
                for _ in 0..<6 {
                    DispatchQueue.global().async(group: syncReads) {
                        do {
                            let count = try pool.bootstrapRead { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM t")! }
                            if count != 1 { syncFailures.withLock { $0.append("count \(count)") } }
                        } catch {
                            syncFailures.withLock { $0.append("\(error)") }
                        }
                    }
                }
                await withTaskGroup(of: Void.self) { group in
                    for entry in entries {
                        group.addTask {
                            let task = Task {
                                try await pool.read { db in
                                    usleep(UInt32(entry.hold))
                                    return try Int.fetchOne(db, sql: "SELECT count(*) FROM t")!
                                }
                            }
                            if let cancelAfter = entry.cancelAfter {
                                try? await Task.sleep(for: .microseconds(cancelAfter))
                                task.cancel()
                            }
                            do {
                                #expect(try await task.value == 1)
                            } catch {
                                #expect(error is CancellationError && entry.cancelAfter != nil, "round \(round): unexpected \(error)")
                            }
                        }
                    }
                    // Memory pressure in the middle of it.
                    group.addTask { await pool.releaseMemory() }
                }
                await withCheckedContinuation { continuation in syncReads.notify(queue: .global()) { continuation.resume() } }
                #expect(syncFailures.withLock { $0 }.isEmpty, "round \(round): bootstrap reads failed: \(syncFailures.withLock { $0 })")
                await database.expectNoLeakedReaders("round \(round)")
            }
        }
    }

    // MARK: Memory release

    /// `releaseMemory()` over and over while readers use cached statements and cursors and a
    /// writer inserts: no read fails, none sees the count go down, and no slot leaks.
    ///
    /// Native backend only: GRDB 7.12's `DatabasePool.releaseMemory()` deadlocks under this load
    /// (its barrier waits for readers that wait for the barrier; seen by lane Z on the step 1
    /// backend).
    @Test(arguments: WriterKind.allCases)
    func releaseMemoryRacesReadsAndWrites(_ kind: WriterKind) async throws {
        guard testBackend == .native else { return }
        let database = try Stress(kind, schema: "CREATE TABLE t (id INTEGER PRIMARY KEY, x TEXT)")
        let writer = database.writer
        let writes = 300 * FuzzConfig.stressScale
        let done = Atomic<Bool>(false)
        try await fuzzDeadline(120 + Double(writes) / 5, "releaseMemoryRacesReadsAndWrites(\(kind))") {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<6 {
                    group.addTask {
                        var last = 0
                        while !done.load(ordering: .relaxed) {
                            let (count, walked) = try await writer.read { db in
                                let count = try Int.fetchOne(db.cachedStatement(sql: "SELECT count(*) FROM t"))!
                                let cursor = try Row.fetchCursor(db.cachedStatement(sql: "SELECT id, x FROM t ORDER BY id"))
                                var walked = 0
                                while let row = try cursor.next() {
                                    walked += 1
                                    if try row.decode(String.self, at: 1) != "row \(try row.decode(Int.self, at: 0))" { return (count, -1) }
                                }
                                return (count, walked)
                            }
                            #expect(count == walked, "one read saw two snapshots, or a broken row")
                            #expect(count >= last, "the count went down: \(last) then \(count)")
                            last = count
                        }
                    }
                }
                group.addTask {
                    while !done.load(ordering: .relaxed) {
                        await writer.releaseMemory()
                        await Task.yield()
                    }
                }
                for index in 1...writes {
                    try await writer.write { db in
                        try db.cachedStatement(sql: "INSERT INTO t (id, x) VALUES (?, ?)").execute(arguments: [index, "row \(index)"])
                    }
                }
                done.store(true, ordering: .relaxed)
                try await group.waitForAll()
            }
        }
        #expect(try await writer.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM t") } == writes)
        await database.expectNoLeakedReaders("after releaseMemory races")
    }

    // MARK: Observation

    /// Observations start and stop (break, drop, cancel) at random while a writer writes. One
    /// observation lives through it all: its values never go back and its last value is the final
    /// state. Every stopped observation ends, and none stays registered.
    @Test(arguments: WriterKind.allCases)
    func observationsStartAndStopUnderWrites(_ kind: WriterKind) async throws {
        guard Self.observationsSurviveLoad(kind) else { return }
        let database = try Stress(kind, schema: "CREATE TABLE counter (id INTEGER PRIMARY KEY, value INTEGER NOT NULL); INSERT INTO counter VALUES (1, 0); CREATE TABLE other (x)")
        let writer = database.writer
        let writes = 250 * FuzzConfig.stressScale
        let done = Atomic<Bool>(false)
        let fetch: @Sendable (Database) throws -> Int = { db in try Int.fetchOne(db, sql: "SELECT value FROM counter")! }

        try await fuzzDeadline(120 + Double(writes) / 5, "observationsStartAndStopUnderWrites(\(kind))") {
            let longLived = Collector(writer.observe(tracking: ["COUNTER"], removeDuplicates: false, fetch: fetch))
            let deduplicated = Collector(writer.observe(tracking: ["counter", "other"], removeDuplicates: true, fetch: fetch))

            try await withThrowingTaskGroup(of: Void.self) { group in
                for worker in 0..<8 {
                    group.addTask {
                        var rng = FuzzRNG(seed: UInt64(100 + worker))
                        while !done.load(ordering: .relaxed) {
                            let observation = writer.observe(tracking: [rng.chance(50) ? "counter" : "Counter"], removeDuplicates: rng.chance(50), fetch: fetch)
                            switch rng.below(4) {
                            case 0: // break after a few values
                                var seen = 0, last = -1
                                let limit = rng.range(1...3)
                                for try await value in observation {
                                    #expect(value >= last, "an observation went back in time")
                                    last = value
                                    seen += 1
                                    if seen >= limit || done.load(ordering: .relaxed) { break }
                                }
                            case 1: // make an iterator, read one value, drop it
                                var iterator = observation.makeAsyncIterator()
                                _ = try await iterator.next()
                            case 2: // make an iterator and drop it at once
                                _ = observation.makeAsyncIterator()
                            default: // cancel the consumer at a random moment
                                let consumer = Task { for try await _ in observation {} }
                                try await Task.sleep(for: .microseconds(rng.below(2_000)))
                                consumer.cancel()
                                // "Observations end on cancel": this await returns.
                                try await consumer.value
                            }
                        }
                    }
                }
                for _ in 0..<writes {
                    try await writer.write { db in try db.execute(sql: "UPDATE counter SET value = value + 1") }
                    if Int.random(in: 0..<10) == 0 { try await writer.write { db in try db.execute(sql: "INSERT INTO other VALUES (1)") } }
                }
                done.store(true, ordering: .relaxed)
                // A worker that waits for one more value after the last write gets it from here:
                // an update that changes nothing still notifies.
                let kicker = Task {
                    while !Task.isCancelled {
                        try await writer.write { db in try db.execute(sql: "UPDATE counter SET value = value") }
                        try await Task.sleep(for: .milliseconds(1))
                    }
                }
                defer { kicker.cancel() }
                try await group.waitForAll()
                kicker.cancel()
                _ = await kicker.result
            }

            // No lost update: the last value is the final state.
            let values = try await longLived.wait(timeout: 10) { $0.last == writes }
            #expect(values.last == writes, "the observation stopped at \(values.last ?? -1) of \(writes)")
            #expect(zip(values, values.dropFirst()).allSatisfy { $0 <= $1 }, "values went back")
            #expect(longLived.error == nil)
            let distinct = try await deduplicated.wait(timeout: 10) { $0.last == writes }
            #expect(distinct.last == writes)
            #expect(zip(distinct, distinct.dropFirst()).allSatisfy { $0 < $1 }, "removeDuplicates let a repeat or a step back through")
            longLived.cancel()
            deduplicated.cancel()
        }
        await database.expectNoRegisteredObservers("after every observation stopped")
        await database.expectNoLeakedReaders("after observations")
    }

    // MARK: Close

    /// `close()` lands in the middle of reads, writes, memory releases and observations. Nothing
    /// crashes or hangs; every operation returns a value or throws a `DatabaseError` or a
    /// `CancellationError`; no write is half done; afterwards every entry point throws.
    @Test(arguments: WriterKind.allCases)
    func closeRacesOperations(_ kind: WriterKind) async throws {
        guard Self.observationsSurviveLoad(kind) else { return }
        let rounds = 40 * FuzzConfig.stressScale
        try await fuzzDeadline(180 + Double(rounds) * 2, "closeRacesOperations(\(kind))") {
            var rng = FuzzRNG(seed: 17)
            for round in 0..<rounds {
                let database = try Stress(kind, schema: "CREATE TABLE t (attempt INTEGER, part TEXT)")
                let writer = database.writer
                let closeDelay = rng.below(3_000)
                let unexpected = Mutex<[String]>([])
                let observers = Mutex<[Task<Void, Never>]>([])
                await withTaskGroup(of: Void.self) { group in
                    for worker in 0..<10 {
                        group.addTask {
                            for step in 0..<30 {
                                do {
                                    switch (worker + step) % 5 {
                                    case 0, 1:
                                        _ = try await writer.read { db in try Int.fetchOne(db.cachedStatement(sql: "SELECT count(*) FROM t")) }
                                    case 2:
                                        try await writer.write { db in
                                            try db.execute(sql: "INSERT INTO t VALUES (?, 'a')", arguments: [worker * 1_000 + step])
                                            try db.execute(sql: "INSERT INTO t VALUES (?, 'b')", arguments: [worker * 1_000 + step])
                                        }
                                    case 3:
                                        // GRDB's own `releaseMemory()` can deadlock against reads.
                                        if testBackend == .native { await writer.releaseMemory() }
                                    default:
                                        let observation = writer.observe(tracking: ["t"], removeDuplicates: false) { db in
                                            try Int.fetchOne(db, sql: "SELECT count(*) FROM t")!
                                        }
                                        let consumer = Task {
                                            do { for try await _ in observation {} } catch {
                                                if !Self.isExpectedEnd(error) { unexpected.withLock { $0.append("observation: \(error)") } }
                                            }
                                        }
                                        observers.withLock { $0.append(consumer) }
                                    }
                                } catch {
                                    if !Self.isExpectedEnd(error) { unexpected.withLock { $0.append("\(error)") } }
                                }
                            }
                        }
                    }
                    group.addTask {
                        try? await Task.sleep(for: .microseconds(closeDelay))
                        // From a plain thread: `close()` blocks until the writer is free.
                        await withCheckedContinuation { continuation in
                            DispatchQueue.global().async {
                                do { try writer.close() } catch {
                                    if !Self.isExpectedEnd(error) { unexpected.withLock { $0.append("close: \(error)") } }
                                }
                                continuation.resume()
                            }
                        }
                    }
                }
                // An observation waiting for a change that can no longer come ends when cancelled.
                for consumer in observers.withLock({ $0 }) {
                    consumer.cancel()
                    await consumer.value
                }
                #expect(unexpected.withLock { $0 }.isEmpty, "round \(round): \(unexpected.withLock { $0 })")

                if testBackend == .native {
                    // Closed for good (K7): every entry point throws, and close stays idempotent.
                    try writer.close()
                    await #expect(throws: DatabaseError.self) { try await writer.read { db in try Int.fetchOne(db, sql: "SELECT 1") } }
                    await #expect(throws: DatabaseError.self) { try await writer.write { db in try db.execute(sql: "SELECT 1") } }
                    await writer.releaseMemory()
                    if let pool = database.nativePool {
                        let deadline = Date().addingTimeInterval(5)
                        while pool.readers.snapshot != ReaderPool.Snapshot(idle: 0, inUse: 0, opened: 0, opening: 0, waiters: 0), Date() < deadline {
                            try? await Task.sleep(for: .milliseconds(1))
                        }
                        #expect(pool.readers.snapshot == ReaderPool.Snapshot(idle: 0, inUse: 0, opened: 0, opening: 0, waiters: 0), "round \(round): readers left after close")
                    }
                }
            }
        }
    }

    /// The file a closed pool leaves behind holds whole transactions only, whatever was in flight
    /// when `close()` landed.
    @Test func closedFilesHoldWholeTransactions() async throws {
        let rounds = 30 * FuzzConfig.stressScale
        try await fuzzDeadline(120 + Double(rounds) * 2, "closedFilesHoldWholeTransactions") {
            var rng = FuzzRNG(seed: 19)
            for round in 0..<rounds {
                let folder = try FuzzFolder()
                let path = folder.path("db.sqlite")
                let pool = try DatabasePool(path: path, label: "PlainSQLiteStress", backend: testBackend) { _ in }
                try pool.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE t (attempt INTEGER, part TEXT)") }
                let returned = Mutex<Set<Int>>([])
                let closeDelay = rng.below(4_000)
                await withTaskGroup(of: Void.self) { group in
                    for worker in 0..<4 {
                        group.addTask {
                            for step in 0..<40 {
                                let attempt = worker * 1_000 + step
                                do {
                                    try await pool.write { db in
                                        try db.execute(sql: "INSERT INTO t VALUES (?, 'a')", arguments: [attempt])
                                        try db.execute(sql: "INSERT INTO t VALUES (?, 'b')", arguments: [attempt])
                                    }
                                    returned.withLock { _ = $0.insert(attempt) }
                                } catch {}
                            }
                        }
                    }
                    group.addTask {
                        try? await Task.sleep(for: .microseconds(closeDelay))
                        await withCheckedContinuation { continuation in
                            DispatchQueue.global().async {
                                try? pool.close()
                                continuation.resume()
                            }
                        }
                    }
                }
                try? pool.close()
                let raw = try RawSQLite(path: path)
                let rows = try raw.query("SELECT attempt, group_concat(part, '') FROM (SELECT * FROM t ORDER BY attempt, part) GROUP BY attempt")
                #expect(rows.allSatisfy { $0[1] == .text("ab") }, "round \(round): half a transaction is in the file")
                let committed = Set(rows.compactMap { row -> Int? in if case .integer(let value) = row[0] { Int(value) } else { nil } })
                #expect(committed == returned.withLock { $0 }, "round \(round): committed and returned writes differ")
                #expect(try raw.query("PRAGMA integrity_check") == [[.text("ok")]])
            }
        }
    }
}
