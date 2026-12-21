import BrowserCore
import BrowserImport
import FeatureUI
import Foundation
import Messages
import Storage
#if os(iOS)
import SwiftUI
import UIKit
import WebEngine
import WebKit
#endif

/// The low-frequency screens the shell presents as sheets: Settings, History and the favorites
/// editor (FeatureUI, SwiftUI). It builds each screen's model over the database and wraps the
/// view in a hosting controller; the browser presents it.
///
/// Like `LiveAddressBarData`, it works before the database opens: until `attach`, it has no
/// screens to offer and the menu items that open them are disabled.
public final class FeatureSheets {
    private let addressBar: LiveAddressBarData
    private var database: AppDatabase?
    /// The window's profile, and its history database once open (the main one for Personal).
    private var profile = Profile.defaultID
    private var profileDatabase: AppDatabase?
    /// Every profile's history database, and the profile list, for Clear History and Data.
    private var profiles: (databases: ProfileDatabases, ids: () -> [ProfileID])?
    /// Kept across presentations, so a save still queued from the last visit is written (and
    /// read back) before anything the next visit does.
    private var settingsModel: SettingsModel?
    private var favoritesModel: FavoritesModel?
    /// The Reading List on screen, if any, so pages kept from another app show as they arrive.
    private weak var readingListModel: ReadingListModel?
    /// Archived Tabs on screen, if any, so it follows the archive (`archiveChanged()`).
    private weak var archiveModel: ArchiveModel?
    /// The saved packages of the window's profile (tracking-codes), kept while it is the window's:
    /// the chats' strips, the page sheet's row and the Packages place all read this one.
    private var packagesModel: (database: AppDatabase, model: PackagesModel)?
    /// The window's packages changed owner (a profile change, the database opening).
    var packagesChanged: ((PackagesModel?) -> Void)?
    #if os(iOS)
    /// Settings > AutoFill, over the app's one store; the shell sets it.
    var autoFillModel: AutoFillSettingsModel?
    #endif
    /// The window's import, kept so leaving its screen never stops it (docs/research/import.md).
    private var importModel: ImportModel?
    /// The database the running (or last) import writes into, fixed as Import is tapped.
    private var importTarget: AppDatabase?
    /// Where an import goes now (the window's profile, private or not), read each time the screen
    /// opens; the shell sets it.
    var importDestination: () -> ImportModel.Destination = { .init(profileName: nil, fromPrivateWindow: false) }
    /// Wires a new import model's actions (the file picker, the system's sheet) to the window.
    var prepareImport: (ImportModel) -> Void = { _ in }

    /// - Parameter addressBar: gets each saved setting at once, and orders history reads and
    ///   deletes after the visits it has queued.
    public init(addressBar: LiveAddressBarData) {
        self.addressBar = addressBar
    }

    public func attach(_ database: AppDatabase) {
        self.database = database
        packagesChanged?(packages())
    }

    /// Runs after Clear History and Data has cleared Plain's own data: the app empties what the
    /// system holds for it (Spotlight, saved activities).
    public var didClearBrowsingData: @Sendable () async -> Void = {}

    /// A setting was saved here: the app hands it to its other windows' address bars.
    public var settingsSaved: ((BrowserSettings) -> Void)?

    private func runClearHook() async {
        await didClearBrowsingData()
    }

    /// The profiles the window has, for Clear History and Data.
    func attachProfiles(_ databases: ProfileDatabases, ids: @escaping () -> [ProfileID]) {
        profiles = (databases, ids)
    }

    /// History and favorites now show `id`'s, from `database` (nil while it opens: the sheets
    /// wait rather than show another profile's).
    func useProfile(_ id: ProfileID, database: AppDatabase?) {
        guard id != profile || database !== profileDatabase else { return }
        profile = id
        profileDatabase = id == Profile.defaultID ? nil : database
        favoritesModel = nil
        packagesChanged?(packages())
    }

    /// Reads the packages again if they were ever read (a return to the app: iCloud may have
    /// brought some). Off the main thread, like every read.
    func refreshPackages() {
        packagesModel?.model.refresh()
    }

    /// The window's profile's saved packages, read once when made; nil while its database opens.
    func packages() -> PackagesModel? {
        guard let database = activeDatabase else { return nil }
        if let packagesModel, packagesModel.database === database { return packagesModel.model }
        #if DEBUG
        let model = PackagesModel(store: Self.packagesStoreForCaptures(database))
        #else
        let model = PackagesModel(store: database)
        #endif
        packagesModel = (database, model)
        model.refresh()
        #if DEBUG
        Self.seedPackagesForCaptures(model)
        #endif
        return model
    }

    #if DEBUG
    /// `-PlainPackagesRenameFails`, isolated Debug runs only: every rename is refused, so captures
    /// show "Couldn't save.".
    private static func packagesStoreForCaptures(_ database: AppDatabase) -> any PackagesStoring {
        let arguments = ProcessInfo.processInfo.arguments
        guard TestIsolation.mode(for: arguments) != .off, arguments.contains("-PlainPackagesRenameFails") else { return database }
        return RenameRefusingStore(base: database)
    }

    /// `-PlainPackagesSeed <count>`, isolated Debug runs only: that many saved packages across
    /// the carriers, a few received, so captures show the place with one package and with many.
    private static func seedPackagesForCaptures(_ model: PackagesModel) {
        let arguments = ProcessInfo.processInfo.arguments
        guard TestIsolation.mode(for: arguments) != .off, let index = arguments.firstIndex(of: "-PlainPackagesSeed"),
              index + 1 < arguments.count, let count = Int(arguments[index + 1]), count > 0, model.packages.isEmpty else { return }
        let samples: [(String, PackageCarrier, String)] = [
            ("1Z999AA10123456784", .ups, "Speakers"), ("9400111899223197428490", .usps, "Book from Ana"),
            ("TBA123456789012", .amazon, "Phone case"), ("449044304137821", .fedex, "Desk lamp"),
            ("PQ4F6P0703673180128001A", .correos, "Sneakers"), ("1234567890", .dhl, "Coffee beans"),
            ("RB123456785GB", .post("GB"), "Birthday gift"),
        ]
        Task {
            for index in 0..<count {
                let (base, carrier, name) = samples[index % samples.count]
                let key = index < samples.count ? base : String(base.dropLast(2)) + String(format: "%02d", index)
                let code = PackageCode(range: NSRange(location: 0, length: key.utf16.count), written: key, key: key, carrier: carrier, isStrong: true)
                let label = index < samples.count ? name : "\(name) \(index / samples.count + 1)"
                guard let saved = await model.save(code, name: label) else { continue }
                if index % 5 == 4 { await model.setReceived(saved, true) }
            }
        }
    }
    #endif

    /// The window's import over its profile's data; nil while that is not open.
    ///
    /// One per window, whatever its profile: each import writes into the profile the window shows
    /// when Import is tapped (a running one keeps the database it started with).
    func makeImportModel() -> ImportModel? {
        guard activeDatabase != nil else { return nil }
        if let importModel {
            importModel.update(destination: importDestination())
            return importModel
        }
        let model = ImportModel(
            destination: importDestination(), offersSystemImport: BrowserDataImport.isAvailable,
            read: { try await ImportReader.read($0) },
            write: { [weak self] contents, source, progress in
                // Fixed as Import was tapped (`willImport`): the profile the screen named.
                guard let database = await self?.importTarget else { throw ImportFailure.unreadable }
                return try await BrowserImporter.run(contents, historySource: source, into: database, progress: progress)
            }
        )
        model.currentDestination = { [weak self] in
            self?.importDestination() ?? .init(profileName: nil, fromPrivateWindow: false)
        }
        model.willImport = { [weak self] in self?.importTarget = self?.activeDatabase }
        prepareImport(model)
        importModel = model
        return model
    }

    /// The window's profile's history and favorites.
    private var activeDatabase: AppDatabase? {
        profile == Profile.defaultID ? database : profileDatabase.flatMap { database != nil ? $0 : nil }
    }

    /// Every profile but Personal with its history database, read when a clear runs.
    private func otherProfileDatabases() async -> [(ProfileID, AppDatabase)] {
        guard let profiles else { return [] }
        return await profiles.databases.openDatabases(of: profiles.ids())
    }

    var isReady: Bool { activeDatabase != nil }

    /// Writes every visit the shell has queued; history reads and deletes wait for it, so a
    /// page just visited shows and a cleared visit can't land late.
    private var settleHistory: @MainActor @Sendable () async -> Void {
        { [addressBar] in await addressBar.flush() }
    }

    /// The default page appearance from outside Settings (the page's control, the suggestion;
    /// nil undoes a first pick), through the same owner and write queue as Settings itself: saved,
    /// applied here and handed to every other window, and an open (or later) Settings sheet shows it.
    func setDefaultPageAppearance(_ appearance: PageAppearance?) async {
        guard let model = makeSettingsModel() else { return }
        await model.setDefaultPageAppearance(appearance)
    }

    func makeSettingsModel() -> SettingsModel? {
        if let settingsModel { return settingsModel }
        guard let database else { return nil }
        let store = LiveSettingsStore(database: database) { [weak self, addressBar] settings in
            addressBar.apply(settings)
            self?.settingsSaved?(settings)
        }
        // Read when the clear runs: the model is kept, and the hook and the profiles may be set
        // after it was made.
        let clearer = LiveBrowsingDataClearer(
            database: database, settle: settleHistory,
            otherProfiles: { [weak self] in await self?.otherProfileDatabases() ?? [] },
            cleared: { [weak self] in await self?.runClearHook() }
        )
        let model = SettingsModel(store: store, clearer: clearer)
        settingsModel = model
        return model
    }

    func makeHistoryStore() -> ShellHistoryStore? {
        activeDatabase.map { ShellHistoryStore(database: $0, settle: settleHistory) }
    }

    #if os(iOS)
    /// Settings, with a single Done button.
    /// - Parameter isTabLayoutAvailable: a tab list fits here; otherwise Settings has no Tab
    ///   Layout row.
    ///   - passport: the account and the way to the Passport, for Settings' first row; nil where
    ///     Messages isn't wired.
    func settings(
        isTabLayoutAvailable: Bool = true, passport: SettingsPassport? = nil, mark: PlaceMarkRequest? = nil,
        onDone: @escaping () -> Void
    ) -> UIViewController? {
        guard let model = makeSettingsModel() else { return nil }
        model.isTabLayoutAvailable = isTabLayoutAvailable
        let view = SettingsView(
            model: model, importModel: makeImportModel(), privacyReport: makePrivacyReportStore(),
            autoFill: autoFillModel, passport: passport, mark: mark, onDone: onDone)
        return Self.sheet(view, identifier: "settingsSheet")
    }

    /// The suggestion bar's Add Card: the card editor alone, with the camera up where the device
    /// has one that reads text. `onSaved` gets the card once it is in the Keychain.
    func addCard(startsScanning: Bool, onSaved: @escaping (PaymentCard) -> Void) -> UIViewController? {
        guard let autoFillModel else { return nil }
        return Self.sheet(
            AutoFillAddCardSheet(model: autoFillModel, startsScanning: startsScanning, onSaved: onSaved),
            identifier: "autoFillAddCardSheet"
        )
    }

    /// The window's profile's Privacy Report, after the trackers the shell has queued are written.
    func makePrivacyReportStore() -> ShellPrivacyReportStore? {
        activeDatabase.map { ShellPrivacyReportStore(database: $0, settle: settleHistory) }
    }

    /// A page's Privacy Report; `showsLast30Days` is false in a private tab, which never shows them.
    func pagePrivacyReport(_ page: PageTrackersReport, showsLast30Days: Bool, onDone: @escaping () -> Void) -> UIViewController? {
        let model = showsLast30Days ? makePrivacyReportStore().map(PrivacyReportModel.init(store:)) : nil
        return Self.sheet(PagePrivacyReportView(page: page, model: model, onDone: onDone), identifier: "privacyReportSheet")
    }

    /// History. `onOpen` gets the page the user tapped.
    func history(onOpen: @escaping (URL) -> Void, onDone: @escaping () -> Void) -> UIViewController? {
        guard let store = makeHistoryStore() else { return nil }
        let model = HistoryModel(store: store)
        return Self.sheet(HistoryView(model: model, onOpen: onOpen, onDone: onDone), identifier: "historySheet")
    }

    /// History for the side pane: the same screen without Done (the pane has its own close).
    func historyPane(onOpen: @escaping (URL) -> Void) -> UIViewController? {
        guard let store = makeHistoryStore() else { return nil }
        let host = UIHostingController(rootView: HistoryView(model: HistoryModel(store: store), onOpen: onOpen, isInPane: true))
        host.view.backgroundColor = .clear
        host.view.accessibilityIdentifier = "sidePane.history"
        return host
    }

    /// The Packages sheet over the window's profile's packages, at a package's detail when
    /// `opening` names one; nil while the database opens.
    func packagesSheet(opening: String?, adding: PackageAddSeed? = nil, actions: PackagesActions, onDone: @escaping () -> Void) -> UIViewController? {
        guard let model = packages() else { return nil }
        return Self.sheet(
            PackagesView(model: model, opening: opening, adding: adding, actions: actions, onDone: onDone), identifier: "packagesSheet"
        )
    }

    /// The reading list of the window's profile. `onOpen` gets the page the user tapped (already
    /// marked read).
    func readingList(onOpen: @escaping (URL) -> Void, onDone: @escaping () -> Void) -> UIViewController? {
        guard let database = activeDatabase else { return nil }
        let model = ReadingListModel(store: database)
        readingListModel = model
        return Self.sheet(ReadingListView(model: model, onOpen: onOpen, onDone: onDone), identifier: "readingListSheet")
    }

    /// Pages kept from another app's share sheet reached the store: an open Reading List or
    /// Favorites sheet reads it again (each read waits for the edits already made there).
    func shareSavesArrived() {
        let lists = (readingListModel, favoritesModel)
        Task { @MainActor in
            await lists.0?.load()
            await lists.1?.load()
        }
    }

    /// The Favorites sheet: a tap opens a favorite; `startsEditing` opens it with the reorder
    /// handles showing.
    func favoritesEditor(
        startsEditing: Bool, onOpen: @escaping (URL) -> Void, onImport: (() -> Void)? = nil, onDone: @escaping () -> Void
    ) -> UIViewController? {
        guard let database = activeDatabase else { return nil }
        let model = favoritesModel ?? FavoritesModel(store: database)
        favoritesModel = model
        let view = FavoritesEditor(model: model, startsEditing: startsEditing, onOpen: onOpen, onImport: onImport, onDone: onDone)
        return Self.sheet(view, identifier: "favoritesSheet")
    }

    /// Import from Another Browser as a sheet of its own (the start screen, the empty Favorites
    /// sheet, the system's import), with what `received` holds when the system delivered data.
    func importSheet(onDone: @escaping () -> Void) -> UIViewController? {
        guard let model = makeImportModel() else { return nil }
        return Self.sheet(ImportView(model: model, isSheet: true, onDone: onDone), identifier: "importSheet")
    }

    /// Archived tabs. Restores and deletes go to the shell, which hands them to `TabStore`.
    /// - Parameter shown: whose archive; nil is the window's profile's.
    func archive(
        of shown: ProfileID? = nil,
        footer: String, onRestore: @escaping (ArchivedTab) -> Void, onDelete: @escaping ([TabID]) -> Void,
        onDone: @escaping () -> Void
    ) -> UIViewController? {
        guard let database, activeDatabase != nil else { return nil }
        let model = ArchiveModel(
            store: ProfileArchive(database: database, profile: shown ?? profile), onRestore: onRestore, onDelete: onDelete
        )
        archiveModel = model
        return Self.sheet(ArchiveView(model: model, footer: footer, onDone: onDone), identifier: "archiveSheet")
    }

    /// The archive changed (`EngineTabs.onArchiveChange`): Archived Tabs, when up, reads it again.
    func archiveChanged() {
        archiveModel?.archiveChanged()
    }

    /// Search Tabs over the switcher: the shown list's open tabs and, for a regular list, `shown`'s
    /// archive. Opens and restores go to the shell.
    func tabSearch(
        private isPrivate: Bool, of shown: ProfileID, openTabs: @escaping () -> [OpenTabSearch.Candidate],
        onOpen: @escaping (TabID) -> Void, onRestore: @escaping (ArchivedTab) -> Void, onDone: @escaping () -> Void
    ) -> (UIViewController, TabSearchModel)? {
        guard let database, activeDatabase != nil else { return nil }
        let model = TabSearchModel(
            isPrivate: isPrivate, openTabs: openTabs,
            archive: isPrivate ? nil : ProfileArchive(database: database, profile: shown),
            onOpen: onOpen, onRestore: onRestore
        )
        let controller = Self.sheet(TabSearchView(model: model, onDone: onDone), identifier: "tabSearchSheet")
        // Private: drawn dark (Night ground, light ink, a dark keyboard), as the private search sheet.
        if isPrivate { controller.overrideUserInterfaceStyle = .dark }
        return (controller, model)
    }

    /// Downloads in progress and finished ones, from the engine's coordinator.
    func downloads<Source: DownloadListSource>(source: Source, onDone: @escaping () -> Void) -> UIViewController {
        Self.sheet(DownloadsView(source: source, onDone: onDone), identifier: "downloadsSheet")
    }

    /// A form sheet: a page sheet in compact width (every screen is a list that wants the room),
    /// a centered card of the system's form size in a regular window (the Duo's inner screen, an
    /// iPad), never a phone sheet stretched across a wide screen.
    private static func sheet(_ view: some View, identifier: String) -> UIViewController {
        let host = UIHostingController(rootView: view)
        host.modalPresentationStyle = .formSheet
        host.view.accessibilityIdentifier = identifier
        return host
    }
    #endif
}

/// Settings storage that reports each successful save, so the browser applies it at once.
nonisolated struct LiveSettingsStore: SettingsStoring {
    let database: AppDatabase
    let saved: @MainActor @Sendable (BrowserSettings) -> Void

    func settings() async throws -> BrowserSettings {
        try await database.settings()
    }

    func saveSettings(_ settings: BrowserSettings) async throws {
        try await database.saveSettings(settings)
        await saved(settings)
    }

    func savedCustomSearchEngine() async throws -> SearchEngine? {
        try await database.savedCustomSearchEngine()
    }

    func updateSettings(_ change: @escaping @Sendable (inout BrowserSettings) -> Void) async throws -> BrowserSettings {
        let settings = try await database.updateSettings(change)
        await saved(settings)
        return settings
    }
}

/// History for the History screen: `AppDatabase`'s, after the visits the shell has queued are
/// written. Without that, a page visited a moment ago would be missing, and a visit still on its
/// way to the recorder could land after a delete and bring the page back.
nonisolated struct ShellHistoryStore: HistoryStoring {
    let database: AppDatabase
    let settle: @MainActor @Sendable () async -> Void

    func visits(matching query: String, limit: Int) async throws -> [HistoryVisit] {
        await settle()
        return try await database.visits(matching: query, limit: limit)
    }

    func deleteHistory(for url: URL) async throws {
        await settle()
        try await database.deleteHistory(for: url)
    }

    func clearHistory(since start: Date?) async throws {
        await settle()
        try await database.clearHistory(since: start)
    }
}

/// The Privacy Report's last 30 days of the window's profile, read off the main thread.
nonisolated struct ShellPrivacyReportStore: PrivacyReportStoring {
    let database: AppDatabase
    let settle: @MainActor @Sendable () async -> Void

    func privacyReport() async throws -> PrivacyReportSummary {
        await settle()
        return try await database.privacyReport()
    }
}

/// Settings > Clear History and Data: history (after the visits the shell has queued, through
/// the one history writer), cached site icons, every site's remembered choices (permissions,
/// desktop or mobile, zoom, blocking and cookie banners off, page appearance, pop-ups allowed;
/// docs/privacy.md), then every cookie, cache and storage entry in the website data store the web
/// views share, then what the system holds for Plain (`cleared`). Open tabs, favorites and the
/// reading list stay.
nonisolated struct LiveBrowsingDataClearer: BrowsingDataClearing {
    /// Posted on the main thread once the stored site choices are gone: the in-memory site stores
    /// and the content blocker empty themselves (`SiteStores`, `BrowserSession`), each behind its
    /// own queued writes, so no choice outlives its row.
    static let siteSettingsCleared = Notification.Name("plain.siteSettings.cleared")

    let database: AppDatabase
    let settle: @MainActor @Sendable () async -> Void
    /// Every profile but Personal, with its history database: they are cleared too.
    var otherProfiles: @MainActor @Sendable () async -> [(ProfileID, AppDatabase)] = { [] }
    var cleared: @Sendable () async -> Void = {}
    /// Messages' comment mentions on this phone (docs/research/comment-mentions-design.md §2.2):
    /// the delivery rows, the take-backs and the Remove My Name marks. Messages' own service.
    /// False when they could not be removed.
    var clearCommentMentions: @MainActor @Sendable () async -> Bool = {
        #if canImport(UIKit)
        return await MessagesEntry.service?.clearCommentMentions() ?? true
        #else
        return true
        #endif
    }

    /// The comment mentions Messages keeps could not be removed: the clear did not finish.
    struct CommentMentionsNotCleared: Error {}
    /// Where the clear's notices go (`siteSettingsCleared`, the site icons' pair): `.default` in
    /// the app; a test's own center, so its clear reaches only its own stores and icon services.
    var notices: NotificationCenter = .default

    func clearHistoryAndData() async throws {
        let notices = notices
        #if os(iOS)
        // Whatever happens, the icon services fetch again afterwards.
        defer {
            Task { @MainActor in notices.post(name: FaviconService.storedIconsCleared, object: nil) }
        }
        #endif
        #if os(iOS)
        // Before the rows go: an icon still being fetched is not written after the clear.
        await MainActor.run { notices.post(name: FaviconService.storedIconsWillClear, object: nil) }
        #endif
        await settle()
        let others = await otherProfiles()
        for history in [database] + others.map(\.1) {
            try await history.clearHistory(since: nil)
            try await history.clearFavicons()
        }
        // The site choices live in the main database only.
        try await database.clearSiteSettings()
        // Pop-ups' allowed sites live in the settings table (`SiteSettings.swift`).
        try await database.savePopupsAllowedSites([])
        await MainActor.run { notices.post(name: Self.siteSettingsCleared, object: nil) }
        #if os(iOS)
        await Self.removeWebsiteData(profiles: others.map(\.0))
        #endif
        // The hearts this phone filled in Site Comments.
        await CommentLikes.shared.erase()
        // The comment mentions Messages keeps for this phone: a failure fails the clear, as any
        // other part's does, so it is never reported done while they remain.
        guard await clearCommentMentions() else { throw CommentMentionsNotCleared() }
        await cleared()
    }

    #if os(iOS)
    /// The stores the tabs use (`AppWebsiteData`): Personal's and each profile's. In an isolated
    /// test run those are throwaway stores, so clearing never reaches the owner's cookies and
    /// logins.
    @MainActor
    private static func removeWebsiteData(profiles: [ProfileID]) async {
        await AppWebsiteData.removeAllData(profiles: profiles)
    }
    #endif
}

/// The archive screen's rows: the window's profile's archived tabs only.
nonisolated struct ProfileArchive: ArchiveStoring {
    let database: AppDatabase
    let profile: ProfileID

    func archivedTabs(matching query: String, limit: Int) async throws -> [ArchivedTab] {
        try await database.searchArchivedTabs(query, profile: profile, limit: limit)
    }
}

#if DEBUG
/// The profile's packages with every rename refused (`-PlainPackagesRenameFails`).
private nonisolated struct RenameRefusingStore: PackagesStoring {
    struct Refused: Error {}
    let base: AppDatabase

    func savePackage(
        key: String, code: String, carrier: PackageCarrier, name: String, sourceURL: URL?, sourceTitle: String?, at date: Date
    ) async throws -> SavedPackage {
        try await base.savePackage(key: key, code: code, carrier: carrier, name: name, sourceURL: sourceURL, sourceTitle: sourceTitle, at: date)
    }
    func packages(limit: Int) async throws -> [SavedPackage] { try await base.packages(limit: limit) }
    func renamePackage(id: Int64, name: String) async throws { throw Refused() }
    func setPackageReceived(id: Int64, at date: Date?) async throws { try await base.setPackageReceived(id: id, at: date) }
    func removePackage(id: Int64) async throws { try await base.removePackage(id: id) }
    func pruneReceivedPackages(before date: Date) async throws -> [String] { try await base.pruneReceivedPackages(before: date) }
}
#endif
