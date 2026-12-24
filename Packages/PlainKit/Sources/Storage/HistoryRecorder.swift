import BrowserCore
import Foundation
import PerfSignposts
import PlainSQLite

/// The one writer of history. Buffers changes from page loads and writes them in batches, and
/// runs deletes in order with those batches.
///
/// `record` and `recordTitle` return without waiting on SQLite. The buffer is written in one
/// transaction when it reaches `batchSize` or `interval` after the first buffered change,
/// whichever comes first. Call `flush()` when the app moves to the background.
///
/// Deletes drop matching changes still in the buffer and run after every write already started,
/// so a cleared history never comes back from a late batch.
///
/// Each `AppDatabase` has exactly one, `AppDatabase.historyRecorder`; two recorders on one
/// database could reorder a delete and a buffered visit.
public actor HistoryRecorder {
    private let writer: any DatabaseWriter
    private let interval: Duration
    private let batchSize: Int
    private var pending: [HistoryChange] = []
    private var scheduledFlush: Task<Void, Never>?
    /// A failed batch waits in `carry`; it goes again after a rest even if nothing new comes.
    private var retryScheduled = false
    /// The newest write; each write waits for the one before it, so they land in order.
    private var lastWrite: Task<Void, Never>?
    /// The last batch write error, kept so a failure is visible in debugging instead of lost.
    public private(set) var lastError: (any Error)?
    /// Bumped by every delete and clear. An import writes a batch only while it is the one the
    /// import began with, so cleared history never comes back from an import still running.
    private(set) var generation = 0

    /// A recorder of its own on `database`, for tests that tune the batching. The app uses
    /// `database.historyRecorder`.
    init(
        database: AppDatabase,
        interval: Duration = FixedChoices.historyFlushInterval,
        batchSize: Int = FixedChoices.historyFlushBatchSize
    ) {
        self.init(writer: database.writer, interval: interval, batchSize: batchSize)
    }

    init(
        writer: any DatabaseWriter,
        interval: Duration = FixedChoices.historyFlushInterval,
        batchSize: Int = FixedChoices.historyFlushBatchSize
    ) {
        self.writer = writer
        self.interval = interval
        self.batchSize = max(1, batchSize)
    }

    /// Queues a visit.
    public func record(_ visit: HistoryVisit) {
        enqueue(.visit(visit))
    }

    /// Queues a title change for a page already visited (or queued). Pass the visit's
    /// `visitedAt` to name that visit only (see `HistoryChange.title`).
    public func recordTitle(_ title: String, for url: URL, visitedAt: Date? = nil) {
        enqueue(.title(title, url: url, visitedAt: visitedAt))
    }

    /// Queues trackers blocked on `site` (the Privacy Report). Dropped when a clear made since
    /// covers `date`: a page's trackers judged after Clear History never bring that time back.
    public func recordTrackers(_ trackers: [String], site: String, at date: Date = Date()) {
        guard !trackers.isEmpty, !clears.contains(where: { $0.covers(date) }),
              deletedSites[site].map({ date > $0 }) ?? true
        else { return }
        enqueue(.trackers(trackers, site: site, at: date))
    }

    /// The clears made, so a change that was on its way during one is not written after it.
    private struct Clear {
        let from: Date?
        let at: Date
        func covers(_ date: Date) -> Bool { date <= at && from.map { date >= $0 } ?? true }
    }
    private var clears: [Clear] = []
    /// When each site's history was last deleted (a page of it), for the same reason.
    private var deletedSites: [String: Date] = [:]
    /// A batch that failed to write (it rolled back whole), taken by the next batch write, which
    /// runs after it in the chain: so it lands before every change that came after it.
    private var carry: [HistoryChange] = []
    /// What each delete or clear removes, by the generation it made, so a batch that was on its
    /// way during one and failed keeps only what that delete left. Kept while a batch taken
    /// before it is still on its way (`inFlight`), then let go.
    private var removals: [(generation: Int, removes: (HistoryChange) -> Bool)] = []
    /// The generation each batch on its way was taken at, by batch.
    private var inFlight: [Int: Int] = [:]
    private var batches = 0

    /// Queues an address-bar pick: the user typed `input` and picked the suggestion for `url`
    /// (adaptive history, see `InputHistory`).
    public func recordPick(input: String, url: URL, at date: Date = Date()) {
        enqueue(.pick(input: input, url: url, at: date))
    }

    /// Writes everything buffered and returns when all writes so far are on disk.
    public func flush() async {
        startBatchWrite()
        await lastWrite?.value
    }

    /// Removes every visit to `url`, including ones not written yet.
    public func deleteHistory(for url: URL) async throws {
        generation += 1
        let site = url.host().map(PrivacyReportSite.name(forHost:))
        if let site { deletedSites[site] = Date() }
        remove {
            if case .trackers(_, let tracked, _) = $0 { return tracked == site }
            return $0.url == url
        }
        try await afterPendingWrites { try await AppDatabase.deleteHistory(for: url, in: $0) }
    }

    /// Removes visits made at or after `start`, or all history when `start` is nil, including
    /// visits not written yet.
    public func clearHistory(since start: Date? = nil) async throws {
        generation += 1
        clears.append(Clear(from: start, at: Date()))
        // A judgement takes well under a second; the last few clears are plenty.
        if clears.count > 8 { clears.removeFirst(clears.count - 8) }
        if let start {
            remove {
                switch $0 {
                case .visit(let visit): visit.visitedAt >= start
                case .pick(_, _, let date): date >= start
                case .trackers(_, _, let date): date >= start
                case .title: false
                }
            }
        } else {
            remove { _ in true }
        }
        if pending.isEmpty {
            scheduledFlush?.cancel()
            scheduledFlush = nil
        }
        try await afterPendingWrites { try await AppDatabase.clearHistory(since: start, in: $0) }
    }

    /// A delete or clear: from the buffer, from a failed batch waiting to go again, and from a
    /// batch on its way now should it fail (`removals`).
    private func remove(_ removes: @escaping (HistoryChange) -> Bool) {
        pending.removeAll(where: removes)
        carry.removeAll(where: removes)
        if !inFlight.isEmpty { removals.append((generation, removes)) }
    }

    private func enqueue(_ change: HistoryChange) {
        pending.append(change)
        if pending.count >= batchSize {
            startBatchWrite()
        } else if scheduledFlush == nil {
            let interval = interval
            scheduledFlush = Task { [weak self] in
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                await self?.startBatchWrite()
            }
        }
    }

    /// Takes the buffer and chains its write after the previous one, without waiting for it.
    private func startBatchWrite() {
        scheduledFlush?.cancel()
        scheduledFlush = nil
        guard !pending.isEmpty || !carry.isEmpty else { return }
        let buffered = pending
        pending = []
        let previous = lastWrite
        let writer = writer
        // The buffer was filtered by every delete up to now; a failed batch in `carry`, by every
        // delete up to when it is taken (`remove`).
        let started = generation
        batches += 1
        let number = batches
        inFlight[number] = started
        lastWrite = Task {
            await previous?.value
            // A failed batch before this one goes first, so a newer title is never overwritten.
            let batch = self.carry + buffered
            self.carry = []
            do {
                try await AppDatabase.apply(batch, to: writer)
            } catch {
                self.lastError = error
                WriteFailures.note("history.batch", error)
                self.keepFailed(batch, from: started)
                self.retryLater()
            }
            self.landed(number)
        }
    }

    /// A failed batch goes again after `storeWriteRetryDelay`, with whatever came meanwhile.
    private func retryLater() {
        guard !retryScheduled else { return }
        retryScheduled = true
        Task { [weak self] in
            try? await Task.sleep(for: FixedChoices.storeWriteRetryDelay)
            await self?.retryCarry()
        }
    }

    private func retryCarry() {
        retryScheduled = false
        if !carry.isEmpty { startBatchWrite() }
    }

    /// A batch that did not commit (it rolled back whole) is kept, so a visit is not lost to a
    /// full disk or a lock held too long, and goes with the next batch write or `flush()`. What a
    /// delete or clear made since it was taken removes is left out.
    private func keepFailed(_ batch: [HistoryChange], from started: Int) {
        var kept = batch
        for removal in removals where removal.generation > started { kept.removeAll(where: removal.removes) }
        carry = kept + carry
    }

    /// A batch is done: deletes no batch on its way predates are let go.
    private func landed(_ number: Int) {
        inFlight[number] = nil
        let oldest = inFlight.values.min()
        removals.removeAll { removal in oldest.map { removal.generation <= $0 } ?? true }
    }

    /// Writes the buffer, then runs `operation` after it and every write already started, in the
    /// same chain. Maintenance prunes through this, so a buffered visit is never pruned around.
    /// `clearing`: `operation` deletes history (another device's delete or clear), so an import
    /// under way stops as it does for one made here.
    func afterBufferedWrites(
        clearing: Bool = false, _ operation: @escaping @Sendable (any DatabaseWriter) async throws -> Void
    ) async throws {
        if clearing { generation += 1 }
        startBatchWrite()
        try await afterPendingWrites(operation)
    }

    /// One batch of an import (`AppDatabase.importHistory`): written after the visits buffered now
    /// and every write already started, unless history was deleted or cleared since the import
    /// began (`generation`), which throws `HistoryImportStopped`. Checked here, on the actor, so
    /// a clear that comes after this call runs after the batch and clears it too.
    func importBatch(
        generation expected: Int, _ operation: @escaping @Sendable (any DatabaseWriter) async throws -> Int
    ) async throws -> Int {
        guard expected == generation else { throw HistoryImportStopped() }
        startBatchWrite()
        let previous = lastWrite
        let writer = writer
        let task = Task<Int, any Error> {
            await previous?.value
            return try await operation(writer)
        }
        lastWrite = Task { _ = try? await task.value }
        return try await task.value
    }

    /// Runs `operation` after every write already started, in the same chain (deletes, maintenance).
    func afterPendingWrites(_ operation: @escaping @Sendable (any DatabaseWriter) async throws -> Void) async throws {
        let previous = lastWrite
        let writer = writer
        let task = Task<Void, any Error> {
            await previous?.value
            try await operation(writer)
        }
        lastWrite = Task { _ = try? await task.value }
        try await task.value
    }
}

/// An import stopped because history was deleted or cleared while it ran.
public struct HistoryImportStopped: Error, Sendable {}
