import BrowserCore
import Foundation
import PlainSQLite
@testable import Storage
import Testing

/// Saved packages (docs/research/tracking-codes.md §8.1): one row per key, the order of the list,
/// received and back, renaming, removing and the 30-day pruning.
@Suite struct PackagesStoreTests {
    @Test func savingIsOneRowPerKeyAndSavingAgainRenames() async throws {
        let database = try AppDatabase.inMemory()
        let now = Date()
        let shoes = try await database.savePackage(key: "1Z999AA10123456784", code: "1Z 999 AA1 01 2345 6784", carrier: .ups, name: " Shoes ", at: now)
        #expect(shoes.name == "Shoes")
        #expect(shoes.code == "1Z 999 AA1 01 2345 6784")
        let again = try await database.savePackage(key: "1Z999AA10123456784", code: "1Z999AA10123456784", carrier: .ups, name: "Boots", at: now.addingTimeInterval(9))
        #expect(again.id == shoes.id)
        #expect(again.name == "Boots")
        #expect(again.code == "1Z 999 AA1 01 2345 6784", "the first written form stays")
        #expect(try await database.packages().count == 1)
        // An empty name falls back to the carrier.
        let unnamed = try await database.savePackage(key: "RB123456785US", code: "RB123456785US", carrier: .usps, name: "  ")
        #expect(unnamed.name == "USPS")
    }

    @Test func onTheirWayFirstThenReceived() async throws {
        let database = try AppDatabase.inMemory()
        let now = Date()
        let a = try await database.savePackage(key: "A1", code: "A1", carrier: .ups, name: "A", at: now.addingTimeInterval(-30))
        _ = try await database.savePackage(key: "B2", code: "B2", carrier: .ups, name: "B", at: now.addingTimeInterval(-20))
        _ = try await database.savePackage(key: "C3", code: "C3", carrier: .ups, name: "C", at: now.addingTimeInterval(-10))
        try await database.setPackageReceived(id: a.id, at: now)
        #expect(try await database.packages().map(\.name) == ["C", "B", "A"])
        #expect(try await database.packages().map(\.isReceived) == [false, false, true])
        try await database.setPackageReceived(id: a.id, at: nil)
        #expect(try await database.packages().map(\.name) == ["C", "B", "A"])
        #expect(try await database.packages().allSatisfy { !$0.isReceived })
    }

    @Test func renameRemoveAndPrune() async throws {
        let database = try AppDatabase.inMemory()
        let now = Date()
        let a = try await database.savePackage(key: "A1", code: "A1", carrier: .ups, name: "A", sourceURL: URL(string: "https://shop.example/order"), sourceTitle: "Order")
        let b = try await database.savePackage(key: "B2", code: "B2", carrier: .dhl, name: "B")
        try await database.renamePackage(id: a.id, name: "Lamp")
        try await database.renamePackage(id: a.id, name: "   ")
        let read = try await database.packages()
        #expect(read.first { $0.id == a.id }?.name == "Lamp")
        #expect(read.first { $0.id == a.id }?.sourceURL?.host() == "shop.example")
        #expect(read.first { $0.id == b.id }?.carrier == .dhl)

        try await database.setPackageReceived(id: a.id, at: now.addingTimeInterval(-31 * 86_400))
        try await database.setPackageReceived(id: b.id, at: now.addingTimeInterval(-1 * 86_400))
        let pruned = try await database.pruneReceivedPackages(before: now.addingTimeInterval(-FixedChoices.packageReceivedKeep))
        #expect(pruned == ["A1"])
        #expect(try await database.packages().map(\.key) == ["B2"])
        try await database.removePackage(id: b.id)
        #expect(try await database.packages().isEmpty)
    }
}
