import Foundation
import PlainSQLite
@testable import Storage
import Testing

/// The two observations, with controlled barriers (a write, then a bounded wait for the value),
/// never as raw emission transcripts: coalescing is allowed. A missing emission fails after the
/// timeout, and a finished stream fails at once (`ObservedValues`).
@Suite struct ObservationTests {
    @Test func favoritesChangesDeliversTheInitialValueThenEachWrite() async throws {
        let database = try AppDatabase.inMemory()
        let values = ObservedValues(database.favoritesChanges())
        defer { values.cancel() }
        await values.wait("initial empty value") { $0.isEmpty }
        try await database.addFavorite(url: URL(string: "https://a.example/")!, title: "A")
        await values.wait("the added favorite") { $0.count == 1 }
        try await database.writer.write { db in try db.execute(sql: "DELETE FROM favorite") }
        await values.wait("empty after the delete") { $0.isEmpty }
    }

    @Test func syncOutboxChangesReportsNonEmptyCounts() async throws {
        let database = try AppDatabase.inMemory()
        try await database.startSyncTracking()
        let values = ObservedValues(database.syncOutboxChanges())
        defer { values.cancel() }
        try await database.addFavorite(url: URL(string: "https://a.example/")!, title: "A")
        await values.wait("the favorite and the favorites' order") { $0 == 2 }
    }

    /// The wait itself: a missing value times out, a finished stream fails at once, a cancelled
    /// test stops waiting.
    @Test func waitsAreBoundedAndNoticeCompletion() async {
        let (silent, keep) = AsyncStream<Int>.makeStream()
        let never = ObservedValues(silent)
        let started = ContinuousClock.now
        #expect(await never.waitOutcome(timeout: .milliseconds(50)) { _ in true }.0 == .timedOut)
        #expect(ContinuousClock.now - started < .seconds(2))

        let finishing = ObservedValues(AsyncStream<Int> { $0.yield(1); $0.finish() })
        let started2 = ContinuousClock.now
        #expect(await finishing.waitOutcome(timeout: .seconds(5)) { $0 == 2 }.0 == .finished)
        #expect(ContinuousClock.now - started2 < .seconds(2))

        let waiter = Task { await never.waitOutcome(timeout: .seconds(30)) { _ in true }.0 }
        waiter.cancel()
        #expect(await waiter.value == .cancelled)
        keep.finish()
        never.cancel()
    }
}
