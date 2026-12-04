import BrowserCore
import Foundation
@testable import Storage
import Testing

/// Every per-site choice: permissions, content mode, zoom, blocking, appearance, cookie banners,
/// hidden items, and Clear History and Data's clearing.
@Suite struct SiteSettingsScenarios {
    @Test func siteSettings() async throws {
        let run = try ScenarioRun("SiteSettings")
        run.witness("INSERT INTO sitePageZoom (site, zoom) VALUES (?, ?)", parameter: 2, .cell(table: "sitePageZoom", column: "zoom", key: [("site", 1)]))
        let db = run.database, i = run.inputs
        let site = i.text("a.example"), other = i.text("b.example")
        try await run.step("sitePermission() none") { try await db.sitePermission(i.text("camera"), forSite: site) }
        try await run.step("setSitePermission(camera)") { try await db.setSitePermission(true, i.text("camera"), forSite: site) }
        try await run.step("setSitePermissions(mic, geo) denied") {
            try await db.setSitePermissions(false, [i.text("microphone"), i.text("geolocation")], forSite: site)
        }
        try await run.step("setSitePermission(camera) flip") { try await db.setSitePermission(false, i.text("camera"), forSite: site) }
        try await run.step("sitePermission(camera)") { try await db.sitePermission(i.text("camera"), forSite: site) }
        try await run.step("sitePermissions(forSite:)") { try await db.sitePermissions(forSite: site) }
        try await run.step("setSiteContentMode(desktop)") { try await db.setSiteContentMode(i.text("desktop"), forSite: site) }
        try await run.step("setSiteContentMode(mobile) other") { try await db.setSiteContentMode(i.text("mobile"), forSite: other) }
        try await run.step("setSiteContentMode(nil) other") { try await db.setSiteContentMode(nil, forSite: other) }
        try await run.step("siteContentModes()") { try await db.siteContentModes() }
        try await run.step("setSitePageZoom(1.25)") { try await db.setSitePageZoom(i.real(1.25), forSite: site) }
        try await run.step("setSitePageZoom(1/3) exact witness") { try await db.setSitePageZoom(i.real(1.0 / 3.0), forSite: other) }
        // Expands to "1.0": fewer than 15 digits, still ambiguous, witnessed by the stored cell.
        try await run.step("setSitePageZoom(1.0000000000000002) exact witness") {
            try await db.setSitePageZoom(i.real(1.0000000000000002), forSite: site)
        }
        try await run.step("sitePageZooms()") { try await db.sitePageZooms() }
        try await run.step("setSitePageZoom(nil) other") { try await db.setSitePageZoom(nil, forSite: other) }
        // One site: several would insert in Set order.
        try await run.step("saveBlockingAllowList([a])") { try await db.saveBlockingAllowList([site]) }
        try await run.step("saveBlockingAllowList([a, b])", ordered: false) { try await db.saveBlockingAllowList([site, other]) }
        try await run.step("blockingAllowList()") { try await db.blockingAllowList() }
        try await run.step("setPageAppearance(dark)") { try await db.setPageAppearance(.dark, forSite: site) }
        try await run.step("setPageAppearance(off) other") { try await db.setPageAppearance(.off, forSite: other) }
        try await run.step("setPageAppearance(light) again") { try await db.setPageAppearance(.light, forSite: site) }
        try await run.step("setPageAppearance(nil) other") { try await db.setPageAppearance(nil, forSite: other) }
        try await run.step("sitePageAppearances()") { try await db.sitePageAppearances() }
        try await run.step("setCookieBannersOff(true) twice") {
            try await db.setCookieBannersOff(true, forSite: site)
            try await db.setCookieBannersOff(true, forSite: site)
        }
        try await run.step("cookieBannersOffSites()") { try await db.cookieBannersOffSites() }
        try await run.step("setCookieBannersOff(false)") { try await db.setCookieBannersOff(false, forSite: site) }
        try await run.step("setSiteHiddenItems") {
            try await db.setSiteHiddenItems([i.text("div.ad"), i.text("#banner > \"x\"")], forSite: site, changed: i.real(1_709_251_200.123))
        }
        try await run.step("setSiteHiddenItems replace") {
            try await db.setSiteHiddenItems([i.text(".promo")], forSite: site, changed: i.real(1_709_251_300.5))
        }
        try await run.step("siteHiddenItems()") { try await db.siteHiddenItems().mapValues { [Reflect.json($0.selectors), Reflect.json($0.changed)] } }
        try await run.step("setSiteHiddenItems([]) forgets") { try await db.setSiteHiddenItems([], forSite: site, changed: i.real(0)) }
        try await run.step("clearSiteSettings([.permissions, .pageZooms])") {
            try await db.clearSiteSettings([.permissions, .pageZooms])
            return db.sitePermissionClears
        }
        try await run.step("setSitePermissions(ifNotClearedSince: 0) dropped") {
            try await db.setSitePermissions(true, [i.text("camera")], forSite: site, ifNotClearedSince: 0)
            return try await db.sitePermissions(forSite: site)
        }
        try await run.step("setSitePermissions(ifNotClearedSince: 1) kept") {
            try await db.setSitePermissions(true, [i.text("camera")], forSite: site, ifNotClearedSince: 1)
            return try await db.sitePermissions(forSite: site)
        }
        try await run.step("clearSiteSettings() all") { try await db.clearSiteSettings() }
        try run.finish()
    }
}
