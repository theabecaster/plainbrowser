import BrowserCore
import Foundation
import GRDB
import PlainSQLite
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
        let queue = try DatabaseQueue()
        try AppDatabase.grdbMigrator.migrate(queue, upTo: "v15.closedSplitFocus")
        try queue.write { db in
            try db.execute(sql: "INSERT INTO favorite (url, title, position) VALUES ('https://a.example/', 'A', 0)")
            try db.execute(sql: "INSERT INTO profile (id, name, position) VALUES ('00000000-0000-0000-0000-000000000001', 'Personal', 0)")
        }
        try AppDatabase.grdbMigrator.migrate(queue)
        let (tables, favorites) = try queue.read { db in
            (
                try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name LIKE 'sync%'"),
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM favorite")
            )
        }
        #expect(Set(tables) == ["syncOutbox", "syncRecord", "syncLoser", "syncExcluded", "syncHistoryClear", "syncDevice", "syncState"])
        #expect(favorites == 1)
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
