import BrowserCore
import CloudKit
@testable import CloudSync
import Foundation
import PlainSQLite
@testable import Storage
import Synchronization
import Testing

/// "On Other Devices" lists only devices that exist: a reinstall takes over its earlier entry,
/// and an entry nothing refreshes hides on its own (owner, 2026-12-12: earlier installs on the
/// same phone stayed as separate devices for good).
@Suite struct DeviceEntryTests {
    private final class FailOnce: Sendable {
        private let armed = Mutex(true)
        var isArmed: Bool { armed.withLock { $0 } }
        func fire() -> Bool {
            armed.withLock { value in
                defer { value = false }
                return value
            }
        }
    }

    private final class Signal: Sendable {
        private struct State {
            var fired = false
            var nextID: UInt64 = 0
            var waiters: [UInt64: CheckedContinuation<Void, Never>] = [:]
        }
        private let state = Mutex(State())

        func fire() {
            let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
                guard !state.fired else { return [] }
                state.fired = true
                defer { state.waiters = [:] }
                return Array(state.waiters.values)
            }
            for waiter in waiters { waiter.resume() }
        }

        func wait() async {
            let id = state.withLock { state -> UInt64 in
                state.nextID &+= 1
                return state.nextID
            }
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let resumeNow = state.withLock { state -> Bool in
                        if state.fired || Task.isCancelled { return true }
                        state.waiters[id] = continuation
                        return false
                    }
                    if resumeNow { continuation.resume() }
                }
            } onCancel: {
                let waiter = state.withLock { $0.waiters.removeValue(forKey: id) }
                waiter?.resume()
            }
        }
    }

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
        #expect(OtherDevice.isPreFixDeviceRecordName("A1B2C3D4-E5F6-4789-ABCD-EF0123456789"))
        #expect(OtherDevice.isPreFixDeviceRecordName("not-a-uuid"))
        #expect(OtherDevice.isPreFixDeviceRecordName(""))
        #expect(!OtherDevice.isPreFixDeviceRecordName("a1b2c3d4-e5f6-4789-abcd-ef0123456789"))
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
        func entry(_ name: String, id: String, age: TimeInterval) -> CKRecord {
            let record = CKRecord(recordType: SyncRecordType.device, recordID: CKRecord.ID(recordName: id, zoneID: SyncZone.plain))
            record["modifiedAt"] = clock.now.addingTimeInterval(-age) as NSDate
            record["kind"] = "phone"
            record.encryptedValues["name"] = name
            record.encryptedValues["tabs"] = try? JSONEncoder().encode([DeviceTab(url: url(name), title: name, profileID: Profile.defaultID, lastActiveAt: clock.now)])
            return record
        }
        let day: TimeInterval = 24 * 3600
        let deletedInstall = entry("old build, deleted", id: "B1B2C3D4-E5F6-4789-ABCD-EF0123456789", age: 3 * day)
        let oldBuild = entry("old build, in use", id: "C1B2C3D4-E5F6-4789-ABCD-EF0123456789", age: 1 * day)
        let idle = entry("idle a week", id: UUID().uuidString.lowercased(), age: 7 * day)
        let gone = entry("gone", id: UUID().uuidString.lowercased(), age: 15 * day)
        await b.coordinator.noteServerTime(clock.now)
        await b.coordinator.fetched(modifications: [deletedInstall, oldBuild, idle, gone], deletions: [])
        await b.endFetch()

        // An old build's entry is hidden two days after its last send, any other after 14.
        #expect(Set(try await b.database.otherDevices(now: clock.now).map(\.name)) == ["old build, in use", "idle a week"])
        // No phone deletes another phone's record from iCloud; entries past 14 days are pruned locally.
        #expect(b.transport.pendingDeletes.isEmpty)
        let cachedAfterFirstFetch = try await b.database.writer.read {
            try Set(String.fetchAll($0, sql: "SELECT id FROM syncDevice"))
        }
        #expect(cachedAfterFirstFetch == [
            deletedInstall.recordID.recordName, oldBuild.recordID.recordName, idle.recordID.recordName,
        ])

        clock.advance(1.5 * day)
        await b.coordinator.noteServerTime(clock.now)
        await b.endFetch()
        #expect(try await b.database.otherDevices(now: clock.now).map(\.name) == ["idle a week"])
        #expect(b.transport.pendingDeletes.isEmpty)

        // Past 14 days, local rows are pruned while iCloud receives no deletes for other devices.
        clock.advance(10 * day)
        await b.coordinator.noteServerTime(clock.now)
        await b.endFetch()
        #expect(b.transport.pendingDeletes.isEmpty)
        #expect(try await b.database.otherDevices(now: clock.now).isEmpty)
        let cachedAfterThirdFetch = try await b.database.writer.read {
            try Set(String.fetchAll($0, sql: "SELECT id FROM syncDevice"))
        }
        #expect(cachedAfterThirdFetch == [oldBuild.recordID.recordName])
    }

    @Test func aHiddenOldBuildShowsAgainWhenItSends() async throws {
        let clock = FakeClock()
        let b = try FakeDevice("B", server: server, now: { clock.now })
        await b.start()
        let id = CKRecord.ID(recordName: "D1B2C3D4-E5F6-4789-ABCD-EF0123456789", zoneID: SyncZone.plain)
        func send(age: TimeInterval) -> CKRecord {
            let record = CKRecord(recordType: SyncRecordType.device, recordID: id)
            record["modifiedAt"] = clock.now.addingTimeInterval(-age) as NSDate
            record["kind"] = "phone"
            record.encryptedValues["name"] = "old build"
            record.encryptedValues["tabs"] = try? JSONEncoder().encode([DeviceTab(url: url("old"), title: "Old", profileID: Profile.defaultID, lastActiveAt: clock.now)])
            return record
        }
        await b.coordinator.noteServerTime(clock.now)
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
        await b.coordinator.noteServerTime(clock.now)
        await b.coordinator.fetched(modifications: [record], deletions: [])
        await b.endFetch()

        // Fifteen days on, a fetch whose Plain zone failed prunes nothing locally and deletes nothing in iCloud.
        clock.advance(15 * 24 * 3600)
        await b.coordinator.noteServerTime(clock.now)
        await b.coordinator.willFetch()
        await b.endFetch(plainZoneFailed: true)
        #expect(b.transport.pendingDeletes.isEmpty)
        #expect(try await b.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM syncDevice") } == 1)
        // A fetch that never reached the Plain zone prunes nothing either.
        await b.coordinator.willFetch()
        await b.coordinator.didFetch()
        #expect(b.transport.pendingDeletes.isEmpty)
        #expect(try await b.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM syncDevice") } == 1)
        // One that brought it whole prunes the local row without queuing any iCloud delete.
        await b.coordinator.willFetch()
        await b.endFetch()
        #expect(b.transport.pendingDeletes.isEmpty)
        #expect(try await b.database.otherDevices(now: clock.now).isEmpty)
        #expect(try await b.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM syncDevice") } == 0)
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
        await b.coordinator.noteServerTime(clock.now)
        await b.endFetch()
        #expect(b.transport.pendingDeletes.isEmpty)
        #expect(try await b.database.otherDevices(now: clock.now).map(\.id) == ["one-day"])
        let remaining = try await b.database.writer.read {
            try Set(String.fetchAll($0, sql: "SELECT id FROM syncDevice"))
        }
        #expect(remaining == ["one-day", "three-days"])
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

    @Test func anotherDevicesPreFixEntryHidesAfterTwoDays() async throws {
        let clock = FakeClock()
        let b = try FakeDevice("B", server: server, now: { clock.now })
        await b.start()
        let day: TimeInterval = 24 * 3600
        let record = CKRecord(
            recordType: SyncRecordType.device,
            recordID: CKRecord.ID(recordName: "E1B2C3D4-E5F6-4789-ABCD-EF0123456789", zoneID: SyncZone.plain))
        record["modifiedAt"] = clock.now.addingTimeInterval(-day) as NSDate
        record["kind"] = "phone"
        record.encryptedValues["name"] = "Old Phone"
        record.encryptedValues["tabs"] = try JSONEncoder().encode([
            DeviceTab(url: url("old"), title: "Old", profileID: Profile.defaultID, lastActiveAt: clock.now),
        ])
        await b.coordinator.noteServerTime(clock.now)
        await b.coordinator.fetched(modifications: [record], deletions: [])
        await b.endFetch()
        #expect(try await b.database.otherDevices(now: clock.now).map(\.name) == ["Old Phone"])

        clock.advance(1.5 * day)
        await b.coordinator.noteServerTime(clock.now)
        await b.endFetch()
        #expect(try await b.database.otherDevices(now: clock.now).isEmpty)
        #expect(b.transport.pendingDeletes.isEmpty)
        #expect(try await b.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM syncDevice") } == 1)

        clock.advance(12 * day)
        await b.coordinator.noteServerTime(clock.now)
        await b.endFetch()
        #expect(try await b.database.otherDevices(now: clock.now).isEmpty)
        #expect(b.transport.pendingDeletes.isEmpty)
        #expect(try await b.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM syncDevice") } == 0)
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
        let existingID = "F1B2C3D4-E5F6-4789-ABCD-EF0123456789"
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
        await b.coordinator.noteServerTime(clock.now)
        await b.coordinator.fetched(modifications: [deviceRecord(at: clock.now)], deletions: [])
        await b.endFetch()
        clock.advance(15 * 24 * 3600)
        await b.coordinator.noteServerTime(clock.now)

        // Force inserts into syncDevice to fail while leaving reads and deletes intact, so only
        // the !mustRefetch guard keeps pruneOtherDevices from deleting the stale cached row.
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
        #expect(try await b.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM syncDevice") } == 1)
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

        // Local clock jumps 20 days ahead without any new server time: nothing hides or prunes early.
        clock.advance(20 * 24 * 3600)
        await b.endFetch()
        #expect(b.transport.pendingDeletes.isEmpty)
        #expect(try await b.database.otherDevices(now: clock.now).map(\.name) == ["A"])
        #expect(try await b.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM syncDevice") } == 1)

        // Once the server clock catches up, the 20-day-old entry hides and prunes locally, with no iCloud delete.
        await b.coordinator.noteServerTime(clock.now)
        await b.endFetch()
        #expect(b.transport.pendingDeletes.isEmpty)
        #expect(try await b.database.otherDevices(now: clock.now).isEmpty)
        #expect(try await b.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM syncDevice") } == 0)
    }

    @Test func anUpgradeThatFetchesItsOldRecordBeforeDeletingItNeverListsIt() async throws {
        let clock = FakeClock()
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

        // Relaunch with an unseen fetch view so the uppercase record arrives before its delete goes.
        let keychain = FakeInstallID()
        let updated = try FakeDevice("A", server: server, installID: keychain, database: database, fetchesAll: true, now: { clock.now })
        await updated.start()
        let keptID = try #require(try keychain.read())
        #expect(!OtherDevice.isPreFixDeviceRecordName(keptID))

        await updated.fetch(from: server)
        await updated.endFetch()
        #expect(try await updated.database.otherDevices(now: clock.now).isEmpty)
        #expect(updated.transport.pendingDeletes.contains(oldRecordID))

        await updated.send(to: server)
        #expect(deviceRecords.map(\.recordID.recordName) == [keptID])
        #expect(updated.transport.pendingDeletes.isEmpty)
    }

    @Test func noPhoneEverDeletesAnotherPhonesRecord() async throws {
        let clock = FakeClock()
        let b = try FakeDevice("B", server: server, now: { clock.now })
        await b.start()
        let day: TimeInterval = 24 * 3600
        func entry(_ name: String, id: String, age: TimeInterval) throws -> CKRecord {
            let record = CKRecord(recordType: SyncRecordType.device, recordID: CKRecord.ID(recordName: id, zoneID: SyncZone.plain))
            record["modifiedAt"] = clock.now.addingTimeInterval(-age) as NSDate
            record["kind"] = "phone"
            record.encryptedValues["name"] = name
            record.encryptedValues["tabs"] = try JSONEncoder().encode([
                DeviceTab(url: url(name), title: name, profileID: Profile.defaultID, lastActiveAt: clock.now),
            ])
            return record
        }
        let kept = try entry("Kept", id: UUID().uuidString.lowercased(), age: 30 * day)
        let preFix = try entry("PreFix", id: "A1B2C3D4-E5F6-4789-ABCD-EF0123456789", age: 30 * day)
        await b.coordinator.noteServerTime(clock.now)
        await b.coordinator.fetched(modifications: [kept, preFix], deletions: [])
        for _ in 0..<3 {
            await b.coordinator.willFetch()
            await b.endFetch()
            clock.advance(5 * day)
            await b.coordinator.noteServerTime(clock.now)
        }

        #expect(b.transport.pendingDeletes.isEmpty)
        #expect(try await b.database.otherDevices(now: clock.now).isEmpty)
        #expect(try await b.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM syncDevice") } == 0)
    }

    @Test func aFastClockWithNoServerTimeHidesNothingItCannotProveOldAndDeletesNothingNotItsOwn() async throws {
        let clock = FakeClock()
        let realNow = clock.now
        clock.advance(20 * 24 * 3600)
        let b = try FakeDevice("B", server: server, now: { clock.now })
        await b.start()
        func entry(_ name: String, id: String) throws -> CKRecord {
            let record = CKRecord(recordType: SyncRecordType.device, recordID: CKRecord.ID(recordName: id, zoneID: SyncZone.plain))
            record["modifiedAt"] = realNow as NSDate
            record["kind"] = "phone"
            record.encryptedValues["name"] = name
            record.encryptedValues["tabs"] = try JSONEncoder().encode([
                DeviceTab(url: url(name), title: name, profileID: Profile.defaultID, lastActiveAt: realNow),
            ])
            return record
        }
        let kept = try entry("Kept", id: UUID().uuidString.lowercased())
        let preFix = try entry("PreFix", id: "A1B2C3D4-E5F6-4789-ABCD-EF0123456789")
        await b.coordinator.willFetch()
        await b.coordinator.fetched(modifications: [kept, preFix], deletions: [])
        await b.endFetch()

        #expect(b.transport.pendingDeletes.isEmpty)
        #expect(Set(try await b.database.otherDevices(now: clock.now).map(\.name)) == ["Kept", "PreFix"])
        #expect(try await b.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM syncDevice") } == 2)
    }

    @Test func ownRecordDeletedElsewhereIsSentAgainEvenIfForgettingFailsOnce() async throws {
        let a = try FakeDevice("A", server: server, installID: FakeInstallID())
        await a.start()
        try await a.database.insertTestTab(url: url("page"), title: "Page")
        await a.sync(server)
        let id = try #require(deviceRecords.first?.recordID)

        let failOnce = FailOnce()
        try await a.database.writer.write { db in
            db.add(function: DatabaseFunction("fail_syncRecord_delete_once", argumentCount: 0, pure: false) { _ in
                failOnce.fire()
            })
            try db.execute(sql: """
                CREATE TRIGGER fail_syncRecord_delete BEFORE DELETE ON syncRecord
                WHEN fail_syncRecord_delete_once()
                BEGIN SELECT RAISE(ABORT, 'disk error'); END
                """)
        }

        server.delete(id, from: "elsewhere")
        await a.fetch(from: server)
        await a.send(to: server)

        #expect(!failOnce.isArmed)
        #expect(await a.coordinator.mustRefetch == false)
        #expect(deviceRecords.map(\.recordID) == [id])
        #expect(deviceRecords.first?.encryptedValues["tabs"] != nil)
    }

    @Test func twoStartsAtOnceSettleOnOneID() async throws {
        let keychain = FakeInstallID()
        let device = try FakeDevice("A", server: server, installID: keychain)
        await device.coordinator.attach(device.transport)
        async let a: Void = device.coordinator.start(account: "account-1")
        async let b: Void = device.coordinator.start(account: "account-1")
        _ = await (a, b)

        #expect(keychain.reads == 1)
        let kept = try #require(try keychain.read())
        #expect(try await device.database.syncDeviceID() == kept)
        #expect(try await device.database.syncState(SyncSchema.deviceIDBoundKey) != nil)
        #expect(keychain.writes == [kept])

        await device.send(to: server)
        #expect(deviceRecords.map(\.recordID.recordName) == [kept])
    }

    @Test(.timeLimit(.minutes(1))) func aRetryAfterSignOutWritesNothing() async throws {
        let clock = FakeClock()
        let b = try FakeDevice("B", server: server, now: { clock.now })
        await b.start(account: "account-1")
        let id = CKRecord.ID(recordName: UUID().uuidString.lowercased(), zoneID: SyncZone.plain)
        let record = CKRecord(recordType: SyncRecordType.device, recordID: id)
        record["modifiedAt"] = clock.now as NSDate
        record["kind"] = "phone"
        record.encryptedValues["name"] = "A"
        record.encryptedValues["tabs"] = try JSONEncoder().encode([
            DeviceTab(url: url("a"), title: "A", profileID: Profile.defaultID, lastActiveAt: clock.now),
        ])

        try await b.database.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_syncDevice_insert BEFORE INSERT ON syncDevice
                BEGIN SELECT RAISE(ABORT, 'disk error'); END
                """)
        }

        let enteredRetry = Signal()
        let allowRetry = Signal()
        defer { allowRetry.fire() }
        await b.coordinator.setRetryWait {
            enteredRetry.fire()
            await allowRetry.wait()
        }

        let coordinator = b.coordinator
        let task = Task {
            await coordinator.fetched(modifications: [record], deletions: [])
        }
        await enteredRetry.wait()
        await b.coordinator.stop()
        try await b.database.writer.write { db in
            try db.execute(sql: "DROP TRIGGER fail_syncDevice_insert")
        }
        allowRetry.fire()
        await task.value

        let rows = try await b.database.writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM syncDevice WHERE id = ?", arguments: [id.recordName])
        }
        #expect(rows == 0)
        #expect(await b.coordinator.mustRefetch == false)
    }

    @Test func aFetchBeforeStartFinishesIsStillStored() async throws {
        let clock = FakeClock()
        let b = try FakeDevice("B", server: server, now: { clock.now })
        let id = CKRecord.ID(recordName: UUID().uuidString.lowercased(), zoneID: SyncZone.plain)
        let record = CKRecord(recordType: SyncRecordType.device, recordID: id)
        record["modifiedAt"] = clock.now as NSDate
        record["kind"] = "phone"
        record.encryptedValues["name"] = "A"
        record.encryptedValues["tabs"] = try JSONEncoder().encode([
            DeviceTab(url: url("a"), title: "A", profileID: Profile.defaultID, lastActiveAt: clock.now),
        ])

        await b.coordinator.fetched(modifications: [record], deletions: [])

        let rows = try await b.database.writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM syncDevice WHERE id = ?", arguments: [id.recordName])
        }
        #expect(rows == 1)
        #expect(try await b.database.otherDevices(now: clock.now).map(\.name) == ["A"])
    }

    @Test func pruningWaitsForConfirmedServerTime() async throws {
        let clock = FakeClock()
        let realNow = clock.now
        let day: TimeInterval = 24 * 3600
        clock.advance(20 * day)
        let b = try FakeDevice("B", server: server, now: { clock.now })
        await b.start()

        let id = CKRecord.ID(recordName: UUID().uuidString.lowercased(), zoneID: SyncZone.plain)
        let modifiedAt = realNow.addingTimeInterval(-13 * day)
        let record = CKRecord(recordType: SyncRecordType.device, recordID: id)
        record["modifiedAt"] = modifiedAt as NSDate
        record["kind"] = "phone"
        record.encryptedValues["name"] = "A"
        record.encryptedValues["tabs"] = try JSONEncoder().encode([
            DeviceTab(url: url("a"), title: "A", profileID: Profile.defaultID, lastActiveAt: modifiedAt),
        ])

        await b.coordinator.willFetch()
        await b.coordinator.fetched(modifications: [record], deletions: [])
        await b.endFetch()
        #expect(try await b.database.writer.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM syncDevice WHERE id = ?", arguments: [id.recordName])
        } == 1)

        await b.coordinator.noteServerTime(realNow)
        await b.endFetch()
        #expect(try await b.database.writer.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM syncDevice WHERE id = ?", arguments: [id.recordName])
        } == 1)

        await b.coordinator.noteServerTime(realNow.addingTimeInterval(2 * day))
        await b.endFetch()
        #expect(try await b.database.writer.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM syncDevice WHERE id = ?", arguments: [id.recordName])
        } == 0)
        #expect(b.transport.pendingDeletes.isEmpty)
    }

    @Test func aClockSetBackStillRefreshesDaily() async throws {
        let clock = FakeClock()
        let realTime = clock.now
        let a = try FakeDevice("A", server: server, installID: FakeInstallID(), now: { clock.now })
        await a.start()
        try await a.database.insertTestTab(url: url("page"), title: "Page")

        clock.advance(20 * 24 * 3600)
        await a.sync(server)
        let id = try #require(deviceRecords.first?.recordID)
        #expect(a.transport.pendingSaves.isEmpty)

        clock.set(realTime)
        clock.advance(25 * 3600)
        await a.coordinator.willEnterBackground()
        #expect(a.transport.pendingSaves.contains(id))
    }

    @Test func aConflictWhoseServerFieldsCannotBeStoredIsNotRetriedAtOnce() async throws {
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
        let record = try #require(await again.coordinator.record(for: id))
        again.transport.removePending(saves: [id])

        try await again.database.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_syncRecord_update BEFORE UPDATE ON syncRecord
                BEGIN SELECT RAISE(ABORT, 'disk error'); END
                """)
        }

        let error = CKError(.serverRecordChanged, userInfo: [CKRecordChangedErrorServerRecordKey: earlier])
        await again.coordinator.sent(saved: [], failedSaves: [(record, error)], deleted: [], failedDeletes: [])

        #expect(!again.transport.pendingSaves.contains(record.recordID))
        #expect(try await again.database.pendingSyncChange(SyncEntity(.device, "")) != nil)
    }

    @Test func ownRecordFetchedBeforeStartIsNeverListed() async throws {
        let clock = FakeClock()
        let keychain = FakeInstallID()
        let b = try FakeDevice("B", server: server, installID: keychain, now: { clock.now })
        await b.start()
        let id = try #require(try keychain.read())
        await b.coordinator.stop()

        let again = try FakeDevice("B again", server: server, installID: keychain, fetchesAll: true, now: { clock.now })
        let record = CKRecord(
            recordType: SyncRecordType.device,
            recordID: CKRecord.ID(recordName: id, zoneID: SyncZone.plain))
        record["modifiedAt"] = clock.now as NSDate
        record["kind"] = "phone"
        record.encryptedValues["name"] = "B"
        record.encryptedValues["tabs"] = try JSONEncoder().encode([
            DeviceTab(url: url("b"), title: "B", profileID: Profile.defaultID, lastActiveAt: clock.now),
        ])

        await again.coordinator.fetched(modifications: [record], deletions: [])
        await again.start()

        let devices = try await again.database.otherDevices(now: clock.now)
        #expect(!devices.contains { $0.id == id })
        let rows = try await again.database.writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM syncDevice WHERE id = ?", arguments: [id])
        }
        #expect(rows == 0)
    }

    @Test(.timeLimit(.minutes(1))) func aRetriedFetchOfThisPhonesOwnRecordIsNeverListed() async throws {
        let clock = FakeClock()
        let keychain = FakeInstallID()
        let b = try FakeDevice("B", server: server, installID: keychain, now: { clock.now })
        await b.start()
        let id = try #require(try keychain.read())
        await b.coordinator.stop()

        let again = try FakeDevice("B again", server: server, installID: keychain, fetchesAll: true, now: { clock.now })
        let record = CKRecord(
            recordType: SyncRecordType.device,
            recordID: CKRecord.ID(recordName: id, zoneID: SyncZone.plain))
        record["modifiedAt"] = clock.now as NSDate
        record["kind"] = "phone"
        record.encryptedValues["name"] = "B"
        record.encryptedValues["tabs"] = try JSONEncoder().encode([
            DeviceTab(url: url("b"), title: "B", profileID: Profile.defaultID, lastActiveAt: clock.now),
        ])

        try await again.database.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_syncDevice_insert BEFORE INSERT ON syncDevice
                BEGIN SELECT RAISE(ABORT, 'disk error'); END
                """)
        }

        let enteredRetry = Signal()
        let allowRetry = Signal()
        defer { allowRetry.fire() }
        await again.coordinator.setRetryWait {
            enteredRetry.fire()
            await allowRetry.wait()
        }

        let coordinator = again.coordinator
        let task = Task {
            await coordinator.fetched(modifications: [record], deletions: [])
        }
        await enteredRetry.wait()
        await again.start()
        try await again.database.writer.write { db in
            try db.execute(sql: "DROP TRIGGER fail_syncDevice_insert")
        }
        allowRetry.fire()
        await task.value

        #expect(await again.coordinator.isRunning)
        let rows = try await again.database.writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM syncDevice WHERE id = ?", arguments: [id])
        }
        #expect(rows == 0)
        #expect(try await again.database.otherDevices(now: clock.now).isEmpty)
        #expect(await again.coordinator.mustRefetch == false)
    }

    @Test func ownRecordDeletedBeforeStartIsSentAgain() async throws {
        let clock = FakeClock()
        let keychain = FakeInstallID()
        let b = try FakeDevice("B", server: server, installID: keychain, now: { clock.now })
        await b.start()
        try await b.database.insertTestTab(url: url("page"), title: "Page")
        await b.sync(server)
        let id = try #require(deviceRecords.first?.recordID)
        server.delete(id, from: "elsewhere")
        #expect(deviceRecords.isEmpty)

        let relaunched = try FakeDevice("B", server: server, installID: keychain, database: b.database, now: { clock.now })
        await relaunched.coordinator.fetched(modifications: [], deletions: [(id, SyncRecordType.device)])
        await relaunched.start()
        await relaunched.transport.send(relaunched.coordinator, to: server, as: relaunched.name)

        #expect(deviceRecords.map(\.recordID) == [id])
        #expect(deviceRecords.first?.encryptedValues["tabs"] != nil)
    }

    @Test func anOwnRecordDeletionFetchedBeforeStartSurvivesARelaunch() async throws {
        let clock = FakeClock()
        let keychain = FakeInstallID()
        let b = try FakeDevice("B", server: server, installID: keychain, now: { clock.now })
        await b.start()
        try await b.database.insertTestTab(url: url("page"), title: "Page")
        await b.sync(server)
        let id = try #require(deviceRecords.first?.recordID)
        server.delete(id, from: "elsewhere")
        #expect(deviceRecords.isEmpty)

        do {
            let unstarted = try FakeDevice("B", server: server, installID: keychain, database: b.database, now: { clock.now })
            await unstarted.coordinator.fetched(modifications: [], deletions: [(id, SyncRecordType.device)])
        }

        #expect(try await b.database.syncEntity(forRecordName: id.recordName) == nil)
        #expect(try await b.database.pendingSyncChange(SyncEntity(.device, "")) != nil)

        let relaunched = try FakeDevice("B", server: server, installID: keychain, database: b.database, now: { clock.now })
        await relaunched.start()
        await relaunched.transport.send(relaunched.coordinator, to: server, as: relaunched.name)

        #expect(deviceRecords.map(\.recordID) == [id])
        #expect(deviceRecords.first?.encryptedValues["tabs"] != nil)
    }

    @Test func saveOtherDeviceNeverStoresOwnOrRetiredIDs() async throws {
        let database = try AppDatabase.inMemory()
        let retiredID = "A1B2C3D4-E5F6-4789-ABCD-EF0123456789"
        let otherID = UUID().uuidString.lowercased()
        try await database.setSyncState(SyncSchema.deviceIDKey, Data(retiredID.utf8))
        _ = try await database.syncRecordName(for: SyncEntity(.device, ""), creating: true, proposed: retiredID)
        let (ownID, replaced) = try await database.syncDeviceID(kept: nil)
        #expect(replaced == retiredID)
        #expect(try await database.retiredDeviceIDs() == [retiredID])

        let now = Date()
        let tab = DeviceTab(url: url("page"), title: "Page", profileID: Profile.defaultID, lastActiveAt: now)
        func device(_ id: String, name: String) -> OtherDevice {
            OtherDevice(id: id, name: name, kind: .phone, updatedAt: now, tabs: [tab])
        }

        try await database.saveOtherDevice(device(ownID, name: "Own"))
        try await database.saveOtherDevice(device(retiredID, name: "Retired"))
        try await database.saveOtherDevice(device(otherID, name: "Other"))

        let storedIDs = try await database.writer.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM syncDevice")
        }
        #expect(storedIDs == [otherID])
        #expect(try await database.otherDevices(now: now).map(\.id) == [otherID])
    }

    @Test func aFutureDatedCachedRowIsPrunedOnceServerTimeIsKnown() async throws {
        let clock = FakeClock()
        let b = try FakeDevice("B", server: server, now: { clock.now })
        await b.start()
        let id = "A1B2C3D4-E5F6-4789-ABCD-EF0123456789"
        let tabs = try JSONEncoder().encode([
            DeviceTab(url: url("future"), title: "Future", profileID: Profile.defaultID, lastActiveAt: clock.now),
        ])
        try await b.database.writer.write { db in
            try db.execute(
                sql: "INSERT INTO syncDevice (id, name, kind, updatedAt, tabs) VALUES (?, 'iPhone', 'phone', ?, ?)",
                arguments: [id, clock.now.addingTimeInterval(30 * 24 * 3600), tabs])
        }

        await b.coordinator.noteServerTime(clock.now)
        await b.coordinator.willFetch()
        await b.endFetch()

        let rows = try await b.database.writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM syncDevice WHERE id = ?", arguments: [id])
        }
        #expect(rows == 0)
        #expect(try await b.database.otherDevices(now: clock.now).isEmpty)
        #expect(b.transport.pendingDeletes.isEmpty)
    }

    @Test func aLiveDeviceNewerThanThisPhonesLastSaveIsKept() async throws {
        let clock = FakeClock()
        let day: TimeInterval = 24 * 3600
        let b = try FakeDevice("B", server: server, now: { clock.now })
        await b.start()
        await b.coordinator.noteServerTime(clock.now)

        clock.advance(7 * day)
        let id = CKRecord.ID(recordName: UUID().uuidString.lowercased(), zoneID: SyncZone.plain)
        let modifiedAt = clock.now.addingTimeInterval(-day)
        let record = CKRecord(recordType: SyncRecordType.device, recordID: id)
        record["modifiedAt"] = modifiedAt as NSDate
        record["kind"] = "phone"
        record.encryptedValues["name"] = "A"
        record.encryptedValues["tabs"] = try JSONEncoder().encode([
            DeviceTab(url: url("a"), title: "A", profileID: Profile.defaultID, lastActiveAt: modifiedAt),
        ])

        await b.coordinator.willFetch()
        await b.coordinator.fetched(modifications: [record], deletions: [])
        await b.endFetch()

        let rows = try await b.database.writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM syncDevice WHERE id = ?", arguments: [id.recordName])
        }
        #expect(rows == 1)
        #expect(try await b.database.otherDevices(now: clock.now).map(\.name) == ["A"])
    }

    @Test func anotherAccountsDevicesNeverShow() async throws {
        let clock = FakeClock()
        let b = try FakeDevice("B", server: server, now: { clock.now })
        await b.start(account: "account-1")

        let otherID = UUID().uuidString.lowercased()
        let record = CKRecord(
            recordType: SyncRecordType.device,
            recordID: CKRecord.ID(recordName: otherID, zoneID: SyncZone.plain))
        record["modifiedAt"] = clock.now as NSDate
        record["kind"] = "phone"
        record.encryptedValues["name"] = "A"
        record.encryptedValues["tabs"] = try JSONEncoder().encode([
            DeviceTab(url: url("a"), title: "A", profileID: Profile.defaultID, lastActiveAt: clock.now),
        ])
        await b.coordinator.fetched(modifications: [record], deletions: [])
        #expect(try await b.database.otherDevices(now: clock.now).map(\.id) == [otherID])

        // Signing out holds the list and empties cached rows; even if a row were present, the hold
        // keeps otherDevices empty until a start confirms the account.
        await b.coordinator.stop()
        #expect(try await b.database.otherDevices(now: clock.now).isEmpty)
        let tabs = try JSONEncoder().encode([
            DeviceTab(url: url("stale"), title: "Stale", profileID: Profile.defaultID, lastActiveAt: clock.now),
        ])
        try await b.database.writer.write { db in
            try db.execute(
                sql: "INSERT INTO syncDevice (id, name, kind, updatedAt, tabs) VALUES (?, 'Stale', 'phone', ?, ?)",
                arguments: [otherID, clock.now, tabs])
        }
        #expect(try await b.database.otherDevices(now: clock.now).isEmpty)

        // Starting for another account deletes cached rows before releasing the hold.
        await b.start(account: "account-2")
        #expect(try await b.database.otherDevices(now: clock.now).isEmpty)
        let afterSwitch = try await b.database.writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM syncDevice")
        }
        #expect(afterSwitch == 0)

        // Relaunch on a database whose stored account is "account-1" with cached rows on disk:
        // holding as the app does when the database opens hides them before start, and starting as "account-2"
        // removes them before releasing the hold.
        let c = try FakeDevice("C", server: server, now: { clock.now })
        await c.start(account: "account-1")
        await c.coordinator.fetched(modifications: [record], deletions: [])
        #expect(try await c.database.otherDevices(now: clock.now).map(\.id) == [otherID])

        let relaunched = try FakeDevice("C relaunched", server: server, database: c.database, now: { clock.now })
        CloudKitSync.holdCachedDevices(in: c.database)
        #expect(try await c.database.otherDevices(now: clock.now).isEmpty)
        await relaunched.start(account: "account-2")
        #expect(try await c.database.otherDevices(now: clock.now).isEmpty)
        let afterRelaunch = try await c.database.writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM syncDevice")
        }
        #expect(afterRelaunch == 0)

        // Once the hold is released for the new account, its own fetched devices list normally.
        let secondID = UUID().uuidString.lowercased()
        let secondRecord = CKRecord(
            recordType: SyncRecordType.device,
            recordID: CKRecord.ID(recordName: secondID, zoneID: SyncZone.plain))
        secondRecord["modifiedAt"] = clock.now as NSDate
        secondRecord["kind"] = "phone"
        secondRecord.encryptedValues["name"] = "Account2Phone"
        secondRecord.encryptedValues["tabs"] = tabs
        await relaunched.coordinator.fetched(modifications: [secondRecord], deletions: [])
        #expect(try await c.database.otherDevices(now: clock.now).map(\.id) == [secondID])
    }

    @Test func theFirstListingSkipsThisPhonesKeptID() async throws {
        let now = Date()
        let database = try AppDatabase.inMemory()
        let keptID = UUID().uuidString.lowercased()
        let retiredID = "A1B2C3D4-E5F6-4789-ABCD-EF0123456789"
        let otherID = UUID().uuidString.lowercased()
        let tabs = try JSONEncoder().encode([
            DeviceTab(url: url("page"), title: "Page", profileID: Profile.defaultID, lastActiveAt: now),
        ])
        try await database.writer.write { db in
            for (id, name) in [(keptID, "This Phone"), (retiredID, "Old Build"), (otherID, "Other Phone")] {
                try db.execute(
                    sql: "INSERT INTO syncDevice (id, name, kind, updatedAt, tabs) VALUES (?, ?, 'phone', ?, ?)",
                    arguments: [id, name, now, tabs])
            }
        }
        try await database.setSyncState(SyncSchema.retiredDeviceIDsKey, try JSONEncoder().encode([retiredID]))
        #expect(try await database.syncState(SyncSchema.deviceIDKey) == nil)

        database.setInstallIDProvider { keptID }

        let devices = try await database.otherDevices(now: now)
        #expect(devices.map(\.id) == [otherID])
    }

    @Test func aPurgeIsNotUndoneByTheDailyRefresh() async throws {
        let clock = FakeClock()
        let keychain = FakeInstallID()
        let b = try FakeDevice("B", server: server, installID: keychain, now: { clock.now })
        await b.start()
        try await b.database.insertTestTab(url: url("before"), title: "Before")
        await b.sync(server)
        let id = try #require(deviceRecords.first?.recordID)

        // The user deletes Plain's iCloud data in Settings.
        server.deleteZone(SyncZone.plain, from: "elsewhere")
        await b.coordinator.purged()
        #expect(deviceRecords.isEmpty)

        // A day later, backgrounding does not republish the purged device record.
        clock.advance(FixedChoices.otherDeviceRefreshInterval + 3600)
        await b.coordinator.willEnterBackground()
        await b.transport.send(b.coordinator, to: server, as: b.name)
        #expect(deviceRecords.isEmpty)
        #expect(try await b.database.pendingSyncChange(SyncEntity(.device, "")) == nil)

        // Relaunch on the same database and start again: still no record for B.
        let relaunched = try FakeDevice("B", server: server, installID: keychain, database: b.database, now: { clock.now })
        await relaunched.start()
        await relaunched.transport.send(relaunched.coordinator, to: server, as: relaunched.name)
        #expect(deviceRecords.isEmpty)
        #expect(try await relaunched.database.pendingSyncChange(SyncEntity(.device, "")) == nil)

        // A real tab change sends B's record again and clears the purge marker.
        try await relaunched.database.insertTestTab(url: url("after"), title: "After")
        await relaunched.send(to: server)
        let sent = try #require(deviceRecords.first)
        #expect(sent.recordID == id)
        let sentAt = try #require(sent["modifiedAt"] as? Date)
        #expect(try await relaunched.database.syncState(AppDatabase.syncDevicePurgedKey) == nil)

        // A further day later, backgrounding refreshes normally.
        clock.advance(FixedChoices.otherDeviceRefreshInterval + 3600)
        await relaunched.coordinator.willEnterBackground()
        await relaunched.transport.send(relaunched.coordinator, to: server, as: relaunched.name)
        let refreshed = try #require(deviceRecords.first?["modifiedAt"] as? Date)
        #expect(refreshed.timeIntervalSince(sentAt) >= FixedChoices.otherDeviceRefreshInterval)
    }

    @Test func aPurgeBeforeStartStillStopsTheDailyRefresh() async throws {
        let clock = FakeClock()
        let keychain = FakeInstallID()
        let b = try FakeDevice("B", server: server, installID: keychain, now: { clock.now })
        await b.start()
        try await b.database.insertTestTab(url: url("before"), title: "Before")
        await b.sync(server)
        let id = try #require(deviceRecords.first?.recordID)
        let savesBefore = server.saveCount(for: id)
        #expect(savesBefore == 1)

        // The user deletes Plain's iCloud data and CKSyncEngine delivers `.purged` before start.
        server.deleteZone(SyncZone.plain, from: "elsewhere")
        let relaunched = try FakeDevice("B", server: server, installID: keychain, database: b.database, now: { clock.now })
        await relaunched.coordinator.purged()
        #expect(try await relaunched.database.syncState(AppDatabase.syncDevicePurgedKey) != nil)

        // Past a day later, starting and backgrounding do not queue or re-save B's record.
        clock.advance(FixedChoices.otherDeviceRefreshInterval + 3600)
        await relaunched.start()
        await relaunched.coordinator.willEnterBackground()
        await relaunched.transport.send(relaunched.coordinator, to: server, as: relaunched.name)
        #expect(try await relaunched.database.pendingSyncChange(SyncEntity(.device, "")) == nil)
        #expect(try await relaunched.database.syncOutbox().contains { $0.entity == SyncEntity(.device, "") } == false)
        #expect(server.saveCount(for: id) == savesBefore)
        #expect(deviceRecords.isEmpty)

        // A later launch with a fresh coordinator still sees the durable marker even though sentAt is set.
        let afterRelaunch = try FakeDevice("B", server: server, installID: keychain, database: b.database, now: { clock.now })
        await afterRelaunch.start()
        await afterRelaunch.coordinator.willEnterBackground()
        await afterRelaunch.transport.send(afterRelaunch.coordinator, to: server, as: afterRelaunch.name)
        #expect(try await afterRelaunch.database.pendingSyncChange(SyncEntity(.device, "")) == nil)
        #expect(server.saveCount(for: id) == savesBefore)
        #expect(deviceRecords.isEmpty)
    }

    @Test func anEarlyPurgeOnAnUpgradeSendsNoDeviceRecord() async throws {
        let clock = FakeClock()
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

        // The user deletes Plain's iCloud data and CKSyncEngine delivers `.purged` before start.
        server.deleteZone(SyncZone.plain, from: "elsewhere")
        let keychain = FakeInstallID()
        let updated = try FakeDevice("A", server: server, installID: keychain, database: database, now: { clock.now })
        await updated.coordinator.purged()
        #expect(try await updated.database.syncState(AppDatabase.syncDevicePurgedKey) != nil)

        await updated.start()
        let keptID = try #require(try keychain.read())
        let newRecordID = CKRecord.ID(recordName: keptID, zoneID: SyncZone.plain)
        #expect(!OtherDevice.isPreFixDeviceRecordName(keptID))
        #expect(updated.transport.pendingSaves.isEmpty)
        #expect(updated.transport.pendingDeletes == [oldRecordID])
        #expect(try await updated.database.pendingSyncChange(SyncEntity(.device, "")) == nil)

        await updated.send(to: server)
        clock.advance(FixedChoices.otherDeviceRefreshInterval + 3600)
        await updated.coordinator.willEnterBackground()
        await updated.transport.send(updated.coordinator, to: server, as: updated.name)
        #expect(server.saveCount(for: oldRecordID) == 1)
        #expect(server.saveCount(for: newRecordID) == 0)
        #expect(deviceRecords.isEmpty)

        // A real tab change sends the new lowercase device record and clears the purge marker.
        try await updated.database.insertTestTab(url: url("after"), title: "After")
        await updated.send(to: server)
        #expect(server.saveCount(for: newRecordID) == 1)
        #expect(deviceRecords.map(\.recordID) == [newRecordID])
        #expect(try await updated.database.syncState(AppDatabase.syncDevicePurgedKey) == nil)
    }

    @Test func aPurgeWhoseResetCannotBeStoredIsFetchedAgain() async throws {
        let clock = FakeClock()
        let keychain = FakeInstallID()
        let b = try FakeDevice("B", server: server, installID: keychain, now: { clock.now })
        let work = UUID()
        b.host.addProfile(work)
        let workDatabase = try #require(await b.host.database(for: work))
        await b.start()
        try await b.database.insertTestTab(url: url("before"), title: "Before")
        try await workDatabase.addFavorite(url: url("work-before"), title: "Work Before")
        await b.sync(server)
        let id = try #require(deviceRecords.first?.recordID)
        let savesBefore = server.saveCount(for: id)
        let workEntity = SyncEntity(.favorite, url("work-before").absoluteString)
        #expect(try await workDatabase.syncRecordName(for: workEntity, creating: false) != nil)

        // Queue a daily refresh before the purge arrives, holding the send.
        clock.advance(FixedChoices.otherDeviceRefreshInterval + 3600)
        await b.coordinator.willEnterBackground()
        #expect(b.transport.pendingSaves.contains(id))
        #expect(try await b.database.pendingSyncChange(SyncEntity(.device, "")) != nil)

        try await b.database.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_syncState_insert BEFORE INSERT ON syncState
                BEGIN SELECT RAISE(ABORT, 'disk error'); END
                """)
        }

        server.deleteZone(SyncZone.plain, from: "elsewhere")
        server.deleteZone(SyncZone.profile(work), from: "elsewhere")
        await b.coordinator.purged()

        #expect(await b.coordinator.mustRefetch)
        // Main's purge write failed, so it fell back to stopSyncTracking() and dropped the queued save.
        #expect(try await b.database.syncDeviceSentAt() == nil)
        #expect(try await b.database.syncState(AppDatabase.syncDevicePurgedKey) == nil)
        #expect(!b.transport.pendingSaves.contains(id))
        // The secondary profile database was still reset and excludes its pre-purge data.
        #expect(try await workDatabase.syncRecordName(for: workEntity, creating: false) == nil)
        #expect(try await workDatabase.syncOutbox().isEmpty)
        let workSnapshot = try await workDatabase.syncSnapshot(for: workEntity, recordName: nil, now: clock.now)
        if case .excluded = workSnapshot.value {} else {
            Issue.record("expected secondary profile item to be excluded after purge")
        }

        await b.transport.send(b.coordinator, to: server, as: b.name)
        clock.advance(FixedChoices.otherDeviceRefreshInterval + 3600)
        await b.coordinator.willEnterBackground()
        await b.transport.send(b.coordinator, to: server, as: b.name)
        #expect(try await b.database.pendingSyncChange(SyncEntity(.device, "")) == nil)
        #expect(b.transport.pendingSaves.isEmpty)
        #expect(server.saveCount(for: id) == savesBefore)
        #expect(deviceRecords.isEmpty)

        try await b.database.writer.write { db in
            try db.execute(sql: "DROP TRIGGER fail_syncState_insert")
        }
        await b.coordinator.purged()
        await b.coordinator.willEnterBackground()
        await b.transport.send(b.coordinator, to: server, as: b.name)
        #expect(try await b.database.syncState(AppDatabase.syncDevicePurgedKey) != nil)
        #expect(try await b.database.pendingSyncChange(SyncEntity(.device, "")) == nil)
        #expect(server.saveCount(for: id) == savesBefore)
        #expect(deviceRecords.isEmpty)
    }

    @Test func aPurgedUpgradeSaveNeverGoesAfterRelaunches() async throws {
        let clock = FakeClock()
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

        // Start on the pre-fix database with sending held, leaving the upgrade's device outbox entry unsent.
        let keychain = FakeInstallID()
        do {
            let upgraded = try FakeDevice("A", server: server, installID: keychain, database: database, now: { clock.now })
            await upgraded.start()
        }
        let keptID = try #require(try keychain.read())
        let newRecordID = CKRecord.ID(recordName: keptID, zoneID: SyncZone.plain)
        #expect(!OtherDevice.isPreFixDeviceRecordName(keptID))
        #expect(try await database.pendingSyncChange(SyncEntity(.device, "")) != nil)
        #expect(server.saveCount(for: newRecordID) == 0)

        // The user deletes Plain's iCloud data and a new coordinator gets `.purged` before start.
        server.deleteZone(SyncZone.plain, from: "elsewhere")
        do {
            let purged = try FakeDevice("A", server: server, installID: keychain, database: database, now: { clock.now })
            await purged.coordinator.purged()
        }
        #expect(try await database.syncState(AppDatabase.syncDevicePurgedKey) != nil)
        #expect(try await database.pendingSyncChange(SyncEntity(.device, "")) == nil)

        // Relaunch twice, starting and backgrounding each time: no device save reaches the server.
        var latest: FakeDevice?
        for _ in 0..<2 {
            clock.advance(FixedChoices.otherDeviceRefreshInterval + 3600)
            let relaunched = try FakeDevice("A", server: server, installID: keychain, database: database, now: { clock.now })
            await relaunched.start()
            await relaunched.coordinator.willEnterBackground()
            await relaunched.transport.send(relaunched.coordinator, to: server, as: relaunched.name)
            #expect(try await database.pendingSyncChange(SyncEntity(.device, "")) == nil)
            #expect(server.saveCount(for: newRecordID) == 0)
            #expect(deviceRecords.isEmpty)
            latest = relaunched
        }

        // After a tab change, the record is saved and the purge marker clears.
        let active = try #require(latest)
        try await database.insertTestTab(url: url("after"), title: "After")
        await active.send(to: server)
        #expect(server.saveCount(for: newRecordID) == 1)
        #expect(deviceRecords.map(\.recordID) == [newRecordID])
        #expect(try await database.syncState(AppDatabase.syncDevicePurgedKey) == nil)
    }

    @Test func aProfileMadeAfterAPurgeSyncsItsFavorites() async throws {
        let clock = FakeClock()
        let keychain = FakeInstallID()
        let a = try FakeDevice("A", server: server, installID: keychain, now: { clock.now })
        await a.start()
        try await a.database.insertTestTab(url: url("before"), title: "Before")
        await a.sync(server)

        // The user deletes Plain's iCloud data and CKSyncEngine delivers `.purged` before start.
        server.deleteZone(SyncZone.plain, from: "elsewhere")
        let relaunched = try FakeDevice("A", server: server, installID: keychain, database: a.database, now: { clock.now })
        await relaunched.coordinator.purged()
        await relaunched.start()

        // A new profile created after the early purge gets a favorite before its first push.
        let work = UUID()
        try await relaunched.database.insertTestProfile(id: work, name: "Work", position: 1)
        relaunched.host.addProfile(work)
        let workDatabase = try #require(await relaunched.host.database(for: work))
        try await workDatabase.addFavorite(url: url("work-fav"), title: "Work Fav")

        await relaunched.send(to: server)

        let workEntity = SyncEntity(.favorite, url("work-fav").absoluteString)
        let workSnapshot = try await workDatabase.syncSnapshot(for: workEntity, recordName: nil, now: clock.now)
        if case .value = workSnapshot.value {} else {
            Issue.record("expected new profile favorite not to be excluded after purge")
        }
        let favoriteRecord = try #require(server.records(ofType: SyncRecordType.favorite).first)
        #expect(favoriteRecord.recordID.zoneID == SyncZone.profile(work))
        #expect(favoriteRecord.encryptedValues["url"] as? String == url("work-fav").absoluteString)
        #expect(deviceRecords.isEmpty)
    }

    @Test func aSaveLeftInTheEngineBeforeAnEarlyPurgeNeverGoes() async throws {
        let clock = FakeClock()
        let keychain = FakeInstallID()
        let b = try FakeDevice("B", server: server, installID: keychain, now: { clock.now })
        await b.start()
        try await b.database.insertTestTab(url: url("before"), title: "Before")
        await b.sync(server)
        let id = try #require(deviceRecords.first?.recordID)

        // A device save is already pending in the engine before an early purge arrives.
        b.transport.addPending(saves: [id], deletes: [])
        #expect(b.transport.pendingSaves.contains(id))

        let relaunched = SyncCoordinator(
            main: b.database, host: b.host, device: SyncDeviceInfo(name: "B", kind: .phone),
            installID: keychain, now: { clock.now })
        await relaunched.attach(b.transport)
        server.deleteZone(SyncZone.plain, from: "elsewhere")
        await relaunched.purged()
        #expect(try await b.database.syncState(AppDatabase.syncDevicePurgedKey) != nil)
        #expect(b.transport.pendingSaves.contains(id))

        #expect(await relaunched.record(for: id) == nil)
        #expect(!b.transport.pendingSaves.contains(id))
        #expect(deviceRecords.isEmpty)

        // After a tab change, building the device record succeeds again.
        try await b.database.insertTestTab(url: url("after"), title: "After")
        #expect(try await b.database.pendingSyncChange(SyncEntity(.device, "")) != nil)
        let rebuilt = try #require(await relaunched.record(for: id))
        #expect(rebuilt.recordID == id)
    }

    @Test func anOwnRecordDeletionAfterAPurgeQueuesNothing() async throws {
        let clock = FakeClock()
        let keychain = FakeInstallID()
        let b = try FakeDevice("B", server: server, installID: keychain, now: { clock.now })
        await b.start()
        try await b.database.insertTestTab(url: url("before"), title: "Before")
        await b.sync(server)
        let id = try #require(deviceRecords.first?.recordID)
        let savesBefore = server.saveCount(for: id)

        // After a purge, a fetched deletion of this phone's own record queues no resend.
        server.deleteZone(SyncZone.plain, from: "elsewhere")
        await b.coordinator.purged()
        await b.coordinator.fetched(modifications: [], deletions: [(id, SyncRecordType.device)])
        await b.transport.send(b.coordinator, to: server, as: b.name)

        #expect(try await b.database.pendingSyncChange(SyncEntity(.device, "")) == nil)
        #expect(b.transport.pendingSaves.isEmpty)
        #expect(server.saveCount(for: id) == savesBefore)
        #expect(deviceRecords.isEmpty)

        // Before start on a relaunch, an own-record deletion still queues nothing.
        let relaunched = try FakeDevice("B", server: server, installID: keychain, database: b.database, now: { clock.now })
        await relaunched.coordinator.fetched(modifications: [], deletions: [(id, SyncRecordType.device)])
        await relaunched.start()
        await relaunched.transport.send(relaunched.coordinator, to: server, as: relaunched.name)

        #expect(try await b.database.pendingSyncChange(SyncEntity(.device, "")) == nil)
        #expect(relaunched.transport.pendingSaves.isEmpty)
        #expect(server.saveCount(for: id) == savesBefore)
        #expect(deviceRecords.isEmpty)

        // A tab change sends B's record again and clears the purge marker.
        try await b.database.insertTestTab(url: url("after"), title: "After")
        await relaunched.send(to: server)
        #expect(server.saveCount(for: id) == savesBefore + 1)
        #expect(deviceRecords.map(\.recordID) == [id])
        #expect(try await b.database.syncState(AppDatabase.syncDevicePurgedKey) == nil)
    }

    @Test func modelNames() {
        #expect(DeviceModelName.name(forIdentifier: "iPhone12,1") == "iPhone 11")
        #expect(DeviceModelName.name(forIdentifier: "iPhone18,1") == "iPhone 17 Pro")
        #expect(DeviceModelName.name(forIdentifier: "iPhone19,2") == "iPhone 18 Pro")
        #expect(DeviceModelName.name(forIdentifier: "iPad16,2") == "iPad mini")
        #expect(DeviceModelName.name(forIdentifier: "iPhone99,9") == nil)
        #expect(DeviceModelName.current(fallback: "iPhone").isEmpty == false)
    }
}
