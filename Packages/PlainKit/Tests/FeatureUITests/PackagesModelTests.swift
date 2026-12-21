import BrowserCore
@testable import FeatureUI
import Foundation
import Storage
import Testing

@MainActor
@Suite struct PackagesModelTests {
    private let ups = PackageCodes.recognize("Tracking: 1Z999AA10123456784", apple: [])[0]

    @Test func savingFillsAtOnceAndKeepsTheName() async throws {
        let model = PackagesModel(store: try AppDatabase.inMemory())
        await model.reload()
        #expect(model.isLoaded && model.packages.isEmpty)
        let saved = await model.save(ups, name: "Speakers")
        #expect(saved?.name == "Speakers")
        #expect(model.savedKeys == [ups.key])
        #expect(model.package(forKey: ups.key)?.name == "Speakers")
        #expect(model.package(forKey: ups.key)?.carrier == .ups)
    }

    @Test func savingAgainRenames() async throws {
        let model = PackagesModel(store: try AppDatabase.inMemory())
        await model.save(ups, name: "Speakers")
        await model.save(ups, name: "Shoes")
        #expect(model.packages.map(\.name) == ["Shoes"])
    }

    @Test func receivedAndDeletedPackages() async throws {
        let model = PackagesModel(store: try AppDatabase.inMemory())
        let saved = try #require(await model.save(ups, name: "Speakers"))
        await model.setReceived(saved, true)
        #expect(model.packages.first?.isReceived == true)
        await model.remove(try #require(model.packages.first))
        #expect(model.packages.isEmpty && model.savedKeys.isEmpty)
    }

    /// Bug audit W12: a first read that fails says so (Try Again), never a blank sheet; Try Again
    /// reads again.
    @Test func aFailedFirstReadSaysSoAndTryAgainReads() async throws {
        let store = FlakyPackagesStore(try AppDatabase.inMemory())
        let model = PackagesModel(store: store)
        store.failsReads = true
        await model.reload()
        #expect(model.loadFailed)
        #expect(!model.isLoaded)
        store.failsReads = false
        await model.reload()
        #expect(!model.loadFailed)
        #expect(model.isLoaded)
    }

    /// A read that fails after one succeeded keeps the list; it is not a failed sheet.
    @Test func aFailedLaterReadKeepsTheList() async throws {
        let store = FlakyPackagesStore(try AppDatabase.inMemory())
        let model = PackagesModel(store: store)
        await model.save(ups, name: "Speakers")
        store.failsReads = true
        await model.reload()
        #expect(!model.loadFailed)
        #expect(model.packages.map(\.name) == ["Speakers"])
    }

    /// Bug audit W12: a rename whose write fails keeps the new name on screen, and the next read
    /// writes it.
    @Test func aRenameWhoseWriteFailsIsKeptAndWrittenLater() async throws {
        let database = try AppDatabase.inMemory()
        let store = FlakyPackagesStore(database)
        let model = PackagesModel(store: store)
        let saved = try #require(await model.save(ups, name: "Speakers"))
        store.failsRenames = true
        await model.rename(saved, to: "Shoes")
        #expect(model.packages.map(\.name) == ["Shoes"], "the new name stays while its write fails")
        #expect(try await database.packages(limit: 10).map(\.name) == ["Speakers"])
        store.failsRenames = false
        await model.reload()
        #expect(model.packages.map(\.name) == ["Shoes"])
        #expect(try await database.packages(limit: 10).map(\.name) == ["Shoes"], "written on the next read")
    }

    /// Owner, 2026-12-20: a refused name says "Couldn't save." (`unsavedNames`) until Try Again
    /// writes it; closing the sheet gives it up and the stored name shows again.
    @Test func aRefusedNameSaysSoUntilWrittenOrGivenUp() async throws {
        let database = try AppDatabase.inMemory()
        let store = FlakyPackagesStore(database)
        let model = PackagesModel(store: store)
        let saved = try #require(await model.save(ups, name: "Speakers"))
        store.failsRenames = true
        await model.rename(saved, to: "Shoes")
        #expect(model.unsavedNames == [saved.id], "the sheet says Couldn't save.")
        #expect(model.packages.map(\.name) == ["Shoes"], "the typed name stays")
        store.failsRenames = false
        await model.reload()  // Try Again
        #expect(model.unsavedNames.isEmpty)
        #expect(try await database.packages(limit: 10).map(\.name) == ["Shoes"])

        store.failsRenames = true
        await model.rename(model.packages[0], to: "Boots")
        #expect(model.unsavedNames == [saved.id])
        model.dropUnsavedNames()  // the sheet closed
        #expect(model.unsavedNames.isEmpty)
        await model.reload()
        #expect(model.packages.map(\.name) == ["Shoes"], "the stored name shows again")
    }
}

/// The store with reads or renames that fail on demand.
private nonisolated final class FlakyPackagesStore: PackagesStoring, @unchecked Sendable {
    struct Failed: Error {}
    let base: AppDatabase
    private let lock = NSLock()
    private var _failsReads = false
    private var _failsRenames = false
    var failsReads: Bool {
        get { lock.withLock { _failsReads } }
        set { lock.withLock { _failsReads = newValue } }
    }
    var failsRenames: Bool {
        get { lock.withLock { _failsRenames } }
        set { lock.withLock { _failsRenames = newValue } }
    }
    init(_ base: AppDatabase) { self.base = base }

    func savePackage(
        key: String, code: String, carrier: PackageCarrier, name: String, sourceURL: URL?, sourceTitle: String?, at date: Date
    ) async throws -> SavedPackage {
        try await base.savePackage(key: key, code: code, carrier: carrier, name: name, sourceURL: sourceURL, sourceTitle: sourceTitle, at: date)
    }
    func packages(limit: Int) async throws -> [SavedPackage] {
        if failsReads { throw Failed() }
        return try await base.packages(limit: limit)
    }
    func renamePackage(id: Int64, name: String) async throws {
        if failsRenames { throw Failed() }
        try await base.renamePackage(id: id, name: name)
    }
    func setPackageReceived(id: Int64, at date: Date?) async throws { try await base.setPackageReceived(id: id, at: date) }
    func removePackage(id: Int64) async throws { try await base.removePackage(id: id) }
    func pruneReceivedPackages(before date: Date) async throws -> [String] { try await base.pruneReceivedPackages(before: date) }
}
