import BrowserCore
import CloudKit
@testable import CloudSync
import Foundation
import PlainSQLite
@testable import Storage
import Testing

/// Packages saved before iCloud's Production schema had the `Package` type: each save was refused
/// for good and dropped. The migration `v20.requeuePackages` queues them once more, and never at
/// the cost of what another device did meanwhile.
@Suite struct PackageRequeueTests {
    private static let migration = "v20.requeuePackages"
    let server = FakeServer()
    private let key = "1Z999AA10123456784"
    private var entity: SyncEntity { SyncEntity(.package, key) }
    /// When the tests' first save was made; whole seconds, as the database keeps milliseconds.
    private let day = Date(timeIntervalSince1970: 1_797_000_000)

    private func save(_ name: String, at date: Date? = nil, on device: FakeDevice) async throws {
        try await device.database.savePackage(key: key, code: key, carrier: .ups, name: name, at: date ?? day)
    }

    /// Every send waiting on `device` is refused, as Production refuses a type it does not hold.
    private func refuse(_ device: FakeDevice) async {
        await device.coordinator.pushOutbox(deviceNow: true)
        await device.transport.failSends(device.coordinator, with: .invalidArguments)
    }

    /// The first launch of the build with the migration: the database as the build before left it
    /// (the migration not applied), opened again.
    private func update(_ device: FakeDevice) async throws {
        try await forgetMigration(device)
        try AppDatabase.migrator.migrate(device.database.writer)
    }

    private func forgetMigration(_ device: FakeDevice) async throws {
        try await device.database.writer.write { db in
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = ?", arguments: [Self.migration])
        }
    }

    private func names(_ device: FakeDevice) async throws -> [String] {
        try await device.database.packages().map(\.name)
    }

    private var serverNames: [String] {
        server.records(ofType: SyncRecordType.package).compactMap { $0.encryptedValues["name"] as? String }
    }

    @Test func aRefusedPackageIsDroppedThenGoesAfterTheUpdateOnce() async throws {
        let a = try FakeDevice("A", server: server)
        let b = try FakeDevice("B", server: server)
        await a.start()
        await b.start()
        try await save("Shoes", on: a)
        await refuse(a)
        // What the build before did: nothing waits, and nothing ever sends it.
        #expect(try await a.database.pendingSyncChange(entity) == nil)
        await a.send(to: server)
        #expect(serverNames.isEmpty)

        try await update(a)
        #expect(try await a.database.pendingSyncChange(entity)?.changedAt == day)
        await a.sync(server)
        await b.sync(server)
        #expect(serverNames == ["Shoes"])
        #expect(try await names(b) == ["Shoes"])
        #expect(try await a.database.syncOutbox().isEmpty)

        // Opened again: nothing is marked and nothing goes.
        try AppDatabase.migrator.migrate(a.database.writer)
        #expect(try await a.database.syncOutbox().isEmpty)
    }

    /// The marks are in the database: a quit before the send leaves them for the next launch.
    @Test func aQuitBeforeTheSendKeepsTheMark() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "PackageRequeue-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "plain.sqlite")
        let a = try FakeDevice("A", server: server, database: try await AppDatabase.open(at: file))
        await a.start()
        try await save("Shoes", on: a)
        await refuse(a)
        try await forgetMigration(a)

        // The updated build opens the file, and quits before sync starts.
        #expect(try await AppDatabase.open(at: file).pendingSyncChange(entity) != nil)

        let again = try FakeDevice("A", server: server, database: try await AppDatabase.open(at: file))
        await again.start()
        await again.send(to: server)
        #expect(serverNames == ["Shoes"])
        #expect(try await again.database.syncOutbox().isEmpty)
    }

    /// Both devices saved the code and both were refused: one record and one package remain, the
    /// one saved later (the names swapped too, so a tie broken by fingerprint would fail one case).
    @Test(arguments: [("Shoes", "Boots"), ("Boots", "Shoes")])
    func thePackageSavedOnTwoDevicesBecomesTheLaterOne(older: String, newer: String) async throws {
        let a = try FakeDevice("A", server: server)
        let b = try FakeDevice("B", server: server)
        await a.start()
        await b.start()
        try await save(older, on: a)
        try await save(newer, at: day.addingTimeInterval(60), on: b)
        await refuse(a)
        await refuse(b)
        try await update(a)
        try await update(b)
        await a.send(to: server)
        await b.send(to: server)
        for _ in 0..<4 {
            await a.sync(server)
            await b.sync(server)
        }
        #expect(serverNames == [newer])
        #expect(try await names(a) == serverNames)
        #expect(try await names(b) == serverNames)
        #expect(try await a.database.syncOutbox().isEmpty)
        #expect(try await b.database.syncOutbox().isEmpty)
    }

    @Test func aRefusedPackageDeletedHereStaysDeleted() async throws {
        let a = try FakeDevice("A", server: server)
        await a.start()
        try await save("Shoes", on: a)
        await refuse(a)
        let id = try #require(try await a.database.packages().first?.id)
        try await a.database.removePackage(id: id)
        try await update(a)
        await a.sync(server)
        #expect(serverNames.isEmpty)
        #expect(try await names(a).isEmpty)
    }

    /// The package reached iCloud and both devices; B deleted it while A was away. A's update must
    /// not mark it: a marked package survives the fetched deletion and goes up again.
    @Test func aPackageDeletedOnAnotherDeviceStaysDeleted() async throws {
        let a = try FakeDevice("A", server: server)
        let b = try FakeDevice("B", server: server)
        await a.start()
        await b.start()
        try await save("Shoes", on: a)
        await a.sync(server)
        await b.sync(server)
        let id = try #require(try await b.database.packages().first?.id)
        try await b.database.removePackage(id: id)
        await b.send(to: server)
        #expect(serverNames.isEmpty)

        try await update(a)
        #expect(try await a.database.pendingSyncChange(entity) == nil)
        await a.fetch(from: server)
        await a.sync(server)
        await b.sync(server)
        #expect(serverNames.isEmpty)
        #expect(try await names(a).isEmpty)
        #expect(try await names(b).isEmpty)
    }

    /// B saved the same code and its save reached iCloud: its version wins, whichever device's
    /// record name is kept and whether A sends or fetches first.
    @Test(arguments: [true, false])
    func anotherDevicesNewerVersionWins(sendsFirst: Bool) async throws {
        let a = try FakeDevice("A", server: server)
        let b = try FakeDevice("B", server: server)
        await a.start()
        await b.start()
        try await save("Old", on: a)
        await refuse(a)
        try await save("New", at: day.addingTimeInterval(60), on: b)
        await b.send(to: server)

        try await update(a)
        if !sendsFirst { await a.fetch(from: server) }
        for _ in 0..<4 {
            await a.sync(server)
            await b.sync(server)
        }
        #expect(serverNames == ["New"])
        #expect(try await names(a) == ["New"])
        #expect(try await names(b) == ["New"])
        #expect(try await a.database.syncOutbox().isEmpty)
        #expect(try await b.database.syncOutbox().isEmpty)
    }

    /// What this device had before a switch of iCloud account never goes to the new one.
    @Test func aPackageKeptFromAnotherAccountIsNotMarked() async throws {
        let a = try FakeDevice("A", server: server)
        try await save("Shoes", on: a)
        await a.start(account: "first")
        await a.coordinator.stop()
        await a.start(account: "second")
        try await update(a)
        #expect(try await a.database.pendingSyncChange(entity) == nil)
        await a.send(to: server)
        #expect(serverNames.isEmpty)
    }
}
