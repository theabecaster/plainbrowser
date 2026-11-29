#if canImport(UIKit)
import BrowserCore
import Foundation
@testable import ShellUI
import Storage
import Testing
import WebEngine

/// Clear History and Data takes every site's remembered choices with it (docs/privacy.md): the
/// rows in Storage and what the in-memory site stores answer from.
@MainActor @Suite(.serialized) struct SiteSettingsClearTests {
    @Test func clearHistoryAndDataForgetsSiteChoicesInStorageAndMemory() async throws {
        let database = try AppDatabase.inMemory()
        let provider: DatabaseProvider = { database }
        let contentModes = StorageSiteContentModeStore(database: provider)
        let zooms = StorageSitePageZoomStore(database: provider)
        let cookies = StorageSiteCookieBannersStore(database: provider)
        let suite = "plain-site-clear-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let appearances = StoragePageAppearanceStore(database: provider, defaults: defaults)
        await contentModes.load()
        await zooms.load()
        await cookies.load()
        _ = await appearances.load()

        contentModes.setContentMode(.desktop, forSite: "a.example")
        zooms.setPageZoom(1.5, forSite: "a.example")
        cookies.setCookieBannersOff(true, forSite: "a.example")
        appearances.setDefault(.dark)
        appearances.setAppearance(.off, forSite: "a.example")
        try await database.setSitePermission(false, "location", forSite: "https://a.example")
        try await database.saveBlockingAllowList(["a.example"])

        let clearer = LiveBrowsingDataClearer(database: database, settle: {})
        try await clearer.clearHistoryAndData()

        #expect(contentModes.contentMode(forSite: "a.example") == nil)
        #expect(zooms.pageZoom(forSite: "a.example") == nil)
        #expect(cookies.offSites.isEmpty)
        #expect(appearances.choices.sites.isEmpty)
        #expect(appearances.choices.defaultAppearance == .dark, "the default is a setting and stays")

        // The stores' queued writes landed before their own clear: nothing comes back.
        // (In-memory writes take well under this.)
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await database.siteContentModes().isEmpty)
        #expect(try await database.sitePageZooms().isEmpty)
        #expect(try await database.cookieBannersOffSites().isEmpty)
        #expect(try await database.sitePageAppearances().isEmpty)
        #expect(try await database.sitePermissions(forSite: "https://a.example").isEmpty)
        #expect(try await database.blockingAllowList().isEmpty)

        // A choice after the clear is remembered as usual.
        cookies.setCookieBannersOff(true, forSite: "b.example")
        #expect(cookies.offSites == ["b.example"])
    }
}
#endif
