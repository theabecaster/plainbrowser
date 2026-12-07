import XCTest

/// A site's sign-in survives iOS ending Plain in the background (docs/decisions.md, "Logins
/// survive the app being ended"; owner, 2026-12-07: signed out of App Store Connect after a while
/// in the background). The test page stores a session cookie (no expiry, as most sign-ins use), a
/// persistent cookie, localStorage, sessionStorage and an IndexedDB record, then the app leaves and
/// is ended, as iOS ends a suspended app. Before the fix the relaunch came back with "Kept 4 of 5":
/// the session cookie was gone, because WebKit keeps session cookies only in its network
/// process's memory. Relaunches use the test store, whose website data store persists.
@MainActor
final class StaySignedInTests: XCTestCase {
    func testSiteDataSurvivesTheAppBeingEnded() throws {
        continueAfterFailure = false
        let server = try startTestServer()
        var app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestStore", "-PlainResetStore", "-PlainOpen", "http://" + server.address("/keep?set=1")]
        app.launch()
        app.waitForPage("Kept 5 of 5", timeout: 15)

        // iOS ends a suspended app: it leaves first (the save runs then), and is ended later.
        XCUIApplication.leaveForAnotherApp()
        pause(3)
        app.terminate()

        app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestStore"]
        app.launch()
        let kept = app.webViews.staticTexts["Kept 5 of 5"].firstMatch
        if !kept.waitFor(timeout: 15) {
            let lost = app.webViews.staticTexts.allElementsBoundByIndex.map(\.label).filter { $0.hasSuffix(" lost") }
            attachEveryScreen("after relaunch")
            XCTFail("site data lost after the app was ended: \(lost)")
        }
    }
}
