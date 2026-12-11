import XCTest

/// Add to Home Screen in the share sheet (docs/decisions.md, "Add to Home Screen"): offered for a
/// web page with its title as the name, never in a private tab. Simulator only: it changes the
/// Home Screen.
@MainActor
final class HomeScreenTests: XCTestCase {
    private var server: TestServer!
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    override func setUp() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("never on a device: it changes the owner's Home Screen")
        #endif
    }

    private func launch() throws -> XCUIApplication {
        continueAfterFailure = false
        server = try startTestServer()
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore"]
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
        return app
    }

    private func openShareSheet(_ app: XCUIApplication) {
        app.buttons["more"].firstMatch.tap()
        let share = app.buttons["menu.share"]
        XCTAssertTrue(share.waitFor(timeout: 3))
        share.tap()
    }

    private func addToHomeScreen(_ app: XCUIApplication) -> XCUIElement {
        app.cells.matching(NSPredicate(format: "label == 'Add to Home Screen'")).firstMatch
    }

    /// Where the sheet's own actions are listed (Copy always is): the sheet is up and read.
    private func waitForSheet(_ app: XCUIApplication) {
        let copy = app.cells.matching(NSPredicate(format: "label == 'Copy'")).firstMatch
        XCTAssertTrue(copy.waitFor(timeout: 5), "the share sheet shows its actions")
    }

    func testAPageCanBeAddedToTheHomeScreen() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        openShareSheet(app)
        waitForSheet(app)
        var add = addToHomeScreen(app)
        if !add.exists {
            // Below the first actions: the sheet scrolls its list.
            app.swipeUp()
            add = addToHomeScreen(app)
        }
        XCTAssertTrue(add.waitFor(timeout: 3), "the share sheet offers Add to Home Screen")
        attachMainScreen("share-sheet")
        add.tap()
        // The system's confirmation: the name (the page's title), the address, "Open as Web App"
        // (on by default; off, the icon opens the default browser), Add.
        let confirm = app.buttons["Add"].firstMatch
        XCTAssertTrue(confirm.waitFor(timeout: 5), "the system asks to confirm")
        // The sheet fills its fields a moment after it shows.
        let name = app.textFields.matching(NSPredicate(format: "value == 'Plain Test A'")).firstMatch
        let named = name.waitFor(timeout: 8)
        attachMainScreen("confirm")
        XCTAssertTrue(named, "the name is the page's title")
        // A name of this run's own, so an icon left by an earlier run on this simulator can't pass.
        let unique = "Plain A \(Int.random(in: 1000...9999))"
        name.tap()
        let clear = name.buttons["Clear text"]
        if clear.waitFor(timeout: 2) { clear.tap() }
        let focused = app.textFields.matching(NSPredicate(format: "hasKeyboardFocus == true")).firstMatch
        XCTAssertTrue(focused.waitFor(timeout: 3))
        focused.typeText(unique)
        confirm.tap()

        XCUIDevice.shared.press(.home)
        let icons = springboard.icons.matching(identifier: unique)
        XCTAssertTrue(icons.firstMatch.waitFor(timeout: 8), "the icon is on the Home Screen")
        // What the icon opens is the system's (a web app of its own, with the default on): shown,
        // not asserted. A new icon lands on the last Home Screen page.
        let icon = icons.firstMatch
        var onScreen = iconSettledOnScreen(icon)
        for _ in 0..<3 where !onScreen {
            springboard.swipeLeft()
            onScreen = iconSettledOnScreen(icon)
        }
        XCTAssertTrue(onScreen, "the icon comes to rest on a Home Screen page")
        if icon.isHittable {
            attachMainScreen("icon")
            icon.tap()
            // The web app loads the page on its own (a capture's pacing).
            pause(6)
            attachMainScreen("after-icon")
        }
    }

    /// Waits until SpringBoard has placed `icon`: a frame that is not empty and has not moved for
    /// half a second (the zoom home, the scroll to the icon's page and its bounce in have ended),
    /// then says whether it lies wholly on the screen. While those run SpringBoard reports the new
    /// icon with a zero frame, or growing half off the edge, and `isHittable` then records a
    /// failure ("Activation point invalid") instead of answering (2026-12-10: both failures).
    private func iconSettledOnScreen(_ icon: XCUIElement) -> Bool {
        var still: (frame: CGRect, since: Date)?
        let settled = waitUntil(timeout: 15) {
            let frame = icon.exists ? icon.frame : .null
            guard !frame.isEmpty else { still = nil; return false }
            if still?.frame != frame { still = (frame, Date()) }
            return Date().timeIntervalSince(still!.since) >= 0.5
        }
        return settled && springboard.frame.contains(still!.frame)
    }

    func testAPrivateTabDoesNotOfferIt() throws {
        let app = try launch()
        // A page first: the empty tab's field hides the bar.
        app.submit(server.address("/b"))
        app.waitForPage("Page B")
        let tabs = app.buttons["tabs"].firstMatch
        XCTAssertTrue(tabs.waitFor(timeout: 3))
        tabs.press(forDuration: 1.0)
        let newPrivate = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'New Private Tab'")).firstMatch
        XCTAssertTrue(newPrivate.waitFor(timeout: 3))
        newPrivate.tap()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        openShareSheet(app)
        waitForSheet(app)
        app.swipeUp()
        XCTAssertFalse(addToHomeScreen(app).exists, "a private page is not offered for the Home Screen")
    }
}
