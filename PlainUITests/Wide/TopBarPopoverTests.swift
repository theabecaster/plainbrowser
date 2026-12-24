import XCTest

/// The page menu under a top bar (the Duo's inner screen, an iPad) and what it hands on, Share and
/// Save Package's card: each opens inside the window, held upright, on its side, and turned while
/// it is open (page-menu-max-land, 2026-12-21). They hang from More; an anchor that is not on
/// screen ends the app or puts them out of reach. The Duo turns only through Device Hub: there the
/// first test runs as it is held, and the turns skip.
@MainActor
final class TopBarPopoverTests: XCTestCase {
    private var server: TestServer!

    override func tearDown() async throws {
        XCUIDevice.shared.orientation = .portrait
    }

    private func launchOnTheOrder() throws -> XCUIApplication {
        try skipUnlessAWideWindowIsPossible()
        continueAfterFailure = false
        server = try startTestServer()
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        try XCTSkipUnless(app.chromeOnTop, "needs a top bar (the Duo's inner screen, an iPad)")
        app.go(to: server.address("/order"), heading: "Your order")
        // The code is read with the page's language check, at load.
        pause(1.5)
        return app
    }

    private func turn(_ app: XCUIApplication, to orientation: UIDeviceOrientation, file: StaticString = #filePath, line: UInt = #line) {
        XCUIDevice.shared.orientation = orientation
        let turned = waitUntil(timeout: 5) { orientation.isLandscape == (app.windowFrame.width > app.windowFrame.height) }
        XCTAssertTrue(turned, "the window turns", file: file, line: line)
    }

    /// `element` shows, rests, and is all inside the window.
    private func assertInside(_ element: XCUIElement, _ app: XCUIApplication, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.waitFor(timeout: 5), "\(what) shows", file: file, line: line)
        XCTAssertTrue(element.waitForStableFrame(), "\(what) rests", file: file, line: line)
        attachShowingScreen("top-bar-\(what)")
        let frame = element.frame, window = app.windowFrame.insetBy(dx: -1, dy: -1)
        XCTAssertTrue(window.contains(frame), "\(what) is inside the window: \(frame) in \(window)", file: file, line: line)
    }

    /// Turned while it was open: the app still runs, and `element` stays up, inside the window.
    private func assertStillOpenInside(_ element: XCUIElement, _ app: XCUIApplication, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(app.state, .runningForeground, "\(what): the app is still running", file: file, line: line)
        assertInside(element, app, what, file: file, line: line)
    }

    private func menu(_ app: XCUIApplication) -> XCUIElement { app.otherElements["pageSheet"].firstMatch }
    private func share(_ app: XCUIApplication) -> XCUIElement { app.otherElements["ActivityListView"].firstMatch }
    private func card(_ app: XCUIApplication) -> XCUIElement { app.descendants(matching: .any)["package.nameCard"].firstMatch }

    private func openMenu(_ app: XCUIApplication, _ held: String) {
        app.buttons["more"].firstMatch.tap()
        assertInside(menu(app), app, "menu-\(held)")
    }

    private func close(_ element: XCUIElement, _ app: XCUIApplication, _ what: String) {
        // On the page, a quarter of the way down: under the bar and above the naming card's keyboard,
        // which reaches past the middle of an iPad on its side.
        app.tapInWindow(CGVector(dx: 0.05, dy: 0.25))
        XCTAssertTrue(element.waitForAbsence(timeout: 3), "a tap outside closes \(what)")
    }

    /// Menu, Share, then Save Package, as the window is held now.
    private func walk(_ app: XCUIApplication, _ held: String) {
        openMenu(app, held)
        app.buttons["menu.share"].tap()
        assertInside(share(app), app, "share-\(held)")
        close(share(app), app, "Share")
        openMenu(app, held)
        app.buttons["menu.savePackage"].firstMatch.tap()
        assertInside(card(app), app, "package-\(held)")
        close(card(app), app, "the naming card")
    }

    func testMenuShareAndSavePackageOpenInsideTheWindow() throws {
        let app = try launchOnTheOrder()
        walk(app, "as-held")
        guard !isDuoDevice else { return }
        turn(app, to: app.windowFrame.width > app.windowFrame.height ? .portrait : .landscapeLeft)
        walk(app, "turned")
    }

    func testATurnWithEachOpenKeepsItInsideTheWindow() throws {
        try skipIfDuoRotation()
        let app = try launchOnTheOrder()
        for (from, to, name) in [(UIDeviceOrientation.portrait, UIDeviceOrientation.landscapeLeft, "to-side"),
                                 (.landscapeLeft, .portrait, "to-upright")] {
            turn(app, to: from)
            openMenu(app, "before-\(name)")
            turn(app, to: to)
            assertInside(menu(app), app, "menu-\(name)")
            // From the menu that was open through the turn, then turned back with Share open.
            app.buttons["menu.share"].tap()
            assertInside(share(app), app, "share-\(name)")
            turn(app, to: from)
            assertStillOpenInside(share(app), app, "share-open-back-\(name)")
            close(share(app), app, "Share")

            openMenu(app, "again-\(name)")
            turn(app, to: to)
            app.buttons["menu.savePackage"].firstMatch.tap()
            assertInside(card(app), app, "package-\(name)")
            turn(app, to: from)
            assertStillOpenInside(card(app), app, "package-open-back-\(name)")
            close(card(app), app, "the naming card")
        }
    }
}
