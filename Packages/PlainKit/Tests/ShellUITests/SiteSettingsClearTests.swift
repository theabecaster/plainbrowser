import BrowserCore
import Foundation
import PlainSQLite
@testable import ShellUI
@testable import Storage
import Testing
import WebEngine

/// Each store answers from memory and keeps its choices in Storage across a relaunch; Clear History
/// and Data takes the rows and what the in-memory stores answer from (docs/privacy.md).
@MainActor @Suite(.serialized) struct SiteSettingsClearTests {
    @MainActor private struct Stores {
        let contentModes: StorageSiteContentModeStore
        let zooms: StorageSitePageZoomStore
        let cookies: StorageSiteCookieBannersStore
        let appearances: StoragePageAppearanceStore
        let hiddenItems: StorageHiddenItemsStore
        let popups: StorageSitePopupStore

        /// The test's own center, shared with its clearer, so a clear in one test never empties
        /// another's stores.
        init(_ database: AppDatabase, defaults: UserDefaults, notices: NotificationCenter) {
            let provider: DatabaseProvider = { database }
            contentModes = StorageSiteContentModeStore(database: provider, notices: notices)
            zooms = StorageSitePageZoomStore(database: provider, notices: notices)
            cookies = StorageSiteCookieBannersStore(database: provider, notices: notices)
            appearances = StoragePageAppearanceStore(database: provider, defaults: defaults, notices: notices)
            hiddenItems = StorageHiddenItemsStore(database: provider, defaults: defaults, notices: notices)
            popups = StorageSitePopupStore(database: provider, notices: notices)
        }

        func load() async {
            await contentModes.load()
            await zooms.load()
            await cookies.load()
            _ = await appearances.load()
            await hiddenItems.load()
            await popups.load()
        }

        func writesFinished() async {
            await contentModes.writesFinished()
            await zooms.writesFinished()
            await cookies.writesFinished()
            await appearances.writesFinished()
            await hiddenItems.writesFinished()
            await popups.writesFinished()
        }
    }

    /// The test's own suite (the stores' launch copies), removed after.
    private func withDefaults(_ body: @MainActor (UserDefaults) async throws -> Void) async throws {
        let suite = "plain-site-clear-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try await body(defaults)
    }

    @Test func choicesAreRememberedAcrossARelaunch() async throws {
        let database = try AppDatabase.inMemory()
        try await withDefaults { defaults in
            let notices = NotificationCenter()
            let first = Stores(database, defaults: defaults, notices: notices)
            await first.load()
            first.contentModes.setContentMode(.desktop, forSite: "a.example")
            first.zooms.setPageZoom(1.25, forSite: "a.example")
            first.zooms.setPageZoom(0.9, forSite: "b.example")
            first.cookies.setCookieBannersOff(true, forSite: "a.example")
            first.appearances.setAppearance(.off, forSite: "a.example")
            first.hiddenItems.setItems(["#promo"], forSite: "a.example")
            first.popups.setPopupsAllowed(true, forSite: "a.example")
            first.popups.setPopupsAllowed(true, forSite: "c.example")
            first.popups.setPopupsAllowed(false, forSite: "c.example")
            await first.writesFinished()

            // The next launch reads Storage only.
            defaults.removeObject(forKey: StoragePageAppearanceStore.launchKey)
            defaults.removeObject(forKey: StorageHiddenItemsStore.launchKey)
            let next = Stores(database, defaults: defaults, notices: notices)
            // A choice made before the stored ones arrive wins over them.
            next.zooms.setPageZoom(1.5, forSite: "b.example")
            next.popups.setPopupsAllowed(true, forSite: "b.example")
            await next.load()
            #expect(next.popups.allowedSites == ["a.example", "b.example"], "the stored one and the one made before the load")
            #expect(next.contentModes.contentMode(forSite: "a.example") == .desktop)
            #expect(next.zooms.pageZoom(forSite: "a.example") == 1.25)
            #expect(next.zooms.pageZoom(forSite: "b.example") == 1.5)
            #expect(next.cookies.offSites == ["a.example"])
            #expect(next.appearances.choices.sites == ["a.example": .off])
            #expect(next.hiddenItems.choices.sites == ["a.example": ["#promo"]])
            #expect(next.contentModes.contentMode(forSite: "b.example") == nil)
        }
    }

    @Test func clearHistoryAndDataForgetsSiteChoicesInStorageAndMemory() async throws {
        let database = try AppDatabase.inMemory()
        try await withDefaults { defaults in
            let notices = NotificationCenter()
            let stores = Stores(database, defaults: defaults, notices: notices)
            await stores.load()

            stores.contentModes.setContentMode(.desktop, forSite: "a.example")
            stores.zooms.setPageZoom(1.5, forSite: "a.example")
            stores.cookies.setCookieBannersOff(true, forSite: "a.example")
            stores.appearances.setDefault(.dark)
            stores.appearances.setAppearance(.off, forSite: "a.example")
            stores.hiddenItems.setItems(["#promo"], forSite: "a.example")
            stores.popups.setPopupsAllowed(true, forSite: "a.example")
            try await database.setSitePermission(false, "location", forSite: "https://a.example")
            try await database.saveBlockingAllowList(["a.example"])

            let clearer = LiveBrowsingDataClearer(database: database, settle: {}, notices: notices)
            try await clearer.clearHistoryAndData()

            #expect(stores.contentModes.contentMode(forSite: "a.example") == nil)
            #expect(stores.zooms.pageZoom(forSite: "a.example") == nil)
            #expect(stores.cookies.offSites.isEmpty)
            #expect(stores.appearances.choices.sites.isEmpty)
            #expect(stores.appearances.choices.defaultAppearance == .dark, "the default is a setting and stays")
            #expect(stores.hiddenItems.choices.sites.isEmpty)
            #expect(!stores.popups.popupsAllowed(forSite: "a.example"))

            // The stores' queued writes landed before their own clear.
            await stores.writesFinished()
            #expect(try await database.siteContentModes().isEmpty)
            #expect(try await database.sitePageZooms().isEmpty)
            #expect(try await database.cookieBannersOffSites().isEmpty)
            #expect(try await database.sitePageAppearances().isEmpty)
            #expect(try await database.siteHiddenItems().isEmpty)
            #expect(try await database.popupsAllowedSites().isEmpty)
            #expect(try await database.sitePermissions(forSite: "https://a.example").isEmpty)
            #expect(try await database.blockingAllowList().isEmpty)

            let next = Stores(database, defaults: defaults, notices: notices)
            await next.load()
            #expect(next.zooms.pageZoom(forSite: "a.example") == nil)
            #expect(next.appearances.choices.sites.isEmpty)
            #expect(next.hiddenItems.choices.sites.isEmpty)
            #expect(next.popups.allowedSites.isEmpty)

            stores.cookies.setCookieBannersOff(true, forSite: "b.example")
            #expect(stores.cookies.offSites == ["b.example"])
        }
    }

    /// Settings' clear, and History's with any time range.
    @Test func everyClearDropsTheSiteTheDarkPagesCardWasLeftOn() async throws {
        let database = try AppDatabase.inMemory()
        try await withDefaults { defaults in
            let suggestions = DarkPagesSuggestionStore(defaults: defaults)
            let history = ShellHistoryStore(database: database, settle: {}, suggestions: suggestions)
            var clearer = LiveBrowsingDataClearer(database: database, settle: {}, notices: NotificationCenter())
            clearer.suggestions = suggestions
            clearer.clearCommentMentions = { true }

            for start in [Date.now.addingTimeInterval(-3_600), nil] {
                suggestions.state = .ignored(site: "a.example", session: 2)
                try await history.clearHistory(since: start)
                #expect(suggestions.state == .ignored(site: "", session: 2))
            }
            suggestions.state = .ignored(site: "a.example", session: 2)
            try await clearer.clearHistoryAndData()
            #expect(suggestions.state == .ignored(site: "", session: 2))

            suggestions.state = .declined
            try await history.clearHistory(since: nil)
            try await clearer.clearHistoryAndData()
            #expect(suggestions.state == .declined, "an answer is not browsing")

            suggestions.state = .ignored(site: "a.example", session: 2)
            try await database.writer.write { db in try db.execute(sql: "DROP TABLE \"\(Schema.favicon)\"") }
            await #expect(throws: (any Error).self) { try await clearer.clearHistoryAndData() }
            #expect(suggestions.state == .ignored(site: "", session: 2), "a clear that failed after the history went")
        }
    }

    /// The choice stays in memory and is written once Storage takes writes again (`ChoiceWrites`).
    @Test func aPopupChoiceThatFailsToWriteGoesAgain() async throws {
        let database = try AppDatabase.inMemory()
        let store = StorageSitePopupStore(database: { database }, notices: NotificationCenter())
        await store.load()
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TEMP TRIGGER fail_setting BEFORE INSERT ON main.setting BEGIN SELECT RAISE(ABORT, 'injected write failure'); END")
        }
        store.setPopupsAllowed(true, forSite: "a.example")
        await store.writesFinished()
        #expect(store.popupsAllowed(forSite: "a.example"), "the choice holds for this launch")
        #expect(try await database.popupsAllowedSites().isEmpty)

        try await database.writer.write { db in try db.execute(sql: "DROP TRIGGER temp.fail_setting") }
        await store.writesFinished()
        #expect(try await database.popupsAllowedSites() == ["a.example"])
    }
}
