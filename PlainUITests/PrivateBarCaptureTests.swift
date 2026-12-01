import XCTest

/// Screenshots of the phone bar in a private tab for design review (design review 2026-12-01):
/// the pill's Reload on Night, "Private" with a short, a long and a not-secure host, the same
/// beside the Page Appearance glyph in dark Plain, and Forward beside Back. A regular page
/// first, for comparison. Not a test of behavior: it skips unless `PLAIN_CAPTURE=1` reaches the
/// runner; the matrix rows give the screen, the orientation and the system appearance.
@MainActor
final class PrivateBarCaptureTests: XCTestCase {
    private static let apple = "https://developer.apple.com/design/human-interface-guidelines/tab-bars"
    private static let mozilla = "https://developer.mozilla.org/en-US/docs/Web/HTML"

    func testCapturePrivateBar() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainOpen", Self.apple]
        app.launch()
        if environment["PLAIN_MATRIX_ORIENTATION"] == "landscape" { XCUIDevice.shared.orientation = .landscapeLeft }
        XCTAssertTrue(app.buttons["addressPill"].waitForExistence(timeout: 15))
        pause(5)
        shot("pv-1-regular")

        // Private: a short host, a long one, a page that is not secure with a long host.
        let more = app.buttons["more"].firstMatch
        more.tap()
        let privateTab = app.buttons["more.newPrivateTab"]
        XCTAssertTrue(privateTab.waitForExistence(timeout: 3))
        privateTab.tap()
        type(app, Self.apple)
        pause(5)
        shot("pv-2-private")
        go(app, Self.mozilla)
        pause(5)
        shot("pv-3-private-long")
        go(app, "http://www.a-rather-long-host-name-for-plain.127.0.0.1.nip.io:\(server.port)/a")
        _ = app.webViews.staticTexts["Page A"].waitForExistence(timeout: 10)
        pause(1.5)
        shot("pv-4-private-not-secure")

        // Forward beside Back: a local page, its link, then Back.
        go(app, "http://" + server.address("/a"))
        let link = app.webViews.links["Go to B"]
        if link.waitForExistence(timeout: 10) {
            link.tap()
            _ = app.webViews.staticTexts["Page B"].waitForExistence(timeout: 10)
            pause(1)
            app.buttons["back"].firstMatch.tap()
            pause(2)
            shot("pv-5-private-forward")
        }

        // Dark Plain and dark pages: the moon at the pill's leading end, Reload at its trailing
        // one, "Private" between: the narrowest pill.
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
                // On a short screen (a phone on its side) the row may be below the fold.
                let pageAppearance = app.buttons["settings.pageAppearance"]
                if !pageAppearance.waitForExistence(timeout: 2) { app.swipeUp() }
                if pageAppearance.waitForExistence(timeout: 2) {
                    pageAppearance.tap()
                    if app.buttons["Dark"].waitForExistence(timeout: 2) { app.buttons["Dark"].tap() }
                }
                pause(0.6)
            }
            app.buttons["Done"].tap()
        }
        go(app, Self.apple)
        pause(5)
        shot("pv-6-private-dark")
        go(app, Self.mozilla)
        pause(5)
        shot("pv-7-private-dark-long")
    }

    /// Types into the open field.
    private func type(_ app: XCUIApplication, _ address: String) {
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        pause(0.8)
        field.typeText(address + "\n")
    }

    /// A new address in the tab on screen.
    private func go(_ app: XCUIApplication, _ address: String) {
        let field = app.textFields["searchField"]
        for _ in 0..<3 where !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            _ = field.waitForExistence(timeout: 2)
            pause(0.6)
        }
        field.typeText(address + "\n")
    }

    private func pause(_ seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
