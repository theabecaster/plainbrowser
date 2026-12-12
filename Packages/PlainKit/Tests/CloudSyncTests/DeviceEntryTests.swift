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
        let id = CKRecord.ID(recordName: try #require(try keychain.read()), zoneID: SyncZone.plain)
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

        // The retry carries the server record's system fields and the reinstall's own tabs.
        let rebuilt = try #require(await again.coordinator.record(for: id))
        #expect(SyncRecordCodec.encodeSystemFields(rebuilt) == SyncRecordCodec.encodeSystemFields(earlier))
        #expect(rebuilt.recordID == earlier.recordID)
        #expect(rebuilt.recordChangeTag == earlier.recordChangeTag)
        guard case .device(let decoded) = SyncRecordCodec.decode(rebuilt) else {
            Issue.record("rebuilt record did not decode as a device")
            return
        }
        #expect(decoded.tabs.map(\.url) == [url("after")])
    }

    @Test func aKeptIDReplacesTheOneAnEarlierBuildMadeHere() async throws {
        let first = try FakeDevice("A", server: server)
        await first.start()
        try await first.database.insertTestTab(url: url("page"), title: "Page")
        await first.sync(server)
        let made = try #require(deviceRecords.first?.recordID)

        // The Keychain holds another id (an install deleted before this one).
        let keychain = FakeInstallID()
        let kept = UUID().uuidString.lowercased()
        try keychain.write(kept)
        let relaunched = try FakeDevice("A", server: server, installID: keychain, database: first.database)
        await relaunched.start()
        #expect(relaunched.transport.pendingDeletes == [made])
        await relaunched.send(to: server)
        #expect(deviceRecords.map(\.recordID.recordName) == [kept])
    }

    @Test func preFixRecordNames() {
        #expect(OtherDevice.isPreFixDeviceRecordName(UUID().uuidString))
        #expect(OtherDevice.isPreFixDeviceRecordName("not-a-uuid"))
        #expect(OtherDevice.isPreFixDeviceRecordName(""))
        #expect(!OtherDevice.isPreFixDeviceRecordName(UUID().uuidString.lowercased()))
    }

    @Test func anUpdatedInstallMovesItsEntryToAKeptNameOnce() async throws {
        let clock = FakeClock()
        let b = try FakeDevice("B", server: server, now: { clock.now })
        await b.start()

        // State left by a shipped pre-fix build: an uppercase device id in syncState and
        // syncRecord, and its uppercase Device record in iCloud, already fetched by B.
        let database = try AppDatabase.inMemory()
        let oldID = "A1B2C3D4-E5F6-4789-ABCD-EF0123456789"
        let oldRecordID = CKRecord.ID(recordName: oldID, zoneID: SyncZone.plain)
        try await database.insertTestTab(url: url("page"), title: "Page")
        try await database.startSyncTracking(account: "account-1", now: clock.now)
        try await database.setSyncState(AppDatabase.syncAccountsSeenKey, try JSONEncoder().encode(["account-1"]))
        try await database.setSyncState(SyncSchema.deviceIDKey, Data(oldID.utf8))
        let payload = try #require(try await database.syncPayload(for: SyncEntity(.device, ""), now: clock.now))
        let oldRecord = SyncRecordCodec.record(
            for: payload, id: oldRecordID, type: SyncRecordType.device, modifiedAt: clock.now, systemFields: nil,
            device: SyncDeviceInfo(name: "A", kind: .phone))
        server.save(oldRecord, from: "A")
        _ = try await database.syncRecordName(for: SyncEntity(.device, ""), creating: true, proposed: oldID)
        try await database.saveSyncSystemFields(
            SyncRecordCodec.encodeSystemFields(oldRecord), recordName: oldID, hash: payload.fingerprint, modifiedAt: clock.now)
        try await database.markSyncSent(SyncEntity(.device, ""), revision: nil)

        await b.fetch(from: server)
        await b.endFetch()
        #expect(try await b.database.otherDevices(now: clock.now).map(\.id) == [oldID])

        // Relaunch on the same database with a Keychain store: the uppercase record moves once to
        // a lowercase name, and the old uppercase name is never re-created.
        let keychain = FakeInstallID()
        let updated = try FakeDevice("A", server: server, installID: keychain, database: database, now: { clock.now })
        await updated.start()
        #expect(updated.transport.pendingDeletes == [oldRecordID])
        let keptID = try #require(try keychain.read())
        #expect(!OtherDevice.isPreFixDeviceRecordName(keptID))

        await updated.send(to: server)
        #expect(deviceRecords.count == 1)
        let savedName = try #require(deviceRecords.first?.recordID.recordName)
        #expect(savedName == keptID)
        #expect(!OtherDevice.isPreFixDeviceRecordName(savedName))

        for _ in 0..<2 {
            await updated.sync(server)
        }
        clock.advance(25 * 3600)
        await updated.coordinator.willEnterBackground()
        await updated.send(to: server)
        #expect(!deviceRecords.contains { $0.recordID.recordName == oldID })
        #expect(deviceRecords.map(\.recordID.recordName) == [keptID])

        await b.fetch(from: server)
        await b.endFetch()
        #expect(try await b.database.otherDevices(now: clock.now).map(\.id) == [keptID])
    }

    @Test func entriesNothingRefreshesEndOnTheirOwn() async throws {
        let clock = FakeClock()
        let b = try FakeDevice("B", server: server, now: { clock.now })
        await b.start()
        func entry(_ name: String, age: TimeInterval, kept: Bool) -> CKRecord {
            let recordName = kept ? UUID().uuidString.lowercased() : UUID().uuidString
            let record = CKRecord(recordType: SyncRecordType.device, recordID: CKRecord.ID(recordName: recordName, zoneID: SyncZone.plain))
            record["modifiedAt"] = clock.now.addingTimeInterval(-age) as NSDate
            record["kind"] = "phone"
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
        let record = CKRecord(
            recordType: SyncRecordType.device,
            recordID: CKRecord.ID(recordName: UUID().uuidString.lowercased(), zoneID: SyncZone.plain))
        record["modifiedAt"] = clock.now as NSDate
        record["kind"] = "phone"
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
        let savedName = try #require(deviceRecords.first?.recordID.recordName)
        #expect(!OtherDevice.isPreFixDeviceRecordName(savedName))
    }

    @Test func entriesAnEarlierBuildStoredCountAsLegacy() async throws {
        let clock = FakeClock()
        let b = try FakeDevice("B", server: server, now: { clock.now })
        let tabs = try JSONEncoder().encode([DeviceTab(url: url("old"), title: "Old", profileID: Profile.defaultID, lastActiveAt: clock.now)])
        // Rows as a build before this one stored them: pre-fix (non-lowercase-UUID) ids.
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

    @Test func anotherDevicesPreFixEntryHidesAfterTwoDaysAndGoesAfter14() async throws {
        let clock = FakeClock()
        let b = try FakeDevice("B", server: server, now: { clock.now })
        await b.start()
        let day: TimeInterval = 24 * 3600
        let record = CKRecord(
            recordType: SyncRecordType.device,
            recordID: CKRecord.ID(recordName: UUID().uuidString, zoneID: SyncZone.plain))
        record["modifiedAt"] = clock.now.addingTimeInterval(-day) as NSDate
        record["kind"] = "phone"
        record.encryptedValues["name"] = "Old Phone"
        record.encryptedValues["tabs"] = try JSONEncoder().encode([
            DeviceTab(url: url("old"), title: "Old", profileID: Profile.defaultID, lastActiveAt: clock.now),
        ])
        await b.coordinator.fetched(modifications: [record], deletions: [])
        await b.endFetch()
        #expect(try await b.database.otherDevices(now: clock.now).map(\.name) == ["Old Phone"])

        clock.advance(1.5 * day)
        await b.endFetch()
        #expect(try await b.database.otherDevices(now: clock.now).isEmpty)
        #expect(b.transport.pendingDeletes.isEmpty)

        clock.advance(12 * day)
        await b.endFetch()
        #expect(b.transport.pendingDeletes == [record.recordID])
    }

    @Test func aRestoredBackupOnAnotherPhoneTakesANewID() async throws {
        let keychainA = FakeInstallID()
        let a = try FakeDevice("A", server: server, installID: keychainA)
        await a.start()
        try await a.database.insertTestTab(url: url("a"), title: "A")
        await a.sync(server)
        let idA = try #require(try keychainA.read())
        #expect(deviceRecords.map(\.recordID.recordName) == [idA])

        // Backup of A restored onto another phone: same database, empty Keychain.
        let keychainB = FakeInstallID()
        let restored = try FakeDevice("B", server: server, installID: keychainB, database: a.database)
        await restored.start()
        let idB = try #require(try keychainB.read())
        #expect(idB != idA)
        #expect(!OtherDevice.isPreFixDeviceRecordName(idB))
        #expect(restored.transport.pendingDeletes.isEmpty)

        await restored.send(to: server)
        #expect(deviceRecords.count == 2)
        #expect(Set(deviceRecords.map(\.recordID.recordName)) == [idA, idB])
    }

    @Test func aRestoredBackupOnAPhoneWithItsOwnIDLeavesTheOriginalRecord() async throws {
        let keychainA = FakeInstallID()
        let a = try FakeDevice("A", server: server, installID: keychainA)
        await a.start()
        try await a.database.insertTestTab(url: url("a"), title: "A")
        await a.sync(server)
        let idA = try #require(try keychainA.read())
        #expect(deviceRecords.map(\.recordID.recordName) == [idA])

        // Backup of A restored onto another phone that already keeps its own Keychain id.
        let keychainB = FakeInstallID()
        let idB = UUID().uuidString.lowercased()
        try keychainB.write(idB)
        let restored = try FakeDevice("B", server: server, installID: keychainB, database: a.database)
        await restored.start()
        #expect(restored.transport.pendingDeletes.isEmpty)
        #expect(try await restored.database.syncDeviceID() == idB)
        #expect(try keychainB.read() == idB)

        await restored.send(to: server)
        #expect(Set(deviceRecords.map(\.recordID.recordName)) == [idA, idB])
    }

    @Test func aKeychainThatCannotBeReadStartsNothing() async throws {
        let keychain = FakeInstallID()
        keychain.failsRead = true
        let a = try FakeDevice("A", server: server, installID: keychain)
        let existingID = UUID().uuidString
        try await a.database.setSyncState(SyncSchema.deviceIDKey, Data(existingID.utf8))
        try await a.database.insertTestTab(url: url("a"), title: "A")
        await a.start()
        await a.sync(server)

        #expect(await a.coordinator.isRunning == false)
        #expect(deviceRecords.isEmpty)
        #expect(a.transport.pendingDeletes.isEmpty)
        let stored = try await a.database.syncState(SyncSchema.deviceIDKey).flatMap { String(data: $0, encoding: .utf8) }
        #expect(stored == existingID)
        #expect(try await a.database.syncState(SyncSchema.deviceIDBoundKey) == nil)
    }

    @Test func aDeviceRowThatCannotBeStoredKeepsTheFetchToRedo() async throws {
        let clock = FakeClock()
        let b = try FakeDevice("B", server: server, now: { clock.now })
        await b.start()
        let id = CKRecord.ID(recordName: UUID().uuidString.lowercased(), zoneID: SyncZone.plain)
        func deviceRecord(at date: Date) -> CKRecord {
            let record = CKRecord(recordType: SyncRecordType.device, recordID: id)
            record["modifiedAt"] = date as NSDate
            record["kind"] = "phone"
            record.encryptedValues["name"] = "A"
            record.encryptedValues["tabs"] = try? JSONEncoder().encode([
                DeviceTab(url: url("a"), title: "A", profileID: Profile.defaultID, lastActiveAt: date),
            ])
            return record
        }
        await b.coordinator.fetched(modifications: [deviceRecord(at: clock.now)], deletions: [])
        await b.endFetch()
        clock.advance(15 * 24 * 3600)

        // Force inserts into syncDevice to fail while leaving reads and deletes intact, so only
        // the !mustRefetch guard keeps expireOtherDevices from deleting the stale cached row.
        try await b.database.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_syncDevice_insert BEFORE INSERT ON syncDevice
                BEGIN SELECT RAISE(ABORT, 'disk error'); END
                """)
        }

        await b.coordinator.willFetch()
        await b.coordinator.fetched(modifications: [deviceRecord(at: clock.now)], deletions: [])
        await b.endFetch()
        #expect(await b.coordinator.mustRefetch)
        #expect(b.transport.pendingDeletes.isEmpty)
    }

    @Test func aFastLocalClockDeletesNothingEarly() async throws {
        let clock = FakeClock()
        let b = try FakeDevice("B", server: server, now: { clock.now })
        await b.start()
        let record = CKRecord(
            recordType: SyncRecordType.device,
            recordID: CKRecord.ID(recordName: UUID().uuidString.lowercased(), zoneID: SyncZone.plain))
        record["modifiedAt"] = clock.now as NSDate
        record["kind"] = "phone"
        record.encryptedValues["name"] = "A"
        record.encryptedValues["tabs"] = try JSONEncoder().encode([
            DeviceTab(url: url("a"), title: "A", profileID: Profile.defaultID, lastActiveAt: clock.now),
        ])
        await b.coordinator.fetched(modifications: [record], deletions: [])
        await b.coordinator.noteServerTime(clock.now)
        await b.endFetch()

        // Local clock jumps 20 days ahead without any new server time: nothing expires early.
        clock.advance(20 * 24 * 3600)
        await b.endFetch()
        #expect(b.transport.pendingDeletes.isEmpty)

        // Once the server clock catches up, the 20-day-old entry expires.
        await b.coordinator.noteServerTime(clock.now)
        await b.endFetch()
        #expect(b.transport.pendingDeletes == [record.recordID])
    }

    @Test func modelNames() {
        #expect(DeviceModelName.name(forIdentifier: "iPhone18,1") == "iPhone 17 Pro")
        #expect(DeviceModelName.name(forIdentifier: "iPad16,2") == "iPad mini")
        #expect(DeviceModelName.name(forIdentifier: "iPhone99,9") == nil)
        #expect(DeviceModelName.current(fallback: "iPhone").isEmpty == false)
    }
}
