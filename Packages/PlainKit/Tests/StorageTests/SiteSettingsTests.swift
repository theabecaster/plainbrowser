import BrowserCore
import Foundation
@testable import Storage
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
}
