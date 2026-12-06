import BrowserCore
import CloudKit
@testable import CloudSync
import Foundation
@testable import Storage
import Testing

/// When iCloud loses Plain's data (a zone deleted or missing, the encryption keys reset, a record
/// gone), the copy on this device is the user's only one: everything goes up again, and nothing
/// here is deleted for it. And the account check that starts and stops sync.
@Suite struct SyncRecoveryTests {
    let server = FakeServer()
    private let personal = SyncZone.profile(Profile.defaultID)

    private func url(_ path: String) -> URL { URL(string: "https://example.com/\(path)")! }

    private func favoriteURLs() -> Set<String> {
        Set(server.records(ofType: SyncRecordType.favorite).compactMap { $0.encryptedValues["url"] as? String })
    }

    // MARK: Zones

    @Test(arguments: [CKError.Code.zoneNotFound, .userDeletedZone])
    func aLostPersonalZoneIsSavedAgainWithEverythingInIt(code: CKError.Code) async throws {
        let a = try FakeDevice("A", server: server)
        try await a.database.addFavorite(url: url("one"), title: "One")
        try await a.database.addFavorite(url: url("two"), title: "Two")
        await a.start()
        await a.sync(server)
        #expect(favoriteURLs().count == 2)

        server.deleteZone(personal, from: "elsewhere")
        let one = try #require(try await a.database.favorite(for: url("one")))
        try await a.database.renameFavorite(id: one.id!, title: "Uno")
        await a.coordinator.pushOutbox(deviceNow: true)
        let failed = await a.transport.failSends(a.coordinator, with: code)
        #expect(failed.contains { $0.recordID.zoneID == personal })

        await a.send(to: server)
        #expect(server.zones.contains(personal))
        // Both favorites, not only the one that was being sent.
        #expect(favoriteURLs() == [url("one").absoluteString, url("two").absoluteString])
        #expect(try await a.database.favorites().map(\.title) == ["Uno", "Two"])
    }

    @Test func aMissingProfileZoneWaitsForTheFetchThenComesBackWithEverything() async throws {
        let a = try FakeDevice("A", server: server)
        let work = UUID()
        try await a.database.insertTestProfile(id: work, name: "Work", position: 1)
        a.host.addProfile(work)
        let workDatabase = try #require(await a.host.database(for: work))
        try await workDatabase.addFavorite(url: url("w1"), title: "W1")
        try await workDatabase.addFavorite(url: url("w2"), title: "W2")
        await a.start()
        await a.sync(server)
        let zone = SyncZone.profile(work)
        #expect(server.zones.contains(zone))

        server.deleteZone(zone, from: "elsewhere")
        let w1 = try #require(try await workDatabase.favorite(for: url("w1")))
        try await workDatabase.renameFavorite(id: w1.id!, title: "Renamed")
        await a.coordinator.pushOutbox(deviceNow: true)
        let failed = await a.transport.failSends(a.coordinator, with: .zoneNotFound)
        #expect(failed.contains { $0.recordID.zoneID == zone })

        // Deleted with its profile elsewhere, or lost: only the fetch tells. Nothing is decided
        // before it, and nothing here is deleted.
        #expect(a.transport.fetchRequests > 0)
        #expect(!a.transport.zoneSaves.contains(zone))
        #expect(try await workDatabase.favorites().count == 2)

        // The fetch brought no deletion of Work: it is still here, so its zone comes back.
        await a.coordinator.didFetch()
        #expect(a.transport.zoneSaves.contains(zone))
        await a.send(to: server)
        #expect(server.zones.contains(zone))
        #expect(favoriteURLs() == [url("w1").absoluteString, url("w2").absoluteString])
    }

    @Test func aDeletedProfileZoneComesBackOnlyForAProfileStillHere() async throws {
        let a = try FakeDevice("A", server: server)
        let kept = UUID()
        let gone = UUID()
        for (index, id) in [kept, gone].enumerated() {
            try await a.database.insertTestProfile(id: id, name: "P\(index)", position: index + 1)
            a.host.addProfile(id)
            let database = try #require(await a.host.database(for: id))
            try await database.addFavorite(url: url("p\(index)"), title: "P\(index)")
        }
        await a.start()
        await a.sync(server)

        // One fetch: both zones deleted in iCloud, and `gone`'s profile deleted on another device.
        for id in [kept, gone] {
            server.deleteZone(SyncZone.profile(id), from: "elsewhere")
            await a.coordinator.zoneDeleted(SyncZone.profile(id))
        }
        #expect(a.transport.zoneSaves.isEmpty, "nothing comes back before the fetch ends")
        _ = await a.host.deleteRemoteProfile(gone)
        await a.coordinator.didFetch()

        #expect(a.transport.zoneSaves == [SyncZone.profile(kept)])
        await a.send(to: server)
        #expect(server.zones.contains(SyncZone.profile(kept)))
        #expect(!server.zones.contains(SyncZone.profile(gone)))
        #expect(favoriteURLs() == [url("p0").absoluteString])
    }

    @Test func aDeletedPlainZoneIsSavedAgainAtOnce() async throws {
        let a = try FakeDevice("A", server: server)
        let work = UUID()
        try await a.database.insertTestProfile(id: work, name: "Work", position: 1)
        a.host.addProfile(work)
        await a.start()
        await a.sync(server)
        func profileNames() -> Set<String> { Set(server.records(ofType: SyncRecordType.profile).map(\.recordID.recordName)) }
        #expect(profileNames().contains(work.uuidString))

        server.deleteZone(SyncZone.plain, from: "elsewhere")
        await a.coordinator.zoneDeleted(SyncZone.plain)
        await a.send(to: server)
        #expect(server.zones.contains(SyncZone.plain))
        // The profile list lives there: it goes up again.
        #expect(profileNames().contains(work.uuidString))
    }

    @Test func anEncryptionKeyResetSavesEverythingAgainWithoutCopies() async throws {
        let a = try FakeDevice("A", server: server)
        let b = try FakeDevice("B", server: server)
        try await a.database.addFavorite(url: url("one"), title: "One")
        try await a.database.addFavorite(url: url("two"), title: "Two")
        await a.start()
        await b.start()
        await a.sync(server)
        await b.sync(server)
        #expect(try await b.database.favorites().count == 2)

        // iCloud's encrypted data is gone; this device's copy is the only one.
        server.deleteZone(personal, from: "elsewhere")
        await a.coordinator.encryptedDataReset(personal)
        await a.send(to: server)
        #expect(server.zones.contains(personal))
        #expect(favoriteURLs() == [url("one").absoluteString, url("two").absoluteString])
        #expect(try await a.database.favorites().map(\.title) == ["One", "Two"])

        // Another device takes the new records as the favorites it has, not as more of them.
        await b.fetch(from: server)
        #expect(try await b.database.favorites().map(\.title) == ["One", "Two"])
    }

    @Test func aRecordICloudNoLongerHasIsSavedAsANewOne() async throws {
        let a = try FakeDevice("A", server: server)
        try await a.database.addFavorite(url: url("one"), title: "One")
        await a.start()
        await a.sync(server)
        let old = try #require(server.records(ofType: SyncRecordType.favorite).first).recordID

        server.delete(old, from: "elsewhere")
        let one = try #require(try await a.database.favorite(for: url("one")))
        try await a.database.renameFavorite(id: one.id!, title: "Uno")
        await a.coordinator.pushOutbox(deviceNow: true)
        let failed = await a.transport.failSends(a.coordinator, with: .unknownItem)
        #expect(failed.map(\.recordID).contains(old))

        await a.send(to: server)
        let now = server.records(ofType: SyncRecordType.favorite)
        #expect(now.count == 1)
        #expect(now.first?.recordID != old)
        #expect(now.first?.encryptedValues["url"] as? String == url("one").absoluteString)
    }

    // MARK: The account

    @Test func onlyAConfirmedSignOutStopsSync() {
        for engineMade in [false, true] {
            #expect(AccountCheck.after(.noAccount, engineMade: engineMade) == .stop)
            #expect(AccountCheck.after(.restricted, engineMade: engineMade) == .stop)
            // Offline or a moment's outage: whatever sync kept stays.
            #expect(AccountCheck.after(.couldNotDetermine, engineMade: engineMade) == .keep)
            #expect(AccountCheck.after(.temporarilyUnavailable, engineMade: engineMade) == .keep)
        }
    }

    @Test func aSignedInAccountStartsSyncOnce() {
        #expect(AccountCheck.after(.available, engineMade: false) == .start)
        #expect(AccountCheck.after(.available, engineMade: true) == .keep)
    }

    /// Each database keeps the fingerprint it started with: a different one after an update would
    /// read as another account, and that device's data would stay out of iCloud.
    @Test func theAccountFingerprintNeverChangesAndNeverNamesTheAccount() {
        #expect(CloudKitSync.fingerprint(ofAccount: "abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let name = "_0123456789abcdef0123456789abcdef"
        #expect(CloudKitSync.fingerprint(ofAccount: name) == CloudKitSync.fingerprint(ofAccount: name))
        #expect(CloudKitSync.fingerprint(ofAccount: name) != CloudKitSync.fingerprint(ofAccount: name + "0"))
        #expect(!CloudKitSync.fingerprint(ofAccount: name).contains(name.dropFirst()))
    }
}
