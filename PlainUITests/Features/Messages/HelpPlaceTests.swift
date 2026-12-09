import XCTest

/// Every Plain Team place opens with its mark on a phone (`HelpPlaceDriver`): Settings and the
/// Passport as sheets over Messages, the page's places on the page once Messages has gone.
@MainActor
final class HelpPlaceTests: XCTestCase {
    private var driver: HelpPlaceDriver!

    override func setUp() async throws {
        continueAfterFailure = true
        // One launch per place.
        executionTimeAllowance = 1200
        driver = HelpPlaceDriver(server: try startTestServer(), test: self)
    }

    func testSettingsPlaces() {
        for id in HelpPlaceDriver.settings { driver.expectMarked(id) }
        // Tab Layout applies only where a tab list fits: on a phone it opens nothing.
        driver.expectNotOpened("settings.tabLayout")
    }

    func testPageSheetPlaces() {
        for id in HelpPlaceDriver.pageSheet { driver.expectMarked(id) }
    }

    func testSiteSettingsPlaces() {
        for id in HelpPlaceDriver.siteSettings { driver.expectMarked(id) }
    }

    func testTabsAndListPlaces() {
        for id in HelpPlaceDriver.tabsAndLists { driver.expectMarked(id) }
    }

    func testMessagesAndPassportPlaces() {
        for id in HelpPlaceDriver.messages { driver.expectMarked(id) }
    }
}
