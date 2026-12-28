import BrowserCore
import CloudKit
@testable import CloudSync
import Foundation
import PlainSQLite
@testable import Storage
import Testing

/// The first sync, ended at each of its writes (docs/decisions.md, "iCloud sync", Accounts): what a
/// later start with the same account, another one or none finds.
@Suite struct SyncFirstRunTests {
    let server = FakeServer()

    /// Where the app ends. The start writes these `syncState` rows in this order; the write of the
    /// named one fails, which leaves the database as it is when the app quits just before it.
    enum End: String, CaseIterable, Sendable {
        case beforeAnyStart
        case accountsSeen
        case deviceID
        case account
    }

    private func url(_ path: String) -> URL { URL(string: "https://example.com/\(path)")! }

    private func count(_ table: String, in database: AppDatabase) async throws -> Int {
        try await database.writer.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \"\(table)\"") ?? 0 }
    }

    private func deviceRecord(_ name: String) throws -> CKRecord {
        let record = CKRecord(
            recordType: SyncRecordType.device,
            recordID: CKRecord.ID(recordName: UUID().uuidString.lowercased(), zoneID: SyncZone.plain))
        record["modifiedAt"] = Date() as NSDate
        record["kind"] = "phone"
        record.encryptedValues["name"] = name
        record.encryptedValues["tabs"] = try JSONEncoder().encode([
            DeviceTab(url: url(name), title: name, profileID: Profile.defaultID, lastActiveAt: Date()),
        ])
        return record
    }

    /// One of each synced kind, as another device of the account sent them.
    private func everyKind() async throws -> [CKRecord] {
        let cloud = FakeServer()
        let other = try FakeDevice("Other", server: cloud)
        await other.start()
        try await other.database.addFavorite(url: url("their-favorite"), title: "Favorite")
        try await other.database.saveForLater(SavedPage(url: url("their-reading"), title: "Reading"))
        try await other.database.apply([.visit(HistoryVisit(url: url("their-page"), title: "Page", visitedAt: Date()))])
        try await other.database.insertTestProfile(id: UUID(), name: "Work", position: 1)
        try await other.database.insertTestTab(url: url("their-tab"), title: "Tab")
        await other.send(to: cloud)
        for type in [
            SyncRecordType.favorite, SyncRecordType.readingItem, SyncRecordType.historyPage, SyncRecordType.profile,
            SyncRecordType.device,
        ] {
            #expect(!cloud.records(ofType: type).isEmpty)
        }
        return cloud.records
    }

    private func addOwnData(to database: AppDatabase) async throws {
        try await database.addFavorite(url: url("own-favorite"), title: "Own")
        try await database.saveForLater(SavedPage(url: url("own-reading"), title: "Own"))
        try await database.apply([
            .visit(HistoryVisit(url: url("own-page"), title: "Own", visitedAt: Date().addingTimeInterval(-60))),
        ])
        try await database.insertTestTab(url: url("own-tab"), title: "Own")
    }

    /// A first run for "first" that ends at `end`, with a fetch before the start and one after it.
    private func firstRun(_ end: End, on database: AppDatabase, fetching records: [CKRecord]) async throws {
        let app = try FakeDevice("A", server: server, database: database)
        database.holdOtherDevices()
        await app.coordinator.setRetryWait {}
        await app.coordinator.fetched(modifications: records, deletions: [])
        guard end != .beforeAnyStart else { return }
        try await database.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER end_here BEFORE INSERT ON syncState WHEN new.key = '\(end.rawValue)'
                BEGIN SELECT RAISE(ABORT, 'the app ends here'); END
                """)
        }
        await app.start(account: "first")
        #expect(await app.coordinator.isRunning == false)
        await app.coordinator.fetched(modifications: records, deletions: [])
        try await database.writer.write { db in try db.execute(sql: "DROP TRIGGER end_here") }
        #expect(try await database.syncState(AppDatabase.syncAccountKey) == nil)
    }

    private func expectOnlyOwnData(in database: AppDatabase) async throws {
        #expect(try await database.favorites().map(\.url) == [url("own-favorite")])
        #expect(try await count("readingListItem", in: database) == 1)
        #expect(try await database.recentVisits(limit: 10).map(\.url) == [url("own-page")])
        #expect(try await count("tab", in: database) == 1)
        #expect(try await count("syncRecord", in: database) == 0)
        #expect(try await count("syncDevice", in: database) == 0)
    }

    private func expectOwnDataSent() {
        #expect(server.records(ofType: SyncRecordType.favorite).compactMap { $0.encryptedValues["url"] as? String }
            == [url("own-favorite").absoluteString])
        #expect(server.records(ofType: SyncRecordType.readingItem).count == 1)
        #expect(server.records(ofType: SyncRecordType.historyPage).count == 1)
        #expect(server.records(ofType: SyncRecordType.device).count == 1)
    }

    // MARK: Each end, then each kind of start

    @Test(arguments: End.allCases) func nothingFetchedIsStoredBeforeItsAccount(end: End) async throws {
        let database = try AppDatabase.inMemory()
        try await addOwnData(to: database)
        try await firstRun(end, on: database, fetching: try await everyKind())
        try await expectOnlyOwnData(in: database)
    }

    @Test(arguments: End.allCases) func theNextStartWithAnotherAccountIsAFirstSync(end: End) async throws {
        let database = try AppDatabase.inMemory()
        try await addOwnData(to: database)
        try await firstRun(end, on: database, fetching: try await everyKind())

        let next = try FakeDevice("A", server: server, database: database)
        await next.start(account: "second")
        #expect(try await database.otherDevices().isEmpty)
        await next.send(to: server)
        expectOwnDataSent()
        #expect(try await database.favorites().map(\.url) == [url("own-favorite")])
        #expect(try await database.recentVisits(limit: 10).map(\.url) == [url("own-page")])
    }

    @Test(arguments: End.allCases) func theNextStartWithTheSameAccountMergesBothSides(end: End) async throws {
        let database = try AppDatabase.inMemory()
        try await addOwnData(to: database)
        let records = try await everyKind()
        try await firstRun(end, on: database, fetching: records)

        let next = try FakeDevice("A", server: server, database: database)
        await next.start(account: "first")
        await next.send(to: server)
        expectOwnDataSent()
        await next.coordinator.fetched(modifications: records, deletions: [])
        #expect(Set(try await database.favorites().map(\.url)) == [url("own-favorite"), url("their-favorite")])
        #expect(try await count("readingListItem", in: database) == 2)
        #expect(Set(try await database.recentVisits(limit: 10).map(\.url)) == [url("own-page"), url("their-page")])
        #expect(try await database.otherDevices().map(\.name) == ["Other"])
        #expect(next.host.applied.map(\.name).contains("Work"))
    }

    @Test(arguments: End.allCases) func theNextStartWithNoAccountKeepsTheDevicesOwnData(end: End) async throws {
        let database = try AppDatabase.inMemory()
        try await addOwnData(to: database)
        try await firstRun(end, on: database, fetching: try await everyKind())

        let next = try FakeDevice("A", server: server, database: database)
        await next.coordinator.stop()
        try await expectOnlyOwnData(in: database)
    }

    // MARK: Devices fetched before the start

    /// The engine's state waits for them: a quit meanwhile fetches them again.
    @Test func devicesFetchedBeforeTheStartAreStoredByIt() async throws {
        let a = try FakeDevice("A", server: server)
        let kept = try deviceRecord("kept"), deleted = try deviceRecord("deleted")
        await a.coordinator.fetched(modifications: [kept, deleted], deletions: [])
        #expect(await a.coordinator.savesEngineState == false)
        await a.coordinator.fetched(modifications: [], deletions: [(deleted.recordID, SyncRecordType.device)])
        #expect(try await count("syncDevice", in: a.database) == 0)

        await a.start()
        #expect(try await a.database.otherDevices().map(\.name) == ["kept"])
        #expect(await a.coordinator.savesEngineState)
    }

    @Test func devicesFetchedBeforeASignOutAreDropped() async throws {
        let a = try FakeDevice("A", server: server)
        await a.coordinator.fetched(modifications: [try deviceRecord("early")], deletions: [])
        await a.coordinator.stop()
        await a.start(account: "second")
        #expect(try await count("syncDevice", in: a.database) == 0)
    }

    @Test func devicesFetchedAfterAStopWaitForTheNextStart() async throws {
        let a = try FakeDevice("A", server: server)
        await a.start(account: "first")
        await a.coordinator.stop()
        await a.coordinator.fetched(modifications: [try deviceRecord("early")], deletions: [])

        let next = try FakeDevice("A", server: server, database: a.database)
        await next.start(account: "first")
        #expect(try await count("syncDevice", in: a.database) == 0)
    }

    @Test(arguments: [false, true]) func aFirstStartBeginsWithAnEmptyDeviceList(accountSeen: Bool) async throws {
        let a = try FakeDevice("A", server: server)
        try await a.database.saveOtherDevice(OtherDevice(
            id: UUID().uuidString.lowercased(), name: "Earlier", kind: .phone, updatedAt: Date(),
            tabs: [DeviceTab(url: url("earlier"), title: "Earlier", profileID: Profile.defaultID, lastActiveAt: Date())]))
        if accountSeen {
            try await a.database.setSyncState(AppDatabase.syncAccountsSeenKey, try JSONEncoder().encode(["first"]))
        }
        await a.start(account: "second")
        #expect(try await count("syncDevice", in: a.database) == 0)
        #expect(try await a.database.otherDevices().isEmpty)
    }
}
