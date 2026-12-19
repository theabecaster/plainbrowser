import BrowserCore
import Foundation
import PlainSQLite
@testable import Storage
import Testing

/// A saved package's live status (docs/messages-api.md §16b): answers kept per key, failures and
/// their wait, the forget owed by received, deleted and pruned packages, and nothing for a key no
/// longer saved.
@Suite struct PackageStatusStoreTests {
    private let now = Date(timeIntervalSince1970: 1_797_601_200)

    private func full(_ key: String) -> PackageStatus {
        PackageStatus(
            key: key, state: .inTransit, carrierName: "UPS",
            lastEvent: .init(text: "Departed from facility", place: "Louisville, KY, US", at: now.addingTimeInterval(-600)),
            estimate: .init(date: "2026-12-21", from: now.addingTimeInterval(3600), to: now.addingTimeInterval(7200)),
            updatedAt: now.addingTimeInterval(-600), checkedAt: now, refreshAfter: now.addingTimeInterval(1800)
        )
    }

    @Test func answersRoundTripAndReplace() async throws {
        let database = try AppDatabase.inMemory()
        _ = try await database.savePackage(key: "1Z999AA10123456784", code: "1Z999AA10123456784", carrier: .ups, name: "Speakers")
        let status = full("1Z999AA10123456784")
        try await database.savePackageStatuses([status])
        var record = try #require(try await database.packageStatuses()["1Z999AA10123456784"])
        #expect(record.status == status)
        #expect(record.failures == 0 && record.retryAfter == nil && !record.forgetOwed)

        var delivered = PackageStatus(key: status.key, state: .delivered, refreshAfter: .distantFuture)
        delivered.lastEvent = .init(text: "Delivered")
        try await database.savePackageStatuses([delivered])
        record = try #require(try await database.packageStatuses()[status.key])
        #expect(record.status?.state == .delivered)
        #expect(record.status?.refreshAfter == .distantFuture)
        #expect(record.status?.estimate == nil && record.status?.carrierName == nil)
        #expect(record.status?.lastEvent == .init(text: "Delivered"))
    }

    @Test func unsavedKeysAreNotKept() async throws {
        let database = try AppDatabase.inMemory()
        try await database.savePackageStatuses([full("NOTSAVED1")])
        try await database.recordPackageStatusFailures([PackageStatusFailure(key: "NOTSAVED1", failures: 1, retryAfter: now)])
        #expect(try await database.packageStatuses().isEmpty)
    }

    @Test func failuresKeepTheLastStatusAndAnAnswerClearsThem() async throws {
        let database = try AppDatabase.inMemory()
        _ = try await database.savePackage(key: "RB123456785US", code: "RB123456785US", carrier: .usps, name: "Book")
        _ = try await database.savePackage(key: "TBA123456789012", code: "TBA123456789012", carrier: .amazon, name: "Cable")
        try await database.savePackageStatuses([full("RB123456785US")])
        try await database.recordPackageStatusFailures([
            PackageStatusFailure(key: "RB123456785US", failures: 2, retryAfter: now.addingTimeInterval(120)),
            PackageStatusFailure(key: "TBA123456789012", failures: 1, retryAfter: now.addingTimeInterval(60)),
        ])
        var records = try await database.packageStatuses()
        #expect(records["RB123456785US"]?.status?.state == .inTransit, "the last status stays")
        #expect(records["RB123456785US"]?.failures == 2)
        #expect(records["RB123456785US"]?.retryAfter == now.addingTimeInterval(120))
        #expect(records["TBA123456789012"]?.status == nil, "never answered: no status")
        #expect(records["TBA123456789012"]?.failures == 1)

        try await database.savePackageStatuses([full("RB123456785US")])
        records = try await database.packageStatuses()
        #expect(records["RB123456785US"]?.failures == 0 && records["RB123456785US"]?.retryAfter == nil)
    }

    @Test func receivedOwesAForgetAndOnItsWayAgainDoesNot() async throws {
        let database = try AppDatabase.inMemory()
        let saved = try await database.savePackage(key: "1Z999AA10123456784", code: "1Z999AA10123456784", carrier: .ups, name: "Speakers")
        try await database.savePackageStatuses([full(saved.key)])
        try await database.setPackageReceived(id: saved.id, at: now)
        #expect(try await database.packageForgetsOwed() == [saved.key])
        try await database.setPackageReceived(id: saved.id, at: nil)
        #expect(try await database.packageForgetsOwed().isEmpty)

        try await database.setPackageReceived(id: saved.id, at: now)
        try await database.packageForgetsSent([saved.key])
        #expect(try await database.packageForgetsOwed().isEmpty)
        // Still saved (received): the last status stays for the list.
        #expect(try await database.packageStatuses()[saved.key]?.status?.state == .inTransit)
    }

    @Test func deletedAndPrunedOweAForgetThenTheirRowGoes() async throws {
        let database = try AppDatabase.inMemory()
        let a = try await database.savePackage(key: "AAAAAA1", code: "AAAAAA1", carrier: .ups, name: "A")
        let b = try await database.savePackage(key: "BBBBBB2", code: "BBBBBB2", carrier: .ups, name: "B")
        try await database.savePackageStatuses([full("AAAAAA1")])
        try await database.removePackage(id: a.id)
        try await database.setPackageReceived(id: b.id, at: now.addingTimeInterval(-31 * 86_400))
        let pruned = try await database.pruneReceivedPackages(before: now.addingTimeInterval(-FixedChoices.packageReceivedKeep))
        #expect(pruned == ["BBBBBB2"])
        #expect(try await database.packageForgetsOwed() == ["AAAAAA1", "BBBBBB2"])
        // Owed rows survive the orphan sweep until the forget goes.
        _ = try await database.pruneReceivedPackages(before: now.addingTimeInterval(-FixedChoices.packageReceivedKeep))
        #expect(try await database.packageForgetsOwed() == ["AAAAAA1", "BBBBBB2"])
        try await database.packageForgetsSent(["AAAAAA1", "BBBBBB2"])
        #expect(try await database.packageStatuses().isEmpty)
    }

    @Test func orphanRowsAndDeleteGo() async throws {
        let database = try AppDatabase.inMemory()
        let a = try await database.savePackage(key: "AAAAAA1", code: "AAAAAA1", carrier: .ups, name: "A")
        _ = try await database.savePackage(key: "BBBBBB2", code: "BBBBBB2", carrier: .ups, name: "B")
        try await database.savePackageStatuses([full("AAAAAA1"), full("BBBBBB2")])
        // Another device deleted A (sync): its row goes at the next prune, no forget owed here.
        try await database.writer.write { db in try db.execute(sql: "DELETE FROM package WHERE id = ?", arguments: [a.id]) }
        _ = try await database.pruneReceivedPackages(before: now)
        #expect(try await database.packageStatuses().keys.sorted() == ["BBBBBB2"])
        try await database.deletePackageStatus(key: "BBBBBB2")
        #expect(try await database.packageStatuses().isEmpty)
    }

    /// Never synced: no trigger marks its changes (each device asks the server itself).
    @Test func notSynced() async throws {
        let database = try AppDatabase.inMemory()
        let triggers = try await database.writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sqlite_master WHERE type = 'trigger' AND tbl_name = 'package_status'")
        }
        #expect(triggers == 0)
    }
}
