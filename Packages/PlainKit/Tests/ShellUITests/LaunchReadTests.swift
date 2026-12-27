import BrowserCore
import ContentBlocking
import Foundation
import PlainSQLite
@testable import ShellUI
@testable import Storage
import Testing
import WebEngine

/// A launch read that fails never stands for "nothing chosen" (`LaunchRead`): each store that
/// reads what the person keeps at launch stays unloaded, and what they chose applies once the
/// read goes again. The read fails here because its table is away for the first try.
@MainActor @Suite struct LaunchReadTests {
    /// Moves `table` away, so every read of it fails, until `bringBack` runs.
    private func moveAway(_ table: String, in database: AppDatabase) async throws {
        try await database.writer.write { db in try db.execute(sql: "ALTER TABLE \"\(table)\" RENAME TO \"\(table)_away\"") }
    }

    private func bringBack(_ table: String, in database: AppDatabase) async throws {
        try await database.writer.write { db in try db.execute(sql: "ALTER TABLE \"\(table)_away\" RENAME TO \"\(table)\"") }
    }

    @Test func aContentModeReadThatFailsGoesAgain() async throws {
        let database = try AppDatabase.inMemory()
        try await database.setSiteContentMode(ContentMode.desktop.rawValue, forSite: "a.example")
        try await moveAway(Schema.siteContentMode, in: database)
        let store = StorageSiteContentModeStore(database: { database }, notices: NotificationCenter())
        await store.load()
        #expect(store.contentMode(forSite: "a.example") == nil, "not read yet")
        // A choice made while the store is unread wins over the stored one.
        store.setContentMode(.mobile, forSite: "b.example")
        try await bringBack(Schema.siteContentMode, in: database)
        await store.readsFinished()
        #expect(store.contentMode(forSite: "a.example") == .desktop, "the stored choice applies after the retry")
        #expect(store.contentMode(forSite: "b.example") == .mobile)
        await store.writesFinished()
    }

    /// A reset made while the store is unread (back to the default, nil) is an edit too: the
    /// stored choice the read brings back does not return over it. (A nil `ContentMode?` set into
    /// the edits map is kept as `.some(nil)`, so this already held; the test keeps it so.)
    @Test func aResetWhileUnreadWinsOverTheStoredChoice() async throws {
        let database = try AppDatabase.inMemory()
        try await database.setSiteContentMode(ContentMode.desktop.rawValue, forSite: "a.example")
        try await moveAway(Schema.siteContentMode, in: database)
        let store = StorageSiteContentModeStore(database: { database }, notices: NotificationCenter())
        await store.load()
        store.setContentMode(nil, forSite: "a.example")
        await store.writesFinished()
        try await bringBack(Schema.siteContentMode, in: database)
        await store.readsFinished()
        #expect(store.contentMode(forSite: "a.example") == nil, "the reset stands over the stored desktop choice")
    }

    /// Private tabs read through the regular list: a read that went again later reaches them too,
    /// not only the regular store (the app wires `whenLoaded` to `CookieBanners.storedSitesDidLoad`).
    @Test func aRetriedCookieBannersReadReachesPrivateTabs() async throws {
        let database = try AppDatabase.inMemory()
        try await database.setCookieBannersOff(true, forSite: "a.example")
        try await moveAway(Schema.cookieBannersOff, in: database)
        let store = StorageSiteCookieBannersStore(database: { database }, notices: NotificationCenter())
        let banners = CookieBanners(store: store)
        store.whenLoaded { [weak banners] in banners?.storedSitesDidLoad() }
        await store.load()
        let page = URL(string: "https://a.example/")
        #expect(!banners.isOff(for: page, isPrivate: true), "not read yet")
        try await bringBack(Schema.cookieBannersOff, in: database)
        await store.readsFinished()
        #expect(banners.isOff(for: page, isPrivate: false))
        #expect(banners.isOff(for: page, isPrivate: true), "a private tab sees the stored choice after the retry")
    }

    @Test func aZoomReadThatFailsGoesAgain() async throws {
        let database = try AppDatabase.inMemory()
        try await database.setSitePageZoom(1.25, forSite: "a.example")
        try await moveAway(Schema.sitePageZoom, in: database)
        let store = StorageSitePageZoomStore(database: { database }, notices: NotificationCenter())
        await store.load()
        #expect(store.pageZoom(forSite: "a.example") == nil, "not read yet")
        try await bringBack(Schema.sitePageZoom, in: database)
        await store.readsFinished()
        #expect(store.pageZoom(forSite: "a.example") == 1.25, "the stored zoom applies after the retry")
    }

    @Test func aCookieBannersReadThatFailsGoesAgain() async throws {
        let database = try AppDatabase.inMemory()
        try await database.setCookieBannersOff(true, forSite: "a.example")
        try await moveAway(Schema.cookieBannersOff, in: database)
        let store = StorageSiteCookieBannersStore(database: { database }, notices: NotificationCenter())
        await store.load()
        #expect(store.offSites.isEmpty, "not read yet")
        try await bringBack(Schema.cookieBannersOff, in: database)
        await store.readsFinished()
        #expect(store.offSites == ["a.example"], "the stored choice applies after the retry")
    }

    @Test func anAppearanceReadThatFailsGoesAgain() async throws {
        let database = try AppDatabase.inMemory()
        let suite = "plain-launch-read-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try await database.setPageAppearance(.off, forSite: "a.example")
        try await moveAway(Schema.sitePageAppearance, in: database)
        let store = StoragePageAppearanceStore(database: { database }, defaults: defaults, notices: NotificationCenter())
        var changes = 0
        store.observe { changes += 1 }
        _ = await store.load()
        #expect(store.choices.sites.isEmpty, "not read yet")
        try await bringBack(Schema.sitePageAppearance, in: database)
        await store.readsFinished()
        #expect(store.choices.sites == ["a.example": .off], "the stored choice applies after the retry")
        #expect(changes == 1, "the pools hear of it")
    }

    @Test func aHiddenItemsReadThatFailsGoesAgain() async throws {
        let database = try AppDatabase.inMemory()
        let suite = "plain-launch-read-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try await database.setSiteHiddenItems(["#promo"], forSite: "a.example", changed: 1)
        try await moveAway(Schema.siteHiddenItems, in: database)
        let store = StorageHiddenItemsStore(database: { database }, defaults: defaults, notices: NotificationCenter())
        await store.load()
        #expect(store.choices.sites.isEmpty, "not read yet")
        try await bringBack(Schema.siteHiddenItems, in: database)
        await store.readsFinished()
        #expect(store.choices.sites == ["a.example": ["#promo"]], "the stored items apply after the retry")
    }

    @Test func aPopupsReadThatFailsGoesAgain() async throws {
        let database = try AppDatabase.inMemory()
        try await database.savePopupsAllowedSites(["a.example"])
        try await moveAway(Schema.setting, in: database)
        let store = StorageSitePopupStore(database: { database }, notices: NotificationCenter())
        await store.load()
        #expect(store.allowedSites.isEmpty, "not read yet")
        try await bringBack(Schema.setting, in: database)
        await store.readsFinished()
        #expect(store.allowedSites == ["a.example"], "the stored choice applies after the retry")
    }

    @Test func aSettingsReadThatFailsGoesAgain() async throws {
        let database = try AppDatabase.inMemory()
        var saved = BrowserSettings.defaults
        saved.archiveAfter = .never
        try await database.saveSettings(saved)
        try await moveAway(Schema.setting, in: database)
        let data = LiveAddressBarData()
        await data.attach(database)
        #expect(data.archiveAfter == nil, "unread: the shell keeps what launch had")
        try await bringBack(Schema.setting, in: database)
        await data.settingsReadFinished()
        #expect(data.archiveAfter == ArchiveAfter.never, "the saved setting applies after the retry")
    }

    /// A database as 1.0 leaves it, archiving after a day. Off the main thread, as every open is.
    @concurrent private nonisolated static func leaveDatabaseOf10(at url: URL) async throws {
        let flags = SyncFlags()
        let old = try DatabasePool(path: url.path, label: "1.0") { db in flags.register(in: db) }
        try AppDatabase.migrator.migrate(old, upTo: "v19.downloadFileNumber")
        try old.bootstrapWrite { db in
            try db.execute(sql: "INSERT INTO setting (key, value) VALUES ('archiveAfter', 'oneDay'), ('archiveDayApplied', '1')")
        }
    }

    /// The first start after the update from 1.0: the shell has no archive interval, so runs no
    /// pass, until it read the updated database, and that already says a week. A tab idle for
    /// three days stays open; by 1.0's saved day it would have gone.
    @Test func theFirstPassAfterTheUpdateGoesByTheWeek() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-first-pass-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "Plain.sqlite")
        try await Self.leaveDatabaseOf10(at: url)
        let data = LiveAddressBarData()
        var seen: [ArchiveAfter?] = []
        data.observeSettings { seen.append(data.archiveAfter) }
        #expect(data.archiveAfter == nil, "no pass before the settings are read")
        await data.attach(try await AppDatabase.open(at: url))
        #expect(seen == [.oneWeek], "the shell never sees the old day")
        let setting = try #require(data.archiveAfter)
        let now = Date()
        #expect(!setting.isDue(lastActive: now.addingTimeInterval(-3 * 86_400), now: now))
        #expect(setting.isDue(lastActive: now.addingTimeInterval(-8 * 86_400), now: now))
    }

    /// The retry comes on its own after a rest, with no later load.
    @Test(.timeLimit(.minutes(1))) func aFailedReadGoesAgainOnItsOwn() async throws {
        let database = try AppDatabase.inMemory()
        try await database.setSitePageZoom(1.25, forSite: "a.example")
        try await moveAway(Schema.sitePageZoom, in: database)
        let read = LaunchRead("test.read", retryDelay: .milliseconds(20))
        let (worked, signal) = AsyncStream<Void>.makeStream()
        var zoom: Double?
        var tries = 0
        await read.run {
            tries += 1
            zoom = try await database.sitePageZooms()["a.example"]
            signal.yield()
        }
        // The rest is short here: a retry may already have failed again by now.
        #expect(zoom == nil && tries >= 1)
        try await bringBack(Schema.sitePageZoom, in: database)
        // Nothing here reads again: only the rest's retry can end this wait.
        for await _ in worked { break }
        #expect(zoom == 1.25, "read again after the rest")
        #expect(tries >= 2)
    }
}
