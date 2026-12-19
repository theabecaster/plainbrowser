import BrowserCore
import Foundation
import Observation
import PerfSignposts
import Storage

/// The saved packages a profile keeps (docs/research/tracking-codes.md §8.1).
public nonisolated protocol PackagesStoring: Sendable {
    func savePackage(
        key: String, code: String, carrier: PackageCarrier, name: String, sourceURL: URL?, sourceTitle: String?, at date: Date
    ) async throws -> SavedPackage
    func packages(limit: Int) async throws -> [SavedPackage]
    func renamePackage(id: Int64, name: String) async throws
    func setPackageReceived(id: Int64, at date: Date?) async throws
    func removePackage(id: Int64) async throws
    func pruneReceivedPackages(before date: Date) async throws -> [String]
    // Live status (docs/messages-api.md §16b): the server's answers per key, never synced.
    func packageStatuses() async throws -> [String: PackageStatusRecord]
    func savePackageStatuses(_ statuses: [PackageStatus]) async throws
    func recordPackageStatusFailures(_ failures: [PackageStatusFailure]) async throws
    func deletePackageStatus(key: String) async throws
    func packageForgetsOwed() async throws -> [String]
    func packageForgetsSent(_ keys: [String]) async throws
}

extension AppDatabase: PackagesStoring {}

/// The saved packages on screen: the strips' filled glyphs (every bubble with a saved key), the
/// page sheet's row, and the Packages place. One per profile, owned by the shell; every write goes
/// to the store off the main thread and the list is read again after it.
@MainActor
@Observable
public final class PackagesModel {
    public private(set) var packages: [SavedPackage] = []
    /// The keys saved: what a strip asks as it draws.
    public private(set) var savedKeys: Set<String> = []
    /// Read at least once (the places chip waits for it).
    public private(set) var isLoaded = false
    /// Each saved package's live status by key, when the server has answered for it
    /// (docs/messages-api.md §16b). A received package keeps its last one.
    public private(set) var statuses: [String: PackageStatus] = [:]
    /// The last ask found no Messages session: the list's quiet sign-in row. Cleared once an ask
    /// is answered.
    public private(set) var needsSignIn = false

    @ObservationIgnored private let store: any PackagesStoring
    @ObservationIgnored private var reading: Task<Void, Never>?
    /// Called with keys that stopped being tracked (received, deleted, pruned): the live status's
    /// forget (docs/messages-api.md §16b).
    @ObservationIgnored public var onForget: (([String]) -> Void)?
    /// Where live statuses come from; nil (no Messages in this build or process) asks nothing.
    /// The forgets the store owes go through it too.
    @ObservationIgnored public var statusSource: (any PackageStatusSource)?
    /// A status pass under way: a second ask meanwhile is dropped.
    @ObservationIgnored private var statusPass: Task<Void, Never>?
    /// When strips last asked (`PackageStatusReason.strip` waits `packageStatusStripInterval`).
    @ObservationIgnored private var lastStripAsk: Date?

    public init(store: any PackagesStoring) {
        self.store = store
    }

    @ObservationIgnored private var generation = 0
    public var hasPackages: Bool { !packages.isEmpty }
    /// The search field's words (name, carrier or code), filtered in memory: a list of at most
    /// `packagesLimit` short rows.
    public var query = ""

    /// On their way, newest saved first, as the search leaves them.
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
    public func status(forKey key: String) -> PackageStatus? { statuses[key] }
    public func package(id: Int64) -> SavedPackage? { packages.first { $0.id == id } }

    /// Reads the list again (and drops received packages past `packageReceivedKeep` first).
    public func reload() async {
        // Only the newest read is shown: an older one finishing later never undoes a save.
        generation += 1
        let mine = generation
        let store = store
        let cutoff = Date().addingTimeInterval(-FixedChoices.packageReceivedKeep)
        let (pruned, read, records) = await Task.detached(priority: .userInitiated) {
            () -> ([String], [SavedPackage]?, [String: PackageStatusRecord]?) in
            let pruned = (try? await store.pruneReceivedPackages(before: cutoff)) ?? []
            return (pruned, try? await store.packages(limit: FixedChoices.packagesLimit), try? await store.packageStatuses())
        }.value
        if !pruned.isEmpty { forgot(pruned) }
        guard let read, mine == generation else { return }
        apply(read)
        if let records { applyStatuses(records) }
    }

    /// Reads the list after something outside changed it (sync, another window).
    public func refresh() {
        reading?.cancel()
        reading = Task { [weak self] in await self?.reload() }
    }

    private func applyStatuses(_ records: [String: PackageStatusRecord]) {
        let saved = savedKeys
        var read: [String: PackageStatus] = [:]
        for (key, record) in records where saved.contains(key) {
            if let status = record.status { read[key] = status }
        }
        if read != statuses { statuses = read }
    }

    /// Asks Plain's server about the saved packages that are due (open, past their
    /// `refresh_after_s`, not backing off), keeps the answers off the main thread, marks
    /// delivered ones received, and sends the forgets owed. Asked when Packages opens, when a
    /// package's detail or a chat's strips show (`.strip` at most every
    /// `packageStatusStripInterval`), and in the app's background refresh. Without a source,
    /// nothing.
    public func refreshStatuses(reason: PackageStatusReason) async {
        guard let source = statusSource else { return }
        if let statusPass {
            // One pass at a time; a caller that waits gets the one under way.
            await statusPass.value
            return
        }
        let now = Date()
        if reason == .strip {
            if let lastStripAsk, now.timeIntervalSince(lastStripAsk) < FixedChoices.packageStatusStripInterval { return }
            lastStripAsk = now
        }
        let store = store
        let pass = Task { [weak self] in
            let outcome = await Task.detached(priority: reason == .background ? .utility : .userInitiated) {
                await PackageStatusRefresh.run(store: store, source: source, now: now)
            }.value
            guard let self else { return }
            if outcome.signedOut, !self.needsSignIn { self.needsSignIn = true }
            if outcome.answered, self.needsSignIn { self.needsSignIn = false }
            if !outcome.delivered.isEmpty {
                Signposts.signposter.emitEvent(Signposts.packageReceived, "delivered")
                self.onForget?(outcome.delivered)
            }
            if outcome.changed { await self.reload() }
        }
        statusPass = pass
        await pass.value
        statusPass = nil
    }

    /// `keys` stopped being tracked: the store owes the server their forget (written in the same
    /// transaction), sent now when there is a source, else on the next pass.
    private func forgot(_ keys: [String]) {
        onForget?(keys)
        guard let source = statusSource else { return }
        let store = store
        Task.detached(priority: .utility) { await PackageStatusRefresh.flushForgets(store: store, source: source) }
    }

    private func apply(_ read: [SavedPackage]) {
        if read != packages { packages = read }
        let keys = Set(read.map(\.key))
        if keys != savedKeys { savedKeys = keys }
        if !isLoaded { isLoaded = true }
    }

    /// Saves `code` named `name` (from a chat, or from a page with its source).
    @discardableResult
    public func save(_ code: PackageCode, name: String, sourceURL: URL? = nil, sourceTitle: String? = nil) async -> SavedPackage? {
        let interval = Signposts.signposter.beginInterval(Signposts.packageSave)
        defer { Signposts.signposter.endInterval(Signposts.packageSave, interval) }
        // Shown filled at once: the glyph is the answer, never a wait.
        savedKeys.insert(code.key)
        let store = store
        let saved = try? await store.savePackage(
            key: code.key, code: code.written, carrier: code.carrier, name: name, sourceURL: sourceURL, sourceTitle: sourceTitle, at: Date()
        )
        if saved == nil { savedKeys.remove(code.key) }
        await reload()
        return saved
    }

    public func rename(_ package: SavedPackage, to name: String) async {
        Signposts.signposter.emitEvent(Signposts.packageRename)
        try? await store.renamePackage(id: package.id, name: name)
        await reload()
    }

    public func setReceived(_ package: SavedPackage, _ received: Bool) async {
        if received { Signposts.signposter.emitEvent(Signposts.packageReceived, "received") } else { Signposts.signposter.emitEvent(Signposts.packageReceived, "notReceived") }
        try? await store.setPackageReceived(id: package.id, at: received ? Date() : nil)
        if received { forgot([package.key]) }
        await reload()
    }

    public func remove(_ package: SavedPackage) async {
        Signposts.signposter.emitEvent(Signposts.packageDelete)
        // Gone from the list at once; the write follows.
        packages.removeAll { $0.id == package.id }
        savedKeys.remove(package.key)
        statuses[package.key] = nil
        try? await store.removePackage(id: package.id)
        forgot([package.key])
        await reload()
    }

    #if DEBUG
    /// Tests: the list as given, no store read.
    public func setForTests(_ list: [SavedPackage]) { apply(list) }
    /// Tests and captures: statuses as given, no store read.
    public func setStatusesForTests(_ list: [PackageStatus]) {
        statuses = Dictionary(list.map { ($0.key, $0) }, uniquingKeysWith: { _, last in last })
    }
    #endif
}

/// Why statuses are asked: a chat's strips are held to `packageStatusStripInterval`.
public nonisolated enum PackageStatusReason: String, Hashable, Sendable {
    /// Packages opened.
    case opened
    /// A package's detail showed.
    case detail
    /// A chat showed strips for saved codes.
    case strip
    /// The app's background refresh.
    case background
}
