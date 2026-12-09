import BrowserCore
import Foundation
@testable import Storage
import PlainSQLite
import Testing

@Suite struct SiteSettingsTests {
    @Test func permissionsAreRememberedPerSiteAndPermission() async throws {
        let database = try AppDatabase.inMemory()
        #expect(try await database.sitePermission("camera", forSite: "https://a.example") == nil)
        try await database.setSitePermission(true, "camera", forSite: "https://a.example")
        try await database.setSitePermission(false, "microphone", forSite: "https://a.example")
        #expect(try await database.sitePermission("camera", forSite: "https://a.example") == true)
        #expect(try await database.sitePermission("microphone", forSite: "https://a.example") == false)
        #expect(try await database.sitePermission("camera", forSite: "https://b.example") == nil)
        // A second answer replaces the first.
        try await database.setSitePermission(false, "camera", forSite: "https://a.example")
        #expect(try await database.sitePermission("camera", forSite: "https://a.example") == false)
    }

    /// Site Settings reads every answer of one site in one query.
    @Test func everyAnswerOfASite() async throws {
        let database = try AppDatabase.inMemory()
        #expect(try await database.sitePermissions(forSite: "https://a.example").isEmpty)
        try await database.setSitePermission(true, "camera", forSite: "https://a.example")
        try await database.setSitePermission(false, "location", forSite: "https://a.example")
        try await database.setSitePermission(true, "microphone", forSite: "https://b.example")
        #expect(try await database.sitePermissions(forSite: "https://a.example") == ["camera": true, "location": false])
        #expect(try await database.sitePermissions(forSite: "https://b.example") == ["microphone": true])
    }

    @Test func contentModesSetReplaceAndForget() async throws {
        let database = try AppDatabase.inMemory()
        #expect(try await database.siteContentModes().isEmpty)
        try await database.setSiteContentMode("desktop", forSite: "a.example")
        try await database.setSiteContentMode("mobile", forSite: "b.example")
        try await database.setSiteContentMode("mobile", forSite: "a.example")
        #expect(try await database.siteContentModes() == ["a.example": "mobile", "b.example": "mobile"])
        try await database.setSiteContentMode(nil, forSite: "a.example")
        #expect(try await database.siteContentModes() == ["b.example": "mobile"])
    }

    @Test func pageZoomsSetReplaceAndForget() async throws {
        let database = try AppDatabase.inMemory()
        #expect(try await database.sitePageZooms().isEmpty)
        try await database.setSitePageZoom(1.25, forSite: "a.example")
        try await database.setSitePageZoom(0.85, forSite: "b.example")
        try await database.setSitePageZoom(1.5, forSite: "a.example")
        #expect(try await database.sitePageZooms() == ["a.example": 1.5, "b.example": 0.85])
        try await database.setSitePageZoom(nil, forSite: "a.example")
        #expect(try await database.sitePageZooms() == ["b.example": 0.85])
    }

    @Test func blockingAllowListSavesWhole() async throws {
        let database = try AppDatabase.inMemory()
        #expect(try await database.blockingAllowList().isEmpty)
        try await database.saveBlockingAllowList(["a.example", "b.example"])
        #expect(try await database.blockingAllowList() == ["a.example", "b.example"])
        try await database.saveBlockingAllowList(["b.example"])
        #expect(try await database.blockingAllowList() == ["b.example"])
    }

    @Test func openedBlockedPagesSaveWhole() async throws {
        let database = try AppDatabase.inMemory()
        #expect(try await database.openedBlockedPages().isEmpty)
        try await database.saveOpenedBlockedPages(["a.example", "b.example"])
        #expect(try await database.openedBlockedPages() == ["a.example", "b.example"])
        try await database.saveOpenedBlockedPages([])
        #expect(try await database.openedBlockedPages().isEmpty)
        // Kept apart from the browser settings in the same table.
        #expect(try await database.settings() == .defaults)
    }

    @Test func popupsAllowedSitesSaveWholeApartFromPagesOpenedAnyway() async throws {
        let database = try AppDatabase.inMemory()
        #expect(try await database.popupsAllowedSites().isEmpty)
        try await database.savePopupsAllowedSites(["a.example", "b.example"])
        try await database.saveOpenedBlockedPages(["c.example"])
        #expect(try await database.popupsAllowedSites() == ["a.example", "b.example"])
        #expect(try await database.openedBlockedPages() == ["c.example"])
        try await database.savePopupsAllowedSites([])
        #expect(try await database.popupsAllowedSites().isEmpty)
        #expect(try await database.settings() == .defaults)
    }

    @Test func sitePageAppearancesAreRemembered() async throws {
        let database = try AppDatabase.inMemory()
        #expect(try await database.sitePageAppearances().isEmpty)
        try await database.setPageAppearance(.off, forSite: "a.example")
        try await database.setPageAppearance(.dark, forSite: "b.example")
        try await database.setPageAppearance(.light, forSite: "a.example")
        #expect(try await database.sitePageAppearances() == ["a.example": .light, "b.example": .dark])
        try await database.setPageAppearance(nil, forSite: "a.example")
        #expect(try await database.sitePageAppearances() == ["b.example": .dark])
    }

    @Test func cookieBannersOffSitesAreRemembered() async throws {
        let database = try AppDatabase.inMemory()
        #expect(try await database.cookieBannersOffSites().isEmpty)
        try await database.setCookieBannersOff(true, forSite: "a.example")
        try await database.setCookieBannersOff(true, forSite: "a.example")
        try await database.setCookieBannersOff(true, forSite: "b.example")
        #expect(try await database.cookieBannersOffSites() == ["a.example", "b.example"])
        try await database.setCookieBannersOff(false, forSite: "a.example")
        #expect(try await database.cookieBannersOffSites() == ["b.example"])
    }

    @Test func hiddenItemsAreRememberedPerSite() async throws {
        let database = try AppDatabase.inMemory()
        #expect(try await database.siteHiddenItems().isEmpty)
        try await database.setSiteHiddenItems(["#ad", ".promo > aside"], forSite: "a.example", changed: 10)
        try await database.setSiteHiddenItems(["#banner"], forSite: "b.example", changed: 11)
        var stored = try await database.siteHiddenItems()
        #expect(stored["a.example"]?.selectors == ["#ad", ".promo > aside"], "kept in the order hidden")
        #expect(stored["a.example"]?.changed == 10)
        // A second list replaces the first; an empty one forgets the site.
        try await database.setSiteHiddenItems(["#ad"], forSite: "a.example", changed: 12)
        try await database.setSiteHiddenItems([], forSite: "b.example", changed: 13)
        stored = try await database.siteHiddenItems()
        #expect(stored.count == 1)
        #expect(stored["a.example"]?.selectors == ["#ad"])
        try await database.clearSiteSettings()
        #expect(try await database.siteHiddenItems().isEmpty, "Clear History and Data forgets them")
    }

    /// An updater's database (v15) migrates with an empty table; nothing else changes.
    @Test func hiddenItemsMigrateFromTheLastRelease() async throws {
        let queue = try InMemoryDatabase()
        try AppDatabase.migrator.migrate(queue, upTo: "v15.closedSplitFocus")
        try queue.bootstrapWrite { db in
            try db.execute(sql: "INSERT INTO cookieBannersOff (site) VALUES ('kept.example')")
        }
        try AppDatabase.migrator.migrate(queue)
        let (count, kept) = try queue.bootstrapRead { db in
            (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM siteHiddenItems") ?? -1,
             try String.fetchAll(db, sql: "SELECT site FROM cookieBannersOff"))
        }
        #expect(count == 0)
        #expect(kept == ["kept.example"])
    }

    /// Clear History and Data forgets every site's choices; a partial clear only its kinds.
    @Test func clearingForgetsEverySitesChoices() async throws {
        let database = try AppDatabase.inMemory()
        try await database.setSitePermission(false, "location", forSite: "https://a.example")
        try await database.setSiteContentMode("desktop", forSite: "a.example")
        try await database.setSitePageZoom(1.25, forSite: "a.example")
        try await database.saveBlockingAllowList(["a.example"])
        try await database.setPageAppearance(.dark, forSite: "a.example")
        try await database.setCookieBannersOff(true, forSite: "a.example")

        try await database.clearSiteSettings([.pageZooms])
        #expect(try await database.sitePageZooms().isEmpty)
        #expect(try await database.siteContentModes() == ["a.example": "desktop"], "only the kind asked for")

        try await database.clearSiteSettings()
        #expect(try await database.sitePermissions(forSite: "https://a.example").isEmpty)
        #expect(try await database.siteContentModes().isEmpty)
        #expect(try await database.blockingAllowList().isEmpty)
        #expect(try await database.sitePageAppearances().isEmpty)
        #expect(try await database.cookieBannersOffSites().isEmpty)
        // A choice made after the clear is kept as usual.
        try await database.setCookieBannersOff(true, forSite: "b.example")
        #expect(try await database.cookieBannersOffSites() == ["b.example"])
    }

    /// The race: the user answers (the mark is read), Clear History and Data deletes the rows,
    /// then the answer's write arrives. It is dropped inside the write; an answer given after the
    /// clear is kept. A partial clear without permissions moves no mark.
    @Test func anAnswerGivenBeforeAClearNeverLandsAfterItsDelete() async throws {
        let database = try AppDatabase.inMemory()
        let site = "https://a.example"
        let answered = database.sitePermissionClears
        try await database.clearSiteSettings()
        try await database.setSitePermissions(true, ["camera", "microphone"], forSite: site, ifNotClearedSince: answered)
        #expect(try await database.sitePermissions(forSite: site).isEmpty, "the answer from before the clear is gone")

        let after = database.sitePermissionClears
        #expect(after == answered + 1)
        try await database.setSitePermissions(false, ["camera", "microphone"], forSite: site, ifNotClearedSince: after)
        #expect(try await database.sitePermissions(forSite: site) == ["camera": false, "microphone": false])

        try await database.clearSiteSettings([.pageZooms])
        #expect(database.sitePermissionClears == after, "a clear that keeps the answers moves no mark")
    }
}
