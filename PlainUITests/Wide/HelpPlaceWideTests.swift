import XCTest

/// Every Plain Team place opens with its mark on a wide screen (`HelpPlaceDriver`): Messages is
/// the side pane, and the place opens beside it while the chat stays (the Wide plan, an iPad).
@MainActor
final class HelpPlaceWideTests: XCTestCase {
    private var driver: HelpPlaceDriver!

    override func setUp() async throws {
        try skipUnlessAWideWindowIsPossible()
        continueAfterFailure = true
        executionTimeAllowance = 1200
        driver = HelpPlaceDriver(server: try startTestServer(), test: self)
    }

    func testSettingsPlaces() {
        for id in HelpPlaceDriver.settings + ["settings.tabLayout"] { driver.expectMarked(id) }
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
