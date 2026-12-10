import XCTest

/// Every Plain Team place opens with its mark on a phone (`HelpPlaceDriver`): Settings and the
/// Passport as sheets over Messages, the page's places on the page once Messages has gone. One
/// test per place: each is a launch.
@MainActor
final class HelpPlaceTests: XCTestCase {
    private var driver: HelpPlaceDriver!

    override func setUp() async throws {
        continueAfterFailure = false
        // One launch can wait 60 s for its page and 30 more for the place on a busy test Mac.
        executionTimeAllowance = 300
        driver = HelpPlaceDriver(server: try startTestServer(), test: self)
    }

    func testSettingsSearchEngine() { driver.expectMarked("settings.searchEngine") }
    func testSettingsArchiveTabs() { driver.expectMarked("settings.archiveTabs") }
    /// Tab Layout applies only where a tab list fits: on a phone the card opens nothing.
    func testSettingsTabLayout() { driver.expectNotOpened("settings.tabLayout") }
    func testSettingsAppearance() { driver.expectMarked("settings.appearance") }
    func testSettingsPageAppearance() { driver.expectMarked("settings.pageAppearance") }
    func testSettingsAppIcon() { driver.expectMarked("settings.appIcon") }
    func testSettingsImport() { driver.expectMarked("settings.import") }
    func testSettingsAutofill() { driver.expectMarked("settings.autofill") }
    func testSettingsPrivacyReport() { driver.expectMarked("settings.privacyReport") }
    func testSettingsClearHistory() { driver.expectMarked("settings.clearHistory") }
    func testSettingsAbout() { driver.expectMarked("settings.about") }

    func testPageMenu() { driver.expectMarked("page.menu") }
    func testPageReader() { driver.expectMarked("page.reader") }
    func testPageTranslate() { driver.expectMarked("page.translate") }
    func testPageSummarize() { driver.expectMarked("page.summarize") }
    func testPageFind() { driver.expectMarked("page.find") }
    func testPageShare() { driver.expectMarked("page.share") }
    func testPageFavorite() { driver.expectMarked("page.favorite") }
    func testPageReadLater() { driver.expectMarked("page.readLater") }
    func testPageSend() { driver.expectMarked("page.send") }
    func testPageComments() { driver.expectMarked("page.comments") }
    func testPageListen() { driver.expectMarked("page.listen") }

    func testPageSiteSettings() { driver.expectMarked("page.siteSettings") }
    func testPageContentBlocking() { driver.expectMarked("page.contentBlocking") }
    func testPageCookieBanners() { driver.expectMarked("page.cookieBanners") }
    func testPageZoom() { driver.expectMarked("page.zoom") }
    func testPagePopups() { driver.expectMarked("page.popups") }
    /// The page tried a pop-up: Pop-ups is in Site Settings, marked.
    func testPagePopupsHeld() { driver.expectMarked("page.popups+held") }
    func testPageDesktopSite() { driver.expectMarked("page.desktopSite") }
    func testPagePermissions() { driver.expectMarked("page.permissions") }
    /// The site was answered for the camera: its row in Site Settings, marked.
    func testPagePermissionsAsked() { driver.expectMarked("page.permissions+asked") }
    func testPageAppearance() { driver.expectMarked("page.appearance") }
    /// Dark picked for the site: the pill's own control, its current choice marked.
    func testPageAppearanceInThePill() { driver.expectMarked("page.appearance+pill") }

    // Each way a mark is drawn shows on screen, then goes: UIKit's pulse (the page sheet's Reader
    // tile), a SwiftUI row (Settings), a SwiftUI footer's control (the Passport's Delete Account).
    // One launch per test: a slowed mark is long, and three in one test passed the time allowance
    // on a loaded test Mac.
    func testMarksAreDrawnOnATile() {
        driver.expectVisiblyMarked("page.reader", element: "menu.reader", grows: true)
    }

    /// A Settings row is nearly the list's width: the tint alone (`helpPlaceMarkScalesBelow`).
    func testMarksAreDrawnOnARow() {
        driver.expectVisiblyMarked("settings.searchEngine", element: "settings.searchEngine", grows: false)
    }

    func testMarksAreDrawnOnAFooterControl() {
        driver.expectVisiblyMarked("passport.deleteAccount", element: "passportDelete", grows: true)
    }

    // Reduce Motion: a sheet's row (SwiftUI) and a page sheet's tile (UIKit) each marked with the
    // tint alone, drawn, and back at rest after. One launch per test, as above.
    func testReduceMotionMarksARow() {
        driver.reduceMotion = true
        driver.expectMarked("settings.searchEngine")
    }

    func testReduceMotionMarksATile() {
        driver.reduceMotion = true
        driver.expectMarked("page.reader")
    }

    func testReduceMotionDrawsTheTintAlone() {
        driver.reduceMotion = true
        driver.expectVisiblyMarked("page.reader", element: "menu.reader", grows: false)
    }

    func testTabsSwitcher() { driver.expectMarked("tabs.switcher") }
    func testTabsPrivate() { driver.expectMarked("tabs.private") }
    /// From a lone empty tab the switcher fades in (no card to zoom into): Private still opens.
    func testTabsPrivateWhenTheSwitcherFadesIn() {
        driver.expectMarked("tabs.private+fade") { app in
            // The switcher went to its Private side, with the private tab.
            XCTAssertTrue(app.buttons["galleryPrivate"].isSelected, "Private is the side shown")
            XCTAssertEqual(app.buttons["galleryPrivate"].value as? String, "1 tab")
        }
    }
    func testTabsArchived() { driver.expectMarked("tabs.archived") }
    func testTabsMenu() { driver.expectMarked("tabs.menu") }
    func testHistory() { driver.expectMarked("history") }
    func testReadingList() { driver.expectMarked("readingList") }
    func testFavorites() { driver.expectMarked("favorites") }
    func testDownloads() { driver.expectMarked("downloads") }

    func testMessages() { driver.expectMarked("messages") }
    func testMessagesNew() { driver.expectMarked("messages.new") }
    func testMessagesAddFriends() { driver.expectMarked("messages.addFriends") }
    func testPassport() { driver.expectMarked("passport") }
    func testPassportReadReceipts() { driver.expectMarked("passport.readReceipts") }
    func testPassportNotifications() { driver.expectMarked("passport.notifications") }
    func testPassportSignOut() { driver.expectMarked("passport.signOut") }
    func testPassportDeleteAccount() { driver.expectMarked("passport.deleteAccount") }
}
