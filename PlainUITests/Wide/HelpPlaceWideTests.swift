import XCTest

/// Every Plain Team place opens with its mark on a wide screen (`HelpPlaceDriver`): Messages is
/// the side pane, and the place opens beside it while the chat stays (the Wide plan, an iPad).
/// One test per place: each is a launch.
@MainActor
final class HelpPlaceWideTests: XCTestCase {
    private var driver: HelpPlaceDriver!

    override func setUp() async throws {
        try skipUnlessAWideWindowIsPossible()
        continueAfterFailure = false
        driver = HelpPlaceDriver(server: try startTestServer(), test: self, wide: true)
    }

    func testSettingsSearchEngine() { driver.expectMarked("settings.searchEngine") }
    func testSettingsArchiveTabs() { driver.expectMarked("settings.archiveTabs") }
    func testSettingsTabLayout() { driver.expectMarked("settings.tabLayout") }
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

    func testTabsSwitcher() { driver.expectMarked("tabs.switcher") }
    func testTabsPrivate() { driver.expectMarked("tabs.private") }
    func testTabsArchived() { driver.expectMarked("tabs.archived") }
    func testTabsMenu() { driver.expectMarked("tabs.menu") }
    func testHistory() { driver.expectMarked("history") }
    func testReadingList() { driver.expectMarked("readingList") }
    func testFavorites() { driver.expectMarked("favorites") }
    func testDownloads() { driver.expectMarked("downloads") }

    func testMessages() { driver.expectMarked("messages") }
    func testMessagesNew() { driver.expectMarked("messages.new") }
    func testMessagesAddFriends() { driver.expectMarked("messages.addFriends") }
    /// With no page the start screen's search is still open and Messages is beside it, never
    /// at the whole width (the divider waits for the search): each place still opens, marked,
    /// and closes the search on its way.
    func testHistoryBesideSearch() { driver.expectMarked("history", fullWidth: false) }
    func testFavoritesBesideSearch() { driver.expectMarked("favorites", fullWidth: false) }
    func testMessagesBesideSearch() { driver.expectMarked("messages", fullWidth: false) }
    func testMessagesNewBesideSearch() { driver.expectMarked("messages.new", fullWidth: false) }
    func testMessagesAddFriendsBesideSearch() { driver.expectMarked("messages.addFriends", fullWidth: false) }

    func testPassport() { driver.expectMarked("passport") }
    func testPassportReadReceipts() { driver.expectMarked("passport.readReceipts") }
    func testPassportNotifications() { driver.expectMarked("passport.notifications") }
    func testPassportSignOut() { driver.expectMarked("passport.signOut") }
    func testPassportDeleteAccount() { driver.expectMarked("passport.deleteAccount") }
}
