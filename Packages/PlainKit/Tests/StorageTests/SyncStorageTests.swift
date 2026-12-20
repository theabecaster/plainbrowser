import BrowserCore
import Foundation
import PlainSQLite
import PlainTestSupport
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
    @Test(arguments: ["favorite", "readingListItem", "historyVisit", "profile", "tab", "package"])
    func aTriggerWriteWithoutTheFunctionFails(_ table: String) throws {
        let queue = try InMemoryDatabase()
        try AppDatabase.migrator.migrate(queue)
        let insert = [
            "favorite": "INSERT INTO favorite (url, title, position) VALUES ('https://a.example/', 'A', 0)",
            "readingListItem": "INSERT INTO readingListItem (url, address, addedAt) VALUES ('https://a.example/', 'a.example', '2024-03-01 00:00:00.000')",
            "historyVisit": "INSERT INTO historyVisit (url, visitedAt) VALUES ('https://a.example/', '2024-03-01 00:00:00.000')",
            "profile": "INSERT INTO profile (id, name, position) VALUES ('00000000-0000-4000-8000-000000000002', 'Work', 1)",
            "tab": "INSERT INTO tab (id, position, lastActiveAt) VALUES ('00000000-0000-4000-8000-000000000003', 0, '2024-03-01 00:00:00.000')",
            "package": "INSERT INTO package (key, code, carrier, name, savedAt) VALUES ('1Z999', '1Z999', 'ups', 'UPS', '2024-03-01 00:00:00.000')",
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

    @Test func batchedApplyPlacesFavoritesInOrderAndBatchedDeletionsRenumberDensely() async throws {
        let database = try AppDatabase.inMemory()
        try await database.startSyncTracking()
        let now = Date()
        let urls = (0..<20).map { URL(string: "https://fav\($0).example/")! }
        let desiredOrder = Array(urls.reversed())
        var batch: [SyncIncomingRecord] = [
            SyncIncomingRecord(recordName: "order", payload: .favoritesOrder(desiredOrder), modifiedAt: now, systemFields: nil),
        ]
        for (index, url) in urls.enumerated() {
            batch.append(SyncIncomingRecord(
                recordName: "rec-\(index)", payload: .favorite(url: url, title: "Fav \(index)"),
                modifiedAt: now, systemFields: nil))
        }
        try await database.applySyncRecords(batch, now: now)
        let afterInsert = try await database.favorites()
        #expect(afterInsert.map(\.url) == desiredOrder)
        #expect(afterInsert.map(\.position) == Array(0..<20))
        #expect(try await database.syncOutbox().isEmpty)

        // Delete every even-indexed record in one batched call.
        let toDelete = (0..<20).filter { $0.isMultiple(of: 2) }.map { "rec-\($0)" }
        try await database.applySyncDeletions(recordNames: toDelete)
        let remaining = try await database.favorites()
        let expectedRemaining = desiredOrder.enumerated().compactMap { _, url in
            urls.firstIndex(of: url).flatMap { $0.isMultiple(of: 2) ? nil : url }
        }
        #expect(remaining.map(\.url) == expectedRemaining)
        #expect(remaining.map(\.position) == Array(0..<10))
    }

    @Test func twoFavoritesOrdersInOneBatchMatchSequentialConflictResolution() async throws {
        let a = URL(string: "https://a.example/")!
        let b = URL(string: "https://b.example/")!
        let c = URL(string: "https://c.example/")!
        // Sort three permutations by fingerprint so initial < loser < winner.
        // Without materializing the first order before evaluating `localWins` for the second,
        // the second equal-timestamp record would compare against the stale initial order and
        // wrongly overwrite the higher-fingerprint winner.
        let permutations = [[a, b, c], [a, c, b], [b, a, c], [b, c, a], [c, a, b], [c, b, a]]
            .sorted { SyncPayload.favoritesOrder($0).fingerprint < SyncPayload.favoritesOrder($1).fingerprint }
        let initial = permutations[0]
        let loser = permutations[1]
        let winner = permutations[5]
        let stamp = Date(timeIntervalSince1970: 1_800_000_000)

        func makeDatabase() async throws -> AppDatabase {
            let db = try AppDatabase.inMemory()
            for (index, url) in initial.enumerated() {
                try await db.addFavorite(url: url, title: "F\(index)")
            }
            try await db.startSyncTracking()
            for change in try await db.syncOutbox() {
                try await db.markSyncSent(change.entity, revision: change.revision)
            }
            return db
        }

        let records = [
            SyncIncomingRecord(recordName: "order-1", payload: .favoritesOrder(winner), modifiedAt: stamp, systemFields: nil),
            SyncIncomingRecord(recordName: "order-2", payload: .favoritesOrder(loser), modifiedAt: stamp, systemFields: nil),
        ]

        let batched = try await makeDatabase()
        try await batched.applySyncRecords(records, now: stamp)

        let sequential = try await makeDatabase()
        for record in records {
            try await sequential.applySyncRecord(
                recordName: record.recordName, payload: record.payload, modifiedAt: record.modifiedAt,
                systemFields: record.systemFields, now: stamp)
        }

        #expect(try await sequential.favorites().map(\.url) == winner)
        #expect(try await batched.favorites().map(\.url) == winner)
        #expect(try await batched.favorites().map(\.url) == (try await sequential.favorites().map(\.url)))
    }

    // MARK: Pre-submission bug audit (build/bug-audit-proof/findings.md)

    /// M3: another device's delete of a page takes the address bar picks made until it, never a
    /// newer one made here.
    @Test func aSyncedPageDeleteKeepsANewerPick() async throws {
        let database = try AppDatabase.inMemory()
        try await database.startSyncTracking(account: "a")
        let deletedAt = Date()
        // Visited again after the delete (a page with no visits left goes with all its picks).
        try await database.apply([
            .visit(HistoryVisit(url: page, title: "A", visitedAt: deletedAt.addingTimeInterval(-120))),
            .pick(input: "old", url: page, at: deletedAt.addingTimeInterval(-60)),
            .visit(HistoryVisit(url: page, title: "A", visitedAt: deletedAt.addingTimeInterval(30))),
            .pick(input: "new", url: page, at: deletedAt.addingTimeInterval(60)),
        ])
        let clear = SyncedHistoryClear(id: "clear-page", url: page, from: nil, to: deletedAt)
        try await database.applySyncRecord(
            recordName: "clear-page", payload: .historyClear(clear), modifiedAt: deletedAt, systemFields: nil,
            now: deletedAt.addingTimeInterval(120))
        #expect(try await database.recentVisits(limit: 10).map(\.visitedAt) == [deletedAt.addingTimeInterval(30)])
        let picks = try await database.writer.read { try String.fetchAll($0, sql: "SELECT input FROM inputHistory") }
        #expect(picks == ["new"])
    }

    /// W16 (a): another device's Clear History stops a history import under way here, as a clear
    /// made here does.
    @Test func aClearFromAnotherDeviceStopsAnImport() async throws {
        let database = try AppDatabase.inMemory()
        try await database.startSyncTracking(account: "a")
        let generation = await database.historyRecorder.generation
        let now = Date()
        let clear = SyncedHistoryClear(id: "clear-all", url: nil, from: nil, to: now)
        try await database.applySyncHistoryRecords(
            [SyncIncomingRecord(recordName: "clear-all", payload: .historyClear(clear), modifiedAt: now, systemFields: nil)],
            now: now)
        let pages = [ImportedPage(url: page, title: "Old", date: now.addingTimeInterval(-86_400))]
        let result = try await database.importHistory(pages, generation: generation)
        #expect(result.stop == .historyCleared)
        #expect(try await database.recentVisits(limit: 10).isEmpty)
    }

    /// W16 (c): a favorite, reading list page or package kept from before a switch of account,
    /// deleted and added again, is new: it syncs to the current account.
    @Test func somethingDeletedAndAddedAgainAfterAnAccountSwitchSyncs() async throws {
        let database = try AppDatabase.inMemory()
        try await database.addFavorite(url: page, title: "A")
        try await database.saveForLater(SavedPage(url: page, title: "A"))
        try await database.startSyncTracking(account: "second", markingExisting: false)
        let favorite = SyncEntity(.favorite, page.absoluteString)
        let reading = SyncEntity(.readingItem, page.absoluteString)
        for entity in [favorite, reading] {
            #expect(Self.isExcluded(try await database.syncSnapshot(for: entity, recordName: nil).value))
        }
        try await database.removeFavorite(url: page)
        try await database.addFavorite(url: page, title: "A again")
        try await database.removeFromReadingList(url: page)
        try await database.saveForLater(SavedPage(url: page, title: "A again"))
        for entity in [favorite, reading] {
            guard case .value = try await database.syncSnapshot(for: entity, recordName: nil).value else {
                Issue.record("added again, it must sync")
                continue
            }
        }
    }

    private static func isExcluded(_ value: SyncSnapshot.Value) -> Bool {
        if case .excluded = value { true } else { false }
    }

    /// D5: a history delete not sent when sync stops is held for its account, and only for it;
    /// a purge holds nothing.
    @Test func unsentHistoryDeletesAreHeldForTheirAccount() async throws {
        let database = try AppDatabase.inMemory()
        try await database.startSyncTracking(account: "first")
        try await database.apply([.visit(HistoryVisit(url: page, title: "A", visitedAt: Date().addingTimeInterval(-60)))])
        try await database.clearHistory(since: nil)
        let clears: @Sendable (Database) throws -> Int = { try Int.fetchOne($0, sql: "SELECT count(*) FROM syncHistoryClear") ?? 0 }
        try await database.stopSyncTracking()
        #expect(try await database.writer.read(clears) == 0)
        #expect(try await database.syncState(SyncSchema.heldHistoryClearsKey) != nil)
        // Another account: not replayed, still held.
        try await database.startSyncTracking(account: "second", markingExisting: false, resetting: true)
        #expect(try await database.writer.read(clears) == 0)
        #expect(try await database.syncOutbox().allSatisfy { $0.entity.kind != .historyClear })
        // The first account again: back in the outbox and in the deletes fetched visits meet.
        try await database.startSyncTracking(account: "first", resetting: true)
        #expect(try await database.writer.read(clears) == 1)
        #expect(try await database.syncOutbox().contains { $0.entity.kind == .historyClear })
        #expect(try await database.syncState(SyncSchema.heldHistoryClearsKey) == nil)
        // A purge's stop holds nothing: the clear waiting in the outbox goes with the account's data.
        try await database.stopSyncTrackingAfterPurge()
        #expect(try await database.syncState(SyncSchema.heldHistoryClearsKey) == nil)
        // A purge while sync is not running drops what an earlier stop held.
        try await database.startSyncTracking(account: "first")
        try await database.clearHistory(since: nil)
        try await database.stopSyncTracking()
        #expect(try await database.syncState(SyncSchema.heldHistoryClearsKey) != nil)
        try await database.recordDevicePurge()
        #expect(try await database.syncState(SyncSchema.heldHistoryClearsKey) == nil)
        // So does a profile database's stop for a purge.
        try await database.startSyncTracking(account: "first")
        try await database.clearHistory(since: nil)
        try await database.stopSyncTracking(holdingClears: false)
        #expect(try await database.syncState(SyncSchema.heldHistoryClearsKey) == nil)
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

    /// A wall-clock ratio of two async runs: a burst of host load during one side fails it, so it
    /// runs only with PLAIN_SLOW_TESTS=1.
    @Test(.enabled(if: SlowTests.enabled, "slow; runs with PLAIN_SLOW_TESTS=1")) func trackingAddsLittleToHistoryWrites() async throws {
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
    private typealias Collected = StreamCollector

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
