import BrowserCore
import Foundation
import PlainSQLite
@testable import Storage
import Testing

/// Saved packages sync like the reading list: triggers mark the outbox by the package's code, and
/// a package fetched from another device is inserted, updated (newer wins) or deleted.
@Suite struct PackageSyncTests {
    private let key = "1Z999AA10123456784"
    private var entity: SyncEntity { SyncEntity(.package, key) }

    private func emptyOutbox(_ database: AppDatabase) async throws {
        for change in try await database.syncOutbox() { try await database.markSyncSent(change.entity, revision: change.revision) }
    }

    private func synced(name: String = "Shoes", receivedAt: Date? = nil) -> SyncedPackage {
        SyncedPackage(
            key: key, code: "1Z 999 AA1 01 2345 6784", carrier: .ups, name: name, savedAt: Date(timeIntervalSince1970: 1_000),
            receivedAt: receivedAt, sourceURL: URL(string: "https://shop.example/order/1"), sourceTitle: "Order 1")
    }

    @Test func savingRenamingReceivingAndRemovingMarkThePackage() async throws {
        let database = try AppDatabase.inMemory()
        try await database.startSyncTracking()

        let saved = try await database.savePackage(key: key, code: "1Z 999 AA1 01 2345 6784", carrier: .ups, name: "Shoes")
        #expect(try await database.syncOutbox().map(\.entity) == [entity])

        try await emptyOutbox(database)
        try await database.renamePackage(id: saved.id, name: "Boots")
        #expect(try await database.syncOutbox().map(\.entity) == [entity])

        try await emptyOutbox(database)
        try await database.setPackageReceived(id: saved.id, at: Date())
        #expect(try await database.syncOutbox().map(\.entity) == [entity])

        try await emptyOutbox(database)
        try await database.setPackageReceived(id: saved.id, at: nil)
        #expect(try await database.syncOutbox().map(\.entity) == [entity])

        try await emptyOutbox(database)
        try await database.removePackage(id: saved.id)
        #expect(try await database.syncOutbox().map(\.entity) == [entity])
        #expect(try await database.syncPayload(for: entity) == nil)
    }

    @Test func pruningMarksEachRemovedPackage() async throws {
        let database = try AppDatabase.inMemory()
        try await database.startSyncTracking()
        let saved = try await database.savePackage(key: key, code: key, carrier: .ups, name: "Shoes")
        try await database.setPackageReceived(id: saved.id, at: Date(timeIntervalSince1970: 10))
        try await emptyOutbox(database)
        #expect(try await database.pruneReceivedPackages(before: Date(timeIntervalSince1970: 20)) == [key])
        #expect(try await database.syncOutbox().map(\.entity) == [entity])
    }

    @Test func nothingIsMarkedUntilSyncStartsThenExistingPackagesAre() async throws {
        let database = try AppDatabase.inMemory()
        try await database.savePackage(key: key, code: key, carrier: .ups, name: "Shoes")
        #expect(try await database.syncOutbox().isEmpty)
        try await database.startSyncTracking()
        let outbox = try await database.syncOutbox()
        #expect(outbox.map(\.entity) == [entity])
        #expect(outbox.first?.changedAt == Date(timeIntervalSince1970: 0))
    }

    @Test func anotherAccountNeverReceivesThePackagesAlreadyHere() async throws {
        let database = try AppDatabase.inMemory()
        try await database.savePackage(key: key, code: key, carrier: .ups, name: "Shoes")
        #expect(try await database.startSyncTracking(markingExisting: false) == 0)
        #expect(try await database.syncOutbox().isEmpty)
        #expect(try await database.syncPayload(for: entity) == nil)
    }

    @Test func thePayloadHoldsTheSavedPackage() async throws {
        let database = try AppDatabase.inMemory()
        try await database.startSyncTracking()
        let source = URL(string: "https://shop.example/order/1")!
        let saved = try await database.savePackage(
            key: key, code: "1Z 999 AA1 01 2345 6784", carrier: .ups, name: "Shoes", sourceURL: source, sourceTitle: "Order 1",
            at: Date(timeIntervalSince1970: 1_000))
        let received = Date(timeIntervalSince1970: 2_000)
        try await database.setPackageReceived(id: saved.id, at: received)
        #expect(try await database.syncPayload(for: entity) == .package(synced(receivedAt: received)))
    }

    @Test func aFetchedPackageIsInsertedUpdatedAndDeletedWithoutBeingSentBack() async throws {
        let database = try AppDatabase.inMemory()
        try await database.startSyncTracking()
        try await database.applySyncRecord(
            recordName: "p1", payload: .package(synced()), modifiedAt: Date(timeIntervalSince1970: 1_000), systemFields: nil)
        var package = try #require(try await database.packages().first)
        #expect(package.key == key && package.name == "Shoes" && package.carrier == .ups && !package.isReceived)
        #expect(package.sourceTitle == "Order 1")
        #expect(try await database.syncOutbox().isEmpty)

        let received = Date(timeIntervalSince1970: 3_000)
        try await database.applySyncRecord(
            recordName: "p1", payload: .package(synced(name: "Boots", receivedAt: received)),
            modifiedAt: Date(timeIntervalSince1970: 3_000), systemFields: nil)
        package = try #require(try await database.packages().first)
        #expect(package.name == "Boots")
        #expect(package.receivedAt == received)
        #expect(try await database.packages().count == 1)
        #expect(try await database.syncOutbox().isEmpty)

        try await database.applySyncDeletion(recordName: "p1")
        #expect(try await database.packages().isEmpty)
        #expect(try await database.syncOutbox().isEmpty)
    }

    @Test func aChangeHereAfterTheOtherDeviceWroteWins() async throws {
        let database = try AppDatabase.inMemory()
        try await database.startSyncTracking()
        try await database.applySyncRecord(
            recordName: "p1", payload: .package(synced()), modifiedAt: Date(timeIntervalSince1970: 1_000), systemFields: nil)
        let package = try #require(try await database.packages().first)
        try await database.renamePackage(id: package.id, name: "Mine")
        // An older rename from the other device loses, and the deletion of a package renamed
        // here since keeps it (it is sent again).
        try await database.applySyncRecord(
            recordName: "p1", payload: .package(synced(name: "Theirs")), modifiedAt: Date(timeIntervalSince1970: 2_000),
            systemFields: nil)
        #expect(try await database.packages().first?.name == "Mine")
        try await database.applySyncDeletion(recordName: "p1")
        #expect(try await database.packages().first?.name == "Mine")
        #expect(try await database.pendingSyncChange(entity) != nil)
    }

    @Test func fingerprintsFollowTheNameAndReceivedDate() {
        let payload = SyncPayload.package(synced())
        #expect(payload.fingerprint == SyncPayload.package(synced()).fingerprint)
        #expect(payload.fingerprint != SyncPayload.package(synced(name: "Boots")).fingerprint)
        #expect(payload.fingerprint != SyncPayload.package(synced(receivedAt: Date(timeIntervalSince1970: 5))).fingerprint)
    }

    // MARK: v20.requeuePackages

    /// A store the build before left, with two packages; `seed` adds what sync kept.
    private func marked(_ seed: [String]) async throws -> [String] {
        // Not `SteppedMigration`: the package triggers call `plain_sync_tracking()`.
        let writer = try HarnessBackend.inMemory()
        try AppDatabase.migrator.migrate(writer, upTo: "v19.downloadFileNumber")
        try await writer.write { db in
            for key in ["AAA", "BBB"] {
                try db.execute(
                    sql: "INSERT INTO package (key, code, carrier, name, savedAt) VALUES (?, ?, 'ups', 'Shoes', '2026-12-19 10:00:00.000')",
                    arguments: [key, key])
            }
            for sql in seed { try db.execute(sql: sql) }
        }
        try AppDatabase.migrator.migrate(writer)
        try AppDatabase.migrator.migrate(writer)
        return try await writer.read { db in
            try String.fetchAll(db, sql: "SELECT kind || ' ' || key || ' ' || changedAt FROM syncOutbox ORDER BY revision")
        }
    }

    private let tracking = "INSERT INTO syncState (key, value) VALUES ('tracking', x'01')"

    @Test func theUpdateMarksPackagesICloudNeverTook() async throws {
        // AAA was refused (a name, no system fields); BBB has no record at all.
        let refused = "INSERT INTO syncRecord (kind, key, recordName) VALUES ('package', 'AAA', 'r1')"
        // Each is dated by its own latest date.
        let received = "UPDATE package SET receivedAt = '2026-12-21 09:00:00.000' WHERE key = 'BBB'"
        #expect(try await marked([tracking, refused, received]) == ["package AAA 2026-12-19 10:00:00.000", "package BBB 2026-12-21 09:00:00.000"])
    }

    @Test func theUpdateLeavesPackagesICloudHasExcludedOnesAndWaitingChanges() async throws {
        let saved = "INSERT INTO syncRecord (kind, key, recordName, systemFields) VALUES ('package', 'AAA', 'r1', x'00')"
        let excluded = "INSERT INTO syncExcluded (kind, key) VALUES ('package', 'BBB')"
        #expect(try await marked([tracking, saved, excluded]).isEmpty)
        let waiting = "INSERT INTO syncOutbox (kind, key, changedAt) VALUES ('package', 'BBB', '2026-12-20 10:00:00.000')"
        #expect(try await marked([tracking, saved, waiting]) == ["package BBB 2026-12-20 10:00:00.000"])
    }

    @Test func theUpdateDoesNothingSignedOutOrWithNoPackages() async throws {
        #expect(try await marked([]).isEmpty)
        #expect(try await marked([tracking, "DELETE FROM package"]).isEmpty)
    }
}
