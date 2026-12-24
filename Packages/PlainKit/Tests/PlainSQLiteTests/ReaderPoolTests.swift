import Foundation
@testable import PlainSQLite
import Synchronization
import Testing

/// The step 2 reader pool (design section 2): the waiter state machine, reserved slots, failed
/// opens, close, memory release and queue hops.
@Suite struct ReaderPoolTests {
    /// A native pool in a temporary folder, with the pool's test hooks.
    final class Pool: Sendable {
        let pool: NativeDatabasePool
        let directory: URL

        init(
            readerCount: Int,
            afterPendingIssued: (@Sendable (UInt64) async -> Void)? = nil,
            openReader: (@Sendable () throws -> Void)? = nil,
            beforeRetiredClose: (@Sendable () -> Void)? = nil
        ) throws {
            directory = try TestFolders.make("PlainSQLiteTests")
            pool = try NativeDatabasePool(
                path: directory.appending(path: "db.sqlite").path, label: "ReaderPoolTests", readerCount: readerCount,
                afterPendingIssued: afterPendingIssued, openReader: openReader, beforeRetiredClose: beforeRetiredClose, prepare: { _ in }
            )
            try pool.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE t (x); INSERT INTO t VALUES (1)") }
        }

        deinit {
            try? pool.close()
            TestFolders.remove(directory)
        }

        func count() async throws -> Int {
            try await pool.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM t")! }
        }

        /// Starts a read that holds its reader until `release` is signalled.
        func hold(_ release: DispatchSemaphore, started: Signal) -> Task<Int, any Error> {
            let pool = pool
            return Task {
                try await pool.read { db in
                    started.fire()
                    release.wait()
                    return try Int.fetchOne(db, sql: "SELECT count(*) FROM t")!
                }
            }
        }

        /// Waits until the pool's state satisfies `condition` (at most 2 s).
        func until(_ condition: @escaping (ReaderPool.Snapshot) -> Bool) async throws {
            let deadline = Date().addingTimeInterval(2)
            while !condition(pool.readers.snapshot) {
                guard Date() < deadline else { Issue.record("pool state never reached: \(pool.readers.snapshot)"); return }
                try await Task.sleep(for: .milliseconds(1))
            }
        }
    }

    /// Fails `withinSeconds` unless `task` completes in time. A hang guard: a lost wakeup never
    /// completes, so the bound only says when to give up; a pass returns as soon as the task
    /// ends. 1 s gave up on a slow CI runner while every task still ended (2026-12-08).
    func completes<T: Sendable>(_ task: Task<T, any Error>, withinSeconds seconds: Double = 30) async -> Result<T, any Error>? {
        let box = Mutex<Result<T, any Error>?>(nil)
        let waiter = Task { let result = await task.result; box.withLock { $0 = result } }
        let deadline = Date().addingTimeInterval(seconds)
        while box.withLock({ $0 }) == nil, Date() < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        waiter.cancel()
        return box.withLock { $0 }
    }

    // MARK: Release between the two phases of acquire

    /// T1 holds the only reader; T2's hook (between issuing its id and parking) releases T1's
    /// reader. The re-check at registration must hand it to T2 with no further release.
    @Test func aReleaseBetweenThePhasesIsNotLost() async throws {
        let release = DispatchSemaphore(value: 0)
        let poolBox = Mutex<Pool?>(nil)
        let database = try Pool(readerCount: 1, afterPendingIssued: { _ in
            release.signal()
            try? await poolBox.withLock { $0 }!.until { $0.idle == 1 }
        })
        poolBox.withLock { $0 = database }
        let started = Signal()
        let first = database.hold(release, started: started)
        await started.wait()
        let second = Task { try await database.count() }
        let result = await completes(second)
        #expect(try result?.get() == 1)
        #expect(try await first.value == 1)
        #expect(database.pool.readers.snapshot == .init(idle: 1, inUse: 0, opened: 1, opening: 0, waiters: 0))
    }

    /// The hook frees a slot instead: T1's open fails while T2 is pending, so T2 opens its own.
    @Test func aSlotFreedBetweenThePhasesIsNotLost() async throws {
        let openStarted = Signal()
        let failOpen = DispatchSemaphore(value: 0)
        let opens = Mutex(0)
        let poolBox = Mutex<Pool?>(nil)
        let database = try Pool(
            readerCount: 1,
            afterPendingIssued: { _ in
                failOpen.signal()
                try? await poolBox.withLock { $0 }!.until { $0.opening == 0 }
            },
            openReader: {
                let attempt = opens.withLock { $0 += 1; return $0 }
                if attempt == 1 {
                    openStarted.fire()
                    failOpen.wait()
                    throw DatabaseError(message: "open failed")
                }
            }
        )
        poolBox.withLock { $0 = database }
        let first = Task { try await database.count() }
        await openStarted.wait()
        let second = Task { try await database.count() }
        let result = await completes(second)
        #expect(try result?.get() == 1)
        await #expect(throws: DatabaseError.self) { try await first.value }
        #expect(opens.withLock { $0 } == 2)
        #expect(database.pool.readers.snapshot == .init(idle: 1, inUse: 0, opened: 1, opening: 0, waiters: 0))
    }

    /// The hook closes the pool: T2 gets `CancellationError`, exactly once. Close waits for the
    /// held read, so it runs on its own thread (a global queue started it late under TSan); the hook returns once the pool is marked closed.
    @Test func aCloseBetweenThePhasesCancelsTheWaiter() async throws {
        let poolBox = Mutex<Pool?>(nil)
        let database = try Pool(readerCount: 1, afterPendingIssued: { _ in
            let readers = poolBox.withLock { $0 }!.pool.readers
            Thread.detachNewThread { try? readers.close() }
            while !readers.isClosed { try? await Task.sleep(for: .milliseconds(1)) }
        })
        poolBox.withLock { $0 = database }
        let release = DispatchSemaphore(value: 0)
        let started = Signal()
        let first = database.hold(release, started: started)
        await started.wait()
        let second = Task { try await database.count() }
        let result = await completes(second)
        #expect(throws: CancellationError.self) { try result?.get() }
        release.signal()
        #expect(try await first.value == 1) // the holder finishes; its reader closes on release
        await #expect(throws: DatabaseError.self) { try await database.count() }
        try await database.until { $0.opened == 0 }
        #expect(database.pool.readers.snapshot.waiters == 0)
    }

    /// The hook cancels T2 itself: `onCancel` runs while T2 is still pending.
    @Test func aCancelBetweenThePhasesCancelsTheWaiter() async throws {
        let database = try Pool(readerCount: 1, afterPendingIssued: { _ in
            withUnsafeCurrentTask { $0?.cancel() }
        })
        let release = DispatchSemaphore(value: 0)
        let started = Signal()
        let first = database.hold(release, started: started)
        await started.wait()
        let second = Task { try await database.count() }
        let result = await completes(second)
        #expect(throws: CancellationError.self) { try result?.get() }
        #expect(database.pool.readers.snapshot.waiters == 0)
        release.signal()
        #expect(try await first.value == 1)
        #expect(try await database.count() == 1)
    }

    /// A parked waiter that is cancelled leaves the queue; the next release goes to the next one.
    @Test func cancellingAParkedWaiter() async throws {
        let database = try Pool(readerCount: 1)
        let release = DispatchSemaphore(value: 0)
        let started = Signal()
        let first = database.hold(release, started: started)
        await started.wait()
        let cancelled = Task { try await database.count() }
        let next = Task { try await database.count() }
        try await database.until { $0.waiters == 2 }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        try await database.until { $0.waiters == 1 }
        release.signal()
        #expect(try await first.value == 1)
        #expect(try await next.value == 1)
    }

    // MARK: Concurrency

    /// Many concurrent reads on 3 readers, some cancelled: every one resumes exactly once, and
    /// the pool ends idle with every reader back.
    @Test func racingReadsAndCancels() async throws {
        let database = try Pool(readerCount: 3)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<400 {
                let task = Task { try await database.count() }
                if index % 3 == 0 { task.cancel() }
                group.addTask { _ = try? await task.value }
            }
            try await group.waitForAll()
        }
        let snapshot = database.pool.readers.snapshot
        #expect(snapshot.inUse == 0 && snapshot.opening == 0 && snapshot.waiters == 0)
        #expect(snapshot.idle == snapshot.opened && snapshot.opened <= 3)
        #expect(try await database.count() == 1)
    }

    // MARK: Failed open, close, memory release

    @Test func aFailedOpenThrowsAndTheNextOpenWorks() async throws {
        let fail = Mutex(true)
        let database = try Pool(readerCount: 2, openReader: {
            if fail.withLock({ $0 }) { throw DatabaseError(resultCode: 14, message: "unable to open database file") }
        })
        await #expect(throws: DatabaseError.self) { try await database.count() }
        #expect(database.pool.readers.snapshot == .init(idle: 0, inUse: 0, opened: 0, opening: 0, waiters: 0))
        fail.withLock { $0 = false }
        #expect(try await database.count() == 1)
    }

    /// A failed open frees its slot for the first parked waiter, which opens its own reader.
    @Test func aFailedOpenServesTheNextWaiter() async throws {
        let attempts = Mutex(0)
        let firstOpenStarted = Signal()
        let failFirst = DispatchSemaphore(value: 0)
        let database = try Pool(readerCount: 1, openReader: {
            let attempt = attempts.withLock { $0 += 1; return $0 }
            if attempt == 1 {
                firstOpenStarted.fire()
                failFirst.wait()
                throw DatabaseError(message: "open failed")
            }
        })
        let first = Task { try await database.count() }
        await firstOpenStarted.wait()
        let waiter = Task { try await database.count() }
        try await database.until { $0.waiters == 1 }
        failFirst.signal()
        await #expect(throws: DatabaseError.self) { try await first.value }
        #expect(try await waiter.value == 1)
    }

    @Test func closeWaitsForReadersInUseAndIsIdempotent() async throws {
        let database = try Pool(readerCount: 2)
        _ = try await database.count()
        let release = DispatchSemaphore(value: 0)
        let started = Signal(), closed = Signal()
        let returned = Atomic<Bool>(false)
        let holding = database.hold(release, started: started)
        await started.wait()
        Thread.detachNewThread {
            do {
                try database.pool.close()
                try database.pool.close()
            } catch {
                Issue.record("close threw \(error)")
            }
            returned.store(true, ordering: .sequentiallyConsistent)
            closed.fire()
        }
        try await Task.sleep(for: .milliseconds(50))
        let returnedEarly = returned.load(ordering: .sequentiallyConsistent)
        #expect(!returnedEarly, "close returned while a read was in progress")
        release.signal()
        #expect(try await holding.value == 1)
        await closed.wait()
        #expect(database.pool.readers.snapshot.opened == 0)
        await #expect(throws: DatabaseError.self) { try await database.count() }
        await #expect(throws: DatabaseError.self) { try await database.pool.write { _ in } }
    }

    // MARK: Close joins every retiring handle (Z8)

    /// Pauses the first detached reader between its detach and its actual close.
    final class Gate: Sendable {
        let paused = Signal()
        let resume = DispatchSemaphore(value: 0)
        private let calls = Atomic<Int>(0)

        var hook: @Sendable () -> Void {
            { [self] in
                guard calls.add(1, ordering: .sequentiallyConsistent).oldValue == 0 else { return }
                paused.fire()
                resume.wait()
            }
        }
    }

    /// Runs `pool.close()` on its own thread. `done` fires on return; `closedAll` records
    /// whether every handle was closed by then: no file descriptor of this process still points
    /// into the database's folder.
    final class Closer: Sendable {
        let done = Signal()
        let returned = Atomic<Bool>(false)
        let closedAll = Atomic<Bool>(false)

        init(_ database: Pool) {
            let folder = Closer.realPath(database.directory)
            Thread.detachNewThread { [self] in
                do { try database.pool.close() } catch { Issue.record("close threw \(error)") }
                closedAll.store(Self.openFiles(in: folder) == 0, ordering: .sequentiallyConsistent)
                returned.store(true, ordering: .sequentiallyConsistent)
                done.fire()
            }
        }

        /// The folder's path as `F_GETPATH` reports it (`/private/var/...`, not `/var/...`).
        static func realPath(_ url: URL) -> String {
            guard let resolved = realpath(url.path, nil) else { return url.path }
            defer { free(resolved) }
            return String(cString: resolved)
        }

        /// Open file descriptors of this process inside `folder` (database, WAL and shm files).
        static func openFiles(in folder: String) -> Int {
            var count = 0
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            for fd in 0..<getdtablesize() where fcntl(fd, F_GETPATH, &path) == 0 {
                if String(cString: path).hasPrefix(folder + "/") { count += 1 }
            }
            return count
        }

        var hasReturned: Bool { returned.load(ordering: .sequentiallyConsistent) }
        var hadClosedAll: Bool { closedAll.load(ordering: .sequentiallyConsistent) }
    }

    /// Close A detaches the idle reader and pauses before closing it; close B must not return
    /// until A closed it.
    @Test func concurrentClosesWaitForEachOthersReaders() async throws {
        let gate = Gate()
        let database = try Pool(readerCount: 2, beforeRetiredClose: gate.hook)
        _ = try await database.count()
        let folder = Closer.realPath(database.directory)
        #expect(Closer.openFiles(in: folder) > 0)
        let first = Closer(database)
        await gate.paused.wait()
        let second = Closer(database)
        try await Task.sleep(for: .milliseconds(50))
        #expect(!second.hasReturned, "a close returned while another close still held a reader open")
        #expect(!first.hasReturned)
        gate.resume.signal()
        await first.done.wait()
        await second.done.wait()
        #expect(first.hadClosedAll && second.hadClosedAll)
    }

    /// Memory release detaches the idle reader and pauses before closing it; a close must wait.
    @Test func closeWaitsForAMemoryReleaseInProgress() async throws {
        let gate = Gate()
        let database = try Pool(readerCount: 2, beforeRetiredClose: gate.hook)
        _ = try await database.count()
        let releasing = Task { await database.pool.releaseMemory() }
        await gate.paused.wait()
        let closer = Closer(database)
        try await Task.sleep(for: .milliseconds(50))
        #expect(!closer.hasReturned, "close returned while memory release held a reader open")
        gate.resume.signal()
        await releasing.value
        await closer.done.wait()
        #expect(closer.hadClosedAll)
    }

    /// A close that blocks the only thread a memory release can resume on. The release used to
    /// leave `retiring` once its task resumed, so the close waited on a thread it held itself (on
    /// a busy device, the cooperative pool's last free thread). The leave now runs on the
    /// reader's queue. The release runs on a one-thread executor, and the close is queued on that
    /// thread right after the release suspends. Two idle readers: the release used to queue the
    /// second reader's close only once it resumed from the first, on the thread the close holds.
    @available(macOS 15, iOS 18, *)
    @Test func closeOnTheThreadAMemoryReleaseNeedsReturns() async throws {
        let action = Mutex<(@Sendable () -> Void)?>(nil)
        let database = try Pool(readerCount: 2, beforeRetiredClose: { action.withLock { $0.take() }?() })
        // Open both readers: one held while a second read runs.
        let release = DispatchSemaphore(value: 0)
        let started = Signal()
        let held = database.hold(release, started: started)
        await started.wait()
        _ = try await database.count()
        release.signal()
        _ = try await held.value
        try await database.until { $0.idle == 2 }
        #expect(database.pool.readers.snapshot.idle == 2)
        let executor = OneThreadExecutor()
        let closed = Atomic(false)
        let pool = database.pool
        action.withLock {
            $0 = { executor.queue.async { try? pool.close(); closed.store(true, ordering: .releasing) } }
        }
        let releasing = Task(executorPreference: executor) { await pool.releaseMemory() }
        let deadline = Date().addingTimeInterval(30)
        while !closed.load(ordering: .acquiring), Date() < deadline { try await Task.sleep(for: .milliseconds(2)) }
        guard closed.load(ordering: .acquiring) else {
            Issue.record("close never returned: it waits for the memory release it blocks")
            // Its deinit would close again and wait forever too.
            Self.deadlocked.withLock { $0.append(database) }
            return
        }
        await releasing.value
        #expect(pool.readers.snapshot == ReaderPool.Snapshot(idle: 0, inUse: 0, opened: 0, opening: 0, waiters: 0))
    }

    /// Pools a failed run left deadlocked, kept alive so no deinit waits on them.
    static let deadlocked = Mutex<[Pool]>([])

    /// Runs every job on one serial queue: one thread that a test can block on purpose.
    @available(macOS 15, iOS 18, *)
    final class OneThreadExecutor: TaskExecutor {
        let queue = DispatchQueue(label: "ReaderPoolTests.executor")

        func enqueue(_ job: consuming ExecutorJob) {
            let job = UnownedJob(job)
            let executor = asUnownedTaskExecutor()
            queue.async { job.runSynchronously(on: executor) }
        }
    }

    /// A reader finishes opening after close: close waits until that late handle is closed too.
    @Test func closeWaitsForALateOpenerToCloseItsHandle() async throws {
        let gate = Gate()
        let openGo = DispatchSemaphore(value: 0)
        let opening = Signal()
        let database = try Pool(readerCount: 1, openReader: {
            opening.fire()
            openGo.wait()
        }, beforeRetiredClose: gate.hook)
        let read = Task { try await database.count() }
        await opening.wait()
        let closer = Closer(database)
        try await database.until { _ in database.pool.readers.isClosed }
        openGo.signal()
        await gate.paused.wait()
        try await Task.sleep(for: .milliseconds(50))
        #expect(!closer.hasReturned, "close returned while a late opener held its handle open")
        gate.resume.signal()
        await closer.done.wait()
        #expect(closer.hadClosedAll)
        _ = await read.result
    }

    /// Memory release closes idle readers at once and marks the ones in use; both kinds keep
    /// working afterwards.
    @Test func memoryReleaseThenReuse() async throws {
        let database = try Pool(readerCount: 3)
        let release = DispatchSemaphore(value: 0)
        let started = Signal()
        _ = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<3 { group.addTask { try await database.pool.read { db in Thread.sleep(forTimeInterval: 0.02); return try Int.fetchOne(db, sql: "SELECT 1")! } } }
            return try await group.reduce(0, +)
        }
        let holding = database.hold(release, started: started)
        await started.wait()
        let before = database.pool.readers.snapshot
        #expect(before.inUse == 1 && before.idle >= 1)
        await database.pool.releaseMemory()
        #expect(database.pool.readers.snapshot == .init(idle: 0, inUse: 1, opened: 1, opening: 0, waiters: 0))
        release.signal()
        #expect(try await holding.value == 1)
        #expect(database.pool.readers.snapshot == .init(idle: 1, inUse: 0, opened: 1, opening: 0, waiters: 0))
        try await database.pool.write { db in try db.execute(sql: "INSERT INTO t VALUES (2)") }
        #expect(try await database.count() == 2)
        #expect(try await database.pool.read { db in try Int.fetchOne(db.cachedStatement(sql: "SELECT count(*) FROM t")) } == 2)
    }

    // MARK: Hops (design P4)

    @Test func oneQueueHopPerOperationTwoWhenAReaderOpens() async throws {
        let database = try Pool(readerCount: 2)
        let hops = database.pool.hops
        func counted(_ body: () async throws -> Void) async rethrows -> Int {
            let before = hops.value.load(ordering: .relaxed)
            try await body()
            return hops.value.load(ordering: .relaxed) - before
        }
        #expect(try await counted { _ = try await database.count() } == 2) // opens reader 1
        #expect(try await counted { _ = try await database.count() } == 1)
        #expect(try await counted { try await database.pool.write { db in try db.execute(sql: "INSERT INTO t VALUES (2)") } } == 1)
        #expect(try await counted { try await database.pool.writeWithoutTransaction { _ in } } == 1)
    }
}
