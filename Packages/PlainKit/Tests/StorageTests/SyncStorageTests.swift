import BrowserCore
import Foundation
import PlainSQLite
import Synchronization
@testable import Storage
import Testing

/// iCloud sync's bookkeeping in the database: change tracking, applying, history deletes.
@Suite struct SyncStorageTests {
    private let page = URL(string: "https://a.example/page")!

    @Test func nothingIsTrackedUntilSyncStarts() async throws {
        let database = try AppDatabase.inMemory()
        try await database.addFavorite(url: page, title: "A")
        try await database.clearHistory(since: nil)
        #expect(try await database.syncOutbox().isEmpty)
        // A history delete without sync leaves no record for other devices either.
        #expect(try await database.writer.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM syncHistoryClear") } == 0)
    }

    @Test func startingMarksExistingDataAtTheEpochAndTracksEveryWriter() async throws {
        let database = try AppDatabase.inMemory()
        try await database.addFavorite(url: page, title: "A")
        try await database.apply([.visit(HistoryVisit(url: page, title: "A", visitedAt: Date()))])
        let marked = try await database.startSyncTracking()
        #expect(marked == 3) // the favorite, the favorites' order, the page
        #expect(try await database.syncOutbox().allSatisfy { $0.changedAt == Date(timeIntervalSince1970: 0) })
        for change in try await database.syncOutbox() { try await database.markSyncSent(change.entity, revision: change.revision) }

        try await database.saveForLater(SavedPage(url: page, title: "Read"))
        try await database.historyRecorder.record(HistoryVisit(url: page, title: "A", visitedAt: Date()))
        await database.historyRecorder.flush()
        let kinds = Set(try await database.syncOutbox().map(\.entity.kind))
        #expect(kinds == [.readingItem, .historyPage])
    }

    @Test func aSendClearsOnlyWhatDidNotChangeSince() async throws {
        let database = try AppDatabase.inMemory()
        try await database.startSyncTracking()
        try await database.addFavorite(url: page, title: "A")
        let entity = SyncEntity(.favorite, page.absoluteString)
        let first = try #require(try await database.pendingSyncChange(entity))
        // Changed again at once (the same millisecond, likely): a newer revision all the same.
        let favorite = try #require(try await database.favorite(for: page))
        try await database.renameFavorite(id: favorite.id!, title: "B")
        try await database.markSyncSent(entity, revision: first.revision)
        let second = try #require(try await database.pendingSyncChange(entity))
        #expect(second.revision > first.revision)
        try await database.markSyncSent(entity, revision: second.revision)
        #expect(try await database.pendingSyncChange(entity) == nil)
    }

    @Test func appliedChangesAreNotSentBack() async throws {
        let database = try AppDatabase.inMemory()
        try await database.startSyncTracking()
        try await database.applySyncRecord(
            recordName: "r1", payload: .favorite(url: page, title: "Remote"), modifiedAt: Date(), systemFields: nil)
        #expect(try await database.favorites().map(\.title) == ["Remote"])
        #expect(try await database.syncOutbox().isEmpty)
        try await database.applySyncDeletion(recordName: "r1")
        #expect(try await database.favorites().isEmpty)
    }

    @Test func aRemoteHistoryDeleteRemovesCoveredVisitsAndBlocksLateOnes() async throws {
        let database = try AppDatabase.inMemory()
        try await database.startSyncTracking()
        let now = Date()
        try await database.apply([.visit(HistoryVisit(url: page, title: "A", visitedAt: now.addingTimeInterval(-60)))])
        let clear = SyncedHistoryClear(id: "c1", url: page, from: nil, to: now)
        try await database.applySyncRecord(recordName: "c1", payload: .historyClear(clear), modifiedAt: now, systemFields: nil)
        #expect(try await database.recentVisits(limit: 10).isEmpty)
        // A visit from before the delete, written late, stays out; a later one goes in.
        try await database.apply([.visit(HistoryVisit(url: page, title: "A", visitedAt: now.addingTimeInterval(-30)))])
        #expect(try await database.recentVisits(limit: 10).isEmpty)
        try await database.apply([.visit(HistoryVisit(url: page, title: "A", visitedAt: now.addingTimeInterval(1)))])
        #expect(try await database.recentVisits(limit: 10).count == 1)
    }

    @Test func stoppingKeepsTheDataAndTheDevice() async throws {
        let database = try AppDatabase.inMemory()
        let device = try await database.syncDeviceID()
        try await database.startSyncTracking()
        try await database.addFavorite(url: page, title: "A")
        try await database.saveOtherDevice(OtherDevice(
            id: "other", name: "iPad", kind: .pad, updatedAt: Date(),
            tabs: [DeviceTab(url: page, title: "A", profileID: Profile.defaultID, lastActiveAt: Date())]))
        #expect(try await database.otherDevices().count == 1)
        try await database.stopSyncTracking()
        #expect(try await database.favorites().count == 1)
        #expect(try await database.otherDevices().isEmpty)
        #expect(try await database.syncOutbox().isEmpty)
        #expect(try await database.syncDeviceID() == device)
    }

    @Test func staleDevicesAndOtherProfilesTabsAreNotListed() async throws {
        let database = try AppDatabase.inMemory()
        let work = UUID()
        let tabs = [DeviceTab(url: page, title: "A", profileID: work, lastActiveAt: Date())]
        try await database.saveOtherDevice(OtherDevice(id: "fresh", name: "iPad", kind: .pad, updatedAt: Date(), tabs: tabs))
        try await database.saveOtherDevice(OtherDevice(
            id: "stale", name: "Old", kind: .phone, updatedAt: Date().addingTimeInterval(-FixedChoices.otherDeviceLifetime - 60),
            tabs: tabs))
        #expect(try await database.otherDevices(profile: work).map(\.id) == ["fresh"])
        #expect(try await database.otherDevices(profile: Profile.defaultID).isEmpty)
    }

    @Test func migrationFromTheLastReleaseKeepsEverything() throws {
        let queue = try InMemoryDatabase()
        try AppDatabase.migrator.migrate(queue, upTo: "v15.closedSplitFocus")
        try queue.bootstrapWrite { db in
            try db.execute(sql: "INSERT INTO favorite (url, title, position) VALUES ('https://a.example/', 'A', 0)")
            try db.execute(sql: "INSERT INTO profile (id, name, position) VALUES ('00000000-0000-0000-0000-000000000001', 'Personal', 0)")
        }
        try AppDatabase.migrator.migrate(queue)
        let (tables, favorites) = try queue.bootstrapRead { db in
            (
                try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name LIKE 'sync%'"),
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM favorite")
            )
        }
        #expect(Set(tables) == ["syncOutbox", "syncRecord", "syncLoser", "syncExcluded", "syncHistoryClear", "syncDevice", "syncState"])
        #expect(favorites == 1)
    }

    /// The sync triggers call `plain_sync_tracking()`: a connection that does not register it (a
    /// build from before sync, `grdb-removal.md`, "Found along the way") fails every write to a
    /// trigger table, and the write leaves nothing behind.
    @Test(arguments: ["favorite", "readingListItem", "historyVisit", "profile", "tab"])
    func aTriggerWriteWithoutTheFunctionFails(_ table: String) throws {
        let queue = try InMemoryDatabase()
        try AppDatabase.migrator.migrate(queue)
        let insert = [
            "favorite": "INSERT INTO favorite (url, title, position) VALUES ('https://a.example/', 'A', 0)",
            "readingListItem": "INSERT INTO readingListItem (url, address, addedAt) VALUES ('https://a.example/', 'a.example', '2024-03-01 00:00:00.000')",
            "historyVisit": "INSERT INTO historyVisit (url, visitedAt) VALUES ('https://a.example/', '2024-03-01 00:00:00.000')",
            "profile": "INSERT INTO profile (id, name, position) VALUES ('00000000-0000-4000-8000-000000000002', 'Work', 1)",
            "tab": "INSERT INTO tab (id, position, lastActiveAt) VALUES ('00000000-0000-4000-8000-000000000003', 0, '2024-03-01 00:00:00.000')",
        ][table]!
        let failure = #expect(throws: DatabaseError.self) { try queue.bootstrapWrite { db in try db.execute(sql: insert) } }
        #expect(failure?.message == "no such function: plain_sync_tracking")
        #expect(try queue.bootstrapRead { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table)") } == 0)
    }

    @Test func profileRowsAreWrittenOnlyWhenTheyChange() async throws {
        let database = try AppDatabase.inMemory()
        let work = Profile(name: "Work")
        let session = TabSession(windows: [], tabs: [], recentlyClosed: [], profiles: [.personal, work])
        try await database.writer.write { db in _ = try TabSessionWriter.writeSession(session, over: nil, in: db) }
        try await database.startSyncTracking()
        for change in try await database.syncOutbox() { try await database.markSyncSent(change.entity, revision: change.revision) }
        var renamed = work
        renamed.name = "Job"
        let next = TabSession(windows: [], tabs: [], recentlyClosed: [], profiles: [.personal, renamed])
        try await database.writer.write { db in _ = try TabSessionWriter.writeSession(next, over: session, in: db) }
        #expect(try await database.syncOutbox().map(\.entity.key) == [work.id.uuidString])
    }

    @Test func importedHistorySyncsAndThePrivacyReportNeverDoes() async throws {
        let database = try AppDatabase.inMemory()
        try await database.startSyncTracking()
        _ = try await database.importHistory([ImportedPage(url: page, title: "Imported", date: Date(), count: 3)])
        await database.historyRecorder.recordTrackers(["tracker.example"], site: "a.example")
        await database.historyRecorder.flush()
        #expect(try await database.syncOutbox().map(\.entity) == [SyncEntity(.historyPage, page.absoluteString)])
    }

    @Test func fingerprintsAreStable() {
        let payload = SyncPayload.favorite(url: page, title: "A")
        #expect(payload.fingerprint == SyncPayload.favorite(url: page, title: "A").fingerprint)
        #expect(payload.fingerprint != SyncPayload.favorite(url: page, title: "B").fingerprint)
    }
}

/// What change tracking adds to history writes (the page-load path), in memory.
@Suite struct SyncTrackingCostTests {
    private func write(_ database: AppDatabase) async throws -> Duration {
        let clock = ContinuousClock()
        let start = clock.now
        for batch in 0..<20 {
            let visits = (0..<50).map { index in
                HistoryChange.visit(HistoryVisit(
                    url: URL(string: "https://site\(index).example/page\(batch)")!, title: "Page", visitedAt: Date()))
            }
            try await database.apply(visits)
        }
        return clock.now - start
    }

    @Test func trackingAddsLittleToHistoryWrites() async throws {
        let off = try AppDatabase.inMemory()
        let on = try AppDatabase.inMemory()
        try await on.startSyncTracking()
        _ = try await write(try AppDatabase.inMemory()) // warm-up
        let without = try await write(off)
        let with = try await write(on)
        print("[plain-measure] 1,000 visits in 20 batches: tracking off \(without), on \(with)")
        #expect(with < without * 2)
    }
}

/// The two change streams (`favoritesChanges`, `syncOutboxChanges`): what each sends and skips.
/// Every wait is bounded, and each write waits for the value before it, so coalescing never hides
/// a value.
@Suite struct ChangeStreamTests {
    /// Collects a stream on its own task.
    private final class Collected<Element: Sendable>: Sendable {
        private final class State: Sendable {
            let values = Mutex<[Element]>([])
            let finished = Mutex(false)
        }

        private let state = State()
        private let task: Task<Void, Never>

        init(_ stream: AsyncStream<Element>) {
            let state = state
            task = Task {
                for await value in stream { state.values.withLock { $0.append(value) } }
                state.finished.withLock { $0 = true }
            }
        }

        deinit { task.cancel() }

        var all: [Element] { state.values.withLock { $0 } }
        func cancel() { task.cancel() }

        /// True once `count` values arrived, false after `timeout`.
        func has(_ count: Int, timeout: Duration = .seconds(5)) async -> Bool {
            await poll(timeout) { self.all.count >= count }
        }

        /// True once the stream ended, false after `timeout`.
        func ended(timeout: Duration = .seconds(5)) async -> Bool {
            await poll(timeout) { self.state.finished.withLock { $0 } }
        }

        private func poll(_ timeout: Duration, _ done: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while !done() {
                if ContinuousClock.now >= deadline { return false }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return true
        }
    }

    private let a = URL(string: "https://a.example/")!
    private let b = URL(string: "https://b.example/")!

    @Test func favoritesChangesSkipsAnEqualListAndEndsWhenCancelled() async throws {
        let database = try AppDatabase.inMemory()
        let lists = Collected(database.favoritesChanges())
        #expect(await lists.has(1), "the list as it is when the stream starts")
        try await database.addFavorite(url: a, title: "A")
        #expect(await lists.has(2))
        // A commit that changes the table and leaves the list equal sends nothing.
        try await database.writer.write { db in try db.execute(sql: "UPDATE favorite SET title = 'A'") }
        try await database.addFavorite(url: b, title: "B")
        #expect(await lists.has(3))
        #expect(lists.all.map { $0.map(\.title) } == [[], ["A"], ["A", "B"]])
        lists.cancel()
        #expect(await lists.ended())
    }

    @Test func syncOutboxChangesSendsEveryChangeButNeverAnEmptyOutbox() async throws {
        let database = try AppDatabase.inMemory()
        try await database.startSyncTracking()
        let counts = Collected(database.syncOutboxChanges())
        // The empty outbox at the start is not sent.
        let favorite = try await database.addFavorite(url: a, title: "A")
        #expect(await counts.has(1))
        // The favorite's entry is replaced: the count stays 2 and is sent again.
        try await database.renameFavorite(id: try #require(favorite.id), title: "Renamed")
        #expect(await counts.has(2))
        // Emptied (in one transaction, so no count in between exists): nothing is sent until
        // there is something to send again.
        try await database.writer.write { db in try db.execute(sql: "DELETE FROM syncOutbox") }
        try await database.markForSync(SyncEntity(.favorite, a.absoluteString))
        #expect(await counts.has(3))
        #expect(counts.all == [2, 2, 1])
        counts.cancel()
        #expect(await counts.ended())
    }
}
