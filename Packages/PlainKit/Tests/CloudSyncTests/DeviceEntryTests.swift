import BrowserCore
import CloudKit
@testable import CloudSync
import Foundation
import PlainSQLite
@testable import Storage
import Testing

/// "On Other Devices" lists only devices that exist: a reinstall takes over its earlier entry,
/// and an entry nothing refreshes ends on its own (owner, 2026-12-12: earlier installs on the
/// same phone stayed as separate devices for good).
@Suite struct DeviceEntryTests {
    let server = FakeServer()

    private func url(_ path: String) -> URL { URL(string: "https://example.com/\(path)")! }

    private var deviceRecords: [CKRecord] { server.records(ofType: SyncRecordType.device) }

    @Test func aReinstallTakesOverItsEarlierEntry() async throws {
        let keychain = FakeInstallID()
        let first = try FakeDevice("A", server: server, installID: keychain)
        let other = try FakeDevice("B", server: server)
        await first.start()
        await other.start()
        try await first.database.insertTestTab(url: url("before"), title: "Before")
        try await other.database.insertTestTab(url: url("b"), title: "B")
        await first.sync(server)
        await other.sync(server)
        #expect(try await other.database.otherDevices().count == 1)

        // Plain deleted and installed again: a new database, the same Keychain; its first fetch
        // brings every record, as a new install's does.
        let again = try FakeDevice("A again", server: server, installID: keychain, fetchesAll: true)
        await again.start()
        try await again.database.insertTestTab(url: url("after"), title: "After")
        await again.sync(server)
        await other.sync(server)

        let devices = try await other.database.otherDevices()
        #expect(devices.map(\.name) == ["A again"])
        #expect(devices.first?.tabs.map(\.url) == [url("after")])
        // One record per install on iCloud: A's (taken over) and B's.
        #expect(deviceRecords.count == 2)
        // The phone never lists its own earlier install as another device.
        #expect(try await again.database.otherDevices().map(\.name) == ["B"])
    }

    @Test func aReinstallsSaveReplacesTheEarlierRecordOnItsChangeTag() async throws {
        let keychain = FakeInstallID()
        let first = try FakeDevice("A", server: server, installID: keychain)
        await first.start()
        try await first.database.insertTestTab(url: url("before"), title: "Before")
        await first.sync(server)
        let earlier = try #require(deviceRecords.first)

        let again = try FakeDevice("A again", server: server, installID: keychain)
        await again.start()
        try await again.database.insertTestTab(url: url("after"), title: "After")
        await again.coordinator.pushOutbox(deviceNow: true)
        let id = CKRecord.ID(recordName: try #require(keychain.read()), zoneID: SyncZone.plain)
        #expect(id == earlier.recordID)
        let record = try #require(await again.coordinator.record(for: id))
        again.transport.removePending(saves: [id])
        // iCloud refuses the save: it holds the earlier install's record under the same name.
        let error = CKError(.serverRecordChanged, userInfo: [CKRecordChangedErrorServerRecordKey: earlier])
        await again.coordinator.sent(saved: [], failedSaves: [(record, error)], deleted: [], failedDeletes: [])

        // The save goes again, now on iCloud's change tag.
        #expect(again.transport.pendingSaves.contains(record.recordID))
        let snapshot = try await again.database.syncSnapshot(for: SyncEntity(.device, ""), recordName: record.recordID.recordName)
        #expect(snapshot.systemFields != nil)
        #expect(try await again.database.otherDevices().isEmpty)
    }

    @Test func aKeptIDReplacesTheOneAnEarlierBuildMadeHere() async throws {
        let first = try FakeDevice("A", server: server)
        await first.start()
        try await first.database.insertTestTab(url: url("page"), title: "Page")
        await first.sync(server)
        let made = try #require(deviceRecords.first?.recordID)

        // The Keychain holds another id (an install deleted before this one).
        let keychain = FakeInstallID()
        let kept = UUID().uuidString
        keychain.write(kept)
        let relaunched = try FakeDevice("A", server: server, installID: keychain, database: first.database)
        await relaunched.start()
        #expect(relaunched.transport.pendingDeletes == [made])
        await relaunched.send(to: server)
        #expect(deviceRecords.map(\.recordID.recordName) == [kept])
    }

    @Test func anUpdatedInstallKeepsItsRecordAndKeepsItsID() async throws {
        let first = try FakeDevice("A", server: server)
        await first.start()
        try await first.database.insertTestTab(url: url("page"), title: "Page")
        await first.sync(server)
        let made = try #require(deviceRecords.first?.recordID.recordName)

        let keychain = FakeInstallID()
        let updated = try FakeDevice("A", server: server, installID: keychain, database: first.database)
        await updated.start()
        #expect(updated.transport.pendingDeletes.isEmpty)
        #expect(keychain.read() == made)
    }

    @Test func entriesNothingRefreshesEndOnTheirOwn() async throws {
        let clock = FakeClock()
        let b = try FakeDevice("B", server: server, now: { clock.now })
        await b.start()
        func entry(_ name: String, age: TimeInterval, kept: Bool) -> CKRecord {
            let record = CKRecord(recordType: SyncRecordType.device, recordID: CKRecord.ID(recordName: UUID().uuidString, zoneID: SyncZone.plain))
            record["modifiedAt"] = clock.now.addingTimeInterval(-age) as NSDate
            record["kind"] = "phone"
            if kept { record[SyncRecordCodec.keptField] = 1 as NSNumber }
            record.encryptedValues["name"] = name
            record.encryptedValues["tabs"] = try? JSONEncoder().encode([DeviceTab(url: url(name), title: name, profileID: Profile.defaultID, lastActiveAt: clock.now)])
            return record
        }
        let day: TimeInterval = 24 * 3600
        let deletedInstall = entry("old build, deleted", age: 3 * day, kept: false)
        let oldBuild = entry("old build, in use", age: 1 * day, kept: false)
        let idle = entry("idle a week", age: 7 * day, kept: true)
        let gone = entry("gone", age: 15 * day, kept: true)
        await b.coordinator.fetched(modifications: [deletedInstall, oldBuild, idle, gone], deletions: [])
        await b.endFetch()

        // An old build's entry is hidden two days after its last send, any other after 14.
        #expect(Set(try await b.database.otherDevices(now: clock.now).map(\.name)) == ["old build, in use", "idle a week"])
        // Only an entry idle 14 days goes from iCloud, so no device lists it again. A hidden old
        // build's stays: it may be a live device that sends only when a tab changes.
        #expect(b.transport.pendingDeletes == [gone.recordID])

        clock.advance(1.5 * day)
        await b.endFetch()
        #expect(try await b.database.otherDevices(now: clock.now).map(\.name) == ["idle a week"])
        #expect(b.transport.pendingDeletes == [gone.recordID])

        // 14 days after its last send, the old build's entry goes from iCloud too.
        clock.advance(10 * day)
        await b.endFetch()
        #expect(Set(b.transport.pendingDeletes) == [gone.recordID, deletedInstall.recordID, idle.recordID])
        #expect(try await b.database.otherDevices(now: clock.now).isEmpty)
    }

    @Test func aHiddenOldBuildShowsAgainWhenItSends() async throws {
        let clock = FakeClock()
        let b = try FakeDevice("B", server: server, now: { clock.now })
        await b.start()
        let id = CKRecord.ID(recordName: UUID().uuidString, zoneID: SyncZone.plain)
        func send(age: TimeInterval) -> CKRecord {
            let record = CKRecord(recordType: SyncRecordType.device, recordID: id)
            record["modifiedAt"] = clock.now.addingTimeInterval(-age) as NSDate
            record["kind"] = "phone"
            record.encryptedValues["name"] = "old build"
            record.encryptedValues["tabs"] = try? JSONEncoder().encode([DeviceTab(url: url("old"), title: "Old", profileID: Profile.defaultID, lastActiveAt: clock.now)])
            return record
        }
        await b.coordinator.fetched(modifications: [send(age: 5 * 24 * 3600)], deletions: [])
        await b.endFetch()
        #expect(try await b.database.otherDevices(now: clock.now).isEmpty)
        #expect(b.transport.pendingDeletes.isEmpty)

        await b.coordinator.fetched(modifications: [send(age: 0)], deletions: [])
        await b.endFetch()
        #expect(try await b.database.otherDevices(now: clock.now).map(\.name) == ["old build"])
    }

    @Test func noEntryEndsAfterAFetchThatFailed() async throws {
        let clock = FakeClock()
        let b = try FakeDevice("B", server: server, now: { clock.now })
        await b.start()
        let record = CKRecord(recordType: SyncRecordType.device, recordID: CKRecord.ID(recordName: UUID().uuidString, zoneID: SyncZone.plain))
        record["modifiedAt"] = clock.now as NSDate
        record["kind"] = "phone"
        record[SyncRecordCodec.keptField] = 1 as NSNumber
        record.encryptedValues["name"] = "A"
        record.encryptedValues["tabs"] = try? JSONEncoder().encode([DeviceTab(url: url("a"), title: "A", profileID: Profile.defaultID, lastActiveAt: clock.now)])
        await b.coordinator.fetched(modifications: [record], deletions: [])
        await b.endFetch()

        // Fifteen days on, a fetch whose Plain zone failed: A may have sent since, so it stays.
        clock.advance(15 * 24 * 3600)
        await b.coordinator.willFetch()
        await b.endFetch(plainZoneFailed: true)
        #expect(b.transport.pendingDeletes.isEmpty)
        // A fetch that never reached the Plain zone ends nothing either.
        await b.coordinator.willFetch()
        await b.coordinator.didFetch()
        #expect(b.transport.pendingDeletes.isEmpty)
        // One that brought it whole does.
        await b.coordinator.willFetch()
        await b.endFetch()
        #expect(b.transport.pendingDeletes == [record.recordID])
    }

    @Test func aDeviceInUseRefreshesItsEntryDaily() async throws {
        let clock = FakeClock()
        let a = try FakeDevice("A", server: server, installID: FakeInstallID(), now: { clock.now })
        await a.start()
        try await a.database.insertTestTab(url: url("page"), title: "Page")
        await a.sync(server)
        let sent = try #require(deviceRecords.first?["modifiedAt"] as? Date)

        // Within a day and no tab changed: nothing goes.
        clock.advance(12 * 3600)
        await a.coordinator.willEnterBackground()
        #expect(a.transport.pendingSaves.isEmpty)

        clock.advance(13 * 3600)
        await a.coordinator.willEnterBackground()
        await a.transport.send(a.coordinator, to: server, as: a.name)
        let refreshed = try #require(deviceRecords.first?["modifiedAt"] as? Date)
        #expect(refreshed.timeIntervalSince(sent) >= 25 * 3600 - 1)
        #expect(deviceRecords.first?[SyncRecordCodec.keptField] as? NSNumber == 1)
    }

    @Test func entriesAnEarlierBuildStoredCountAsLegacy() async throws {
        let clock = FakeClock()
        let b = try FakeDevice("B", server: server, now: { clock.now })
        let tabs = try JSONEncoder().encode([DeviceTab(url: url("old"), title: "Old", profileID: Profile.defaultID, lastActiveAt: clock.now)])
        // Rows as a build before this one stored them: no note of which install keeps its record.
        try await b.database.writer.write { db in
            for (id, days) in [("fifteen-days", 15.0), ("three-days", 3.0), ("one-day", 1.0)] {
                try db.execute(
                    sql: "INSERT INTO syncDevice (id, name, kind, updatedAt, tabs) VALUES (?, 'iPhone', 'phone', ?, ?)",
                    arguments: [id, clock.now.addingTimeInterval(-days * 24 * 3600), tabs])
            }
        }
        #expect(try await b.database.otherDevices(now: clock.now).map(\.id) == ["one-day"])
        await b.start()
        await b.endFetch()
        #expect(b.transport.pendingDeletes.map(\.recordName) == ["fifteen-days"])
    }

    @Test func aLiveDeviceDeletedByAStaleViewSendsItsEntryAgain() async throws {
        let a = try FakeDevice("A", server: server, installID: FakeInstallID())
        await a.start()
        try await a.database.insertTestTab(url: url("page"), title: "Page")
        await a.sync(server)
        let id = try #require(deviceRecords.first?.recordID)

        // Another device, whose last fetch was long ago, deleted it.
        server.delete(id, from: "elsewhere")
        await a.fetch(from: server)
        await a.send(to: server)
        #expect(deviceRecords.map(\.recordID) == [id])
        #expect(deviceRecords.first?.encryptedValues["tabs"] != nil)
    }

    @Test func aFreshSendCancelsADeleteQueuedOnAStaleView() async throws {
        let clock = FakeClock()
        let a = try FakeDevice("A", server: server, installID: FakeInstallID(), now: { clock.now })
        let b = try FakeDevice("B", server: server, now: { clock.now })
        await a.start()
        await b.start()
        try await a.database.insertTestTab(url: url("page"), title: "Page")
        await a.sync(server)
        await b.fetch(from: server)
        await b.endFetch()
        let id = try #require(deviceRecords.first { $0.encryptedValues["name"] as? String == "A" }?.recordID)

        // Fifteen days on, B's view says A is gone and queues the delete; before it goes, A sends.
        clock.advance(15 * 24 * 3600)
        await b.endFetch()
        #expect(b.transport.pendingDeletes.contains(id))
        await a.coordinator.willEnterBackground()
        await a.send(to: server)
        await b.fetch(from: server)
        await b.endFetch()
        #expect(!b.transport.pendingDeletes.contains(id))
        #expect(try await b.database.otherDevices(now: clock.now).map(\.name) == ["A"])
    }

    @Test func modelNames() {
        #expect(DeviceModelName.name(forIdentifier: "iPhone18,1") == "iPhone 17 Pro")
        #expect(DeviceModelName.name(forIdentifier: "iPad16,2") == "iPad mini")
        #expect(DeviceModelName.name(forIdentifier: "iPhone99,9") == nil)
        #expect(DeviceModelName.current(fallback: "iPhone").isEmpty == false)
    }
}
