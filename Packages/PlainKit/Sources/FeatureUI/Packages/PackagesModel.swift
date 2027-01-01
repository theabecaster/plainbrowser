import BrowserCore
import Foundation
import Observation
import PerfSignposts
import Storage

public nonisolated protocol PackagesStoring: Sendable {
    func savePackage(
        key: String, code: String, carrier: PackageCarrier, name: String, sourceURL: URL?, sourceTitle: String?, at date: Date
    ) async throws -> SavedPackage
    func packages(limit: Int) async throws -> [SavedPackage]
    func renamePackage(id: Int64, name: String) async throws
    func setPackageReceived(id: Int64, at date: Date?) async throws
    func removePackage(id: Int64) async throws
    func pruneReceivedPackages(before date: Date) async throws -> [String]
}

extension AppDatabase: PackagesStoring {}

/// The saved packages on screen: the strips' filled glyphs (every bubble with a saved key), the
/// page sheet's row, and the Packages place. One per profile, owned by the shell; every write goes
/// to the store off the main thread and the list is read again after it.
@MainActor
@Observable
public final class PackagesModel {
    public private(set) var packages: [SavedPackage] = []
    public private(set) var savedKeys: Set<String> = []
    public private(set) var isLoaded = false
    /// The newest read failed before any read succeeded: the sheet says so with Try Again, never a
    /// blank list.
    public private(set) var loadFailed = false
    /// Names the person gave that the store has not taken yet: shown over what it reads, and written
    /// again on the next read, so a failed write never loses the name.
    @ObservationIgnored private var pendingNames: [Int64: String] = [:]
    /// Packages whose newest name the store refused: the sheet offers Try Again, and the typed name
    /// stays until a write takes it or the sheet closes.
    public private(set) var unsavedNames: Set<Int64> = []
    @ObservationIgnored private var nameWrites: Task<Void, Never>?

    @ObservationIgnored private let store: any PackagesStoring
    @ObservationIgnored private var reading: Task<Void, Never>?

    public init(store: any PackagesStoring) {
        self.store = store
    }

    @ObservationIgnored private var generation = 0
    public var query = ""

    public var onTheWay: [SavedPackage] { packages.filter { !$0.isReceived && matches($0) } }
    /// Received ones (kept `packageReceivedKeep`), newest received first.
    public var received: [SavedPackage] { packages.filter { $0.isReceived && matches($0) } }

    private func matches(_ package: SavedPackage) -> Bool {
        let words = query.trimmingCharacters(in: .whitespaces)
        guard !words.isEmpty else { return true }
        let code = PackageCodes.key(words)
        return package.name.localizedStandardContains(words) || package.carrier.name.localizedStandardContains(words)
            || (!code.isEmpty && package.key.contains(code))
    }

    public func package(forKey key: String) -> SavedPackage? { packages.first { $0.key == key } }
    public func package(id: Int64) -> SavedPackage? { packages.first { $0.id == id } }

    /// Reads the list again (and drops received packages past `packageReceivedKeep` first).
    public func reload() async {
        // Only the newest read is shown: an older one finishing later never undoes a save.
        generation += 1
        let mine = generation
        let store = store
        let cutoff = Date().addingTimeInterval(-FixedChoices.packageReceivedKeep)
        if !pendingNames.isEmpty { await writeNames() }
        let read = await Task.detached(priority: .userInitiated) { () -> [SavedPackage]? in
            _ = try? await store.pruneReceivedPackages(before: cutoff)
            return try? await store.packages(limit: FixedChoices.packagesLimit)
        }.value
        guard mine == generation else { return }
        guard let read else {
            if !isLoaded, !loadFailed { loadFailed = true }
            return
        }
        if loadFailed { loadFailed = false }
        apply(read)
    }

    /// Writes the names still waiting, one write run at a time and in order, each with the
    /// newest names when it starts: an older name never lands after a newer one.
    private func writeNames() async {
        let before = nameWrites
        let run = Task { [weak self] in
            await before?.value
            guard let self, !self.pendingNames.isEmpty else { return }
            let (names, store) = (self.pendingNames, self.store)
            let written = await Task.detached(priority: .userInitiated) { () -> [Int64: String] in
                var written: [Int64: String] = [:]
                for (id, name) in names where (try? await store.renamePackage(id: id, name: name)) != nil { written[id] = name }
                return written
            }.value
            for (id, name) in written where self.pendingNames[id] == name { self.pendingNames[id] = nil }
            var unsaved = self.unsavedNames.filter { self.pendingNames[$0] != nil }
            for (id, name) in names where written[id] == nil && self.pendingNames[id] == name { unsaved.insert(id) }
            for id in written.keys where self.pendingNames[id] == nil { unsaved.remove(id) }
            if unsaved != self.unsavedNames { self.unsavedNames = unsaved }
        }
        nameWrites = run
        await run.value
    }

    public func refresh() {
        reading?.cancel()
        reading = Task { [weak self] in await self?.reload() }
    }

    private func apply(_ read: [SavedPackage]) {
        var read = read
        if !pendingNames.isEmpty {
            for index in read.indices { if let name = pendingNames[read[index].id] { read[index].name = name } }
        }
        if read != packages { packages = read }
        let keys = Set(read.map(\.key))
        if keys != savedKeys { savedKeys = keys }
        if !isLoaded { isLoaded = true }
    }

    @discardableResult
    public func save(_ code: PackageCode, name: String, sourceURL: URL? = nil, sourceTitle: String? = nil) async -> SavedPackage? {
        let interval = Signposts.signposter.beginInterval(Signposts.packageSave)
        defer { Signposts.signposter.endInterval(Signposts.packageSave, interval) }
        // Shown filled at once, before the write.
        savedKeys.insert(code.key)
        let store = store
        let saved = try? await store.savePackage(
            key: code.key, code: code.written, carrier: code.carrier, name: name, sourceURL: sourceURL, sourceTitle: sourceTitle, at: Date()
        )
        if saved == nil { savedKeys.remove(code.key) }
        // Saving it again named it: an older name still waiting is not put back over it.
        if let saved {
            pendingNames[saved.id] = nil
            unsavedNames.remove(saved.id)
        }
        await reload()
        return saved
    }

    public func rename(_ package: SavedPackage, to name: String) async {
        Signposts.signposter.emitEvent(Signposts.packageRename)
        pendingNames[package.id] = name
        if let index = packages.firstIndex(where: { $0.id == package.id }) { packages[index].name = name }
        await reload()
    }

    public func dropUnsavedNames() async {
        guard !unsavedNames.isEmpty else { return }
        for id in unsavedNames { pendingNames[id] = nil }
        unsavedNames = []
        await reload()
    }

    public func setReceived(_ package: SavedPackage, _ received: Bool) async {
        if received { Signposts.signposter.emitEvent(Signposts.packageReceived, "received") } else { Signposts.signposter.emitEvent(Signposts.packageReceived, "notReceived") }
        try? await store.setPackageReceived(id: package.id, at: received ? Date() : nil)
        await reload()
    }

    public func remove(_ package: SavedPackage) async {
        Signposts.signposter.emitEvent(Signposts.packageDelete)
        packages.removeAll { $0.id == package.id }
        savedKeys.remove(package.key)
        pendingNames[package.id] = nil
        unsavedNames.remove(package.id)
        try? await store.removePackage(id: package.id)
        await reload()
    }

    #if DEBUG
    public func setForTests(_ list: [SavedPackage]) { apply(list) }
    #endif
}
