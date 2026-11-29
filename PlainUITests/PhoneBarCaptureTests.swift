import XCTest

/// Screenshots of today's phone bar beside the prototypes behind `-PlainBarVariant A|B|C`
/// (docs/research/phone-bar.md), for the owner to pick from: a page at rest (light, dark,
/// private), collapsed while reading, the page sheet that holds the moved items, the tabs menu,
/// the search field with the keyboard up, somewhere forward, and the start screen. One test per
/// variant ("0" is today's bar). Not a test of behavior: it skips unless `PLAIN_CAPTURE=1` reaches
/// the runner.
@MainActor
final class PhoneBarCaptureTests: XCTestCase {
    private static let first = "https://developer.apple.com/design/human-interface-guidelines/toolbars"
    private static let second = "https://developer.apple.com/design/human-interface-guidelines/tab-bars"

    func testCapture0Today() throws { try capture("0") }
    func testCaptureA() throws { try capture("A") }
    func testCaptureB() throws { try capture("B") }
    func testCaptureC() throws { try capture("C") }

    private func capture(_ variant: String) throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        regular(variant, server: server)
        privatePage(variant)
    }

    private func launch(_ variant: String, _ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        if variant != "0" { app.launchArguments += ["-PlainBarVariant", variant] }
        app.launchArguments += arguments
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen(timeout: 10))
        return app
    }

    /// A new query over the page's address: it opens in a new tab whose Back returns to the page.
    private func go(_ app: XCUIApplication, _ address: String) {
        app.buttons["addressPill"].tap()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        pause(0.8)
        field.typeText(address + "\n")
    }

    private func regular(_ variant: String, server: TestServer) {
        let app = launch(variant, ["-PlainOpen", Self.first])
        let pill = app.buttons["addressPill"]
        XCTAssertTrue(pill.waitForExistence(timeout: 15))
        pause(5)
        // A second page, so Back is live.
        go(app, Self.second)
        pause(6)
        shot(variant, "1-rest")

        // Collapsed while reading: a slow drag of 150 pt (past the 56 pt collapse, short of hiding).
        let web = app.webViews.firstMatch
        let start = web.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -150)), withVelocity: 120, thenHoldForDuration: 0.3)
        pause(1.5)
        shot(variant, "2-collapsed")
        pill.tap()
        pause(1.2)

        // The page sheet: where the moved items live.
        let more = app.buttons["more"].firstMatch
        more.tap()
        pause(1.5)
        shot(variant, "3-sheet")
        app.tapOutsideOverlay()
        pause(1)

        // The tabs menu: the long press on Tabs, or on More where the bar has no Tabs.
        let tabs = app.buttons["tabs"].firstMatch
        (tabs.exists && tabs.isHittable ? tabs : more).press(forDuration: 1)
        pause(1)
        shot(variant, "4-tabs-menu")
        app.tapOutsideOverlay()
        pause(1)

        // The search field, keyboard up.
        pill.tap()
        pause(1.5)
        shot(variant, "6-keyboard")
        closeSheet(app)
        pause(1)

        // Somewhere forward: a local page, its link, then Back; Back again closes that tab, back to the article.
        go(app, "http://" + server.address("/a"))
        let link = app.webViews.links["Go to B"]
        if link.waitForExistence(timeout: 10) {
            link.tap()
            XCTAssertTrue(app.webViews.staticTexts["Page B"].waitForExistence(timeout: 10))
            pause(1)
            app.buttons["back"].firstMatch.tap()
            pause(2)
            shot(variant, "5-forward")
            app.buttons["back"].firstMatch.tap()
            pause(2.5)
        }

        // Dark: Plain's own Appearance and Page Appearance both Dark (the system's appearance
        // can't be switched from a test on these simulators), so the pill also carries the moon:
        // its narrowest case.
        more.tap()
        let settings = app.buttons["menu.settings"]
        if settings.waitForExistence(timeout: 3) {
            settings.tap()
            let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Appearance'")).firstMatch
            if row.waitForExistence(timeout: 3) {
                let enabled = NSPredicate(format: "isEnabled == true")
                _ = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: enabled, object: row)], timeout: 3)
                row.tap()
                if app.buttons["Dark"].waitForExistence(timeout: 2) { app.buttons["Dark"].tap() }
                pause(0.6)
                app.buttons["settings.pageAppearance"].tap()
                if app.buttons["Dark"].waitForExistence(timeout: 2) { app.buttons["Dark"].tap() }
                pause(0.6)
            }
            app.buttons["Done"].tap()
        }
        pause(2.5)
        shot(variant, "7-dark")
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -150)), withVelocity: 120, thenHoldForDuration: 0.3)
        pause(1.5)
        shot(variant, "8-dark-collapsed")
        app.terminate()

        // The start screen (an empty tab, the field closed): the bar beside the pill.
        let fresh = launch(variant, [])
        closeSheet(fresh)
        pause(1.5)
        shot(variant, "9-start")
        fresh.terminate()
    }

    private func privatePage(_ variant: String) {
        let app = launch(variant, ["-PlainOpenPrivate", Self.second])
        XCTAssertTrue(app.buttons["addressPill"].waitForExistence(timeout: 15))
        pause(7)
        shot(variant, "10-private")
        app.terminate()
    }

    /// Closes the search sheet by its grabber (or Cancel under a top bar), if it is open.
    private func closeSheet(_ app: XCUIApplication) {
        let grabber = app.buttons["search.close"]
        let cancel = app.buttons["search.cancel"]
        let ready = NSPredicate { _, _ in grabber.isHittable || cancel.isHittable }
        guard XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: ready, object: nil)], timeout: 3) == .completed else { return }
        (grabber.isHittable ? grabber : cancel).tap()
    }

    private func pause(_ seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }

    private func shot(_ variant: String, _ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "pb-\(variant)-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
