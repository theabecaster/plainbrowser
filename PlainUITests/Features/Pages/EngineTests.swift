import XCTest

/// The shell on the web engine: pages load through the tab model and come back after a relaunch,
/// Desktop Site is remembered for the site, blocking turns off and on per site, and reader mode
/// opens on an article and closes back to the page. Pages come from the local TestServer.
@MainActor
final class EngineTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ arguments: [String] = ["-PlainInMemoryStore"]) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil {
            server = try startTestServer()
        }
        let app = XCUIApplication.isolated()
        app.launchArguments += arguments
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        return app
    }

    /// Opens the page menu from More and returns `item`, or nil when the menu doesn't have it (the
    /// menu is closed again then).
    private func menuItem(_ app: XCUIApplication, _ item: String, timeout: TimeInterval = 3) -> XCUIElement? {
        let more = app.buttons["more"]
        XCTAssertTrue(more.waitFor(timeout: 2))
        more.tap()
        let action = app.buttons[item]
        // Desktop Site and the blocking toggle live in the Site Settings submenu.
        let site = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Site Settings'")).firstMatch
        if !action.waitFor(timeout: 1), site.exists { site.tap() }
        guard action.waitFor(timeout: timeout) else {
            // Close the menu with a tap outside it. A first tap may only close the Site Settings
            // menu over it; the next closes the sheet, which goes down before the bar takes a tap.
            for _ in 0..<3 {
                app.tapOutsideOverlay()
                if app.buttons["menu.settings"].waitForNonExistence(timeout: 2) { break }
            }
            XCTAssertFalse(app.buttons["menu.settings"].exists, "the page menu did not close")
            return nil
        }
        return action
    }

    private func pageMenu(_ app: XCUIApplication, pick item: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let action = menuItem(app, item) else {
            return XCTFail("\"\(item)\" is not in the page menu", file: file, line: line)
        }
        action.tap()
    }

    /// A typed `http://` address on this machine shows its page at once: no HTTPS try first,
    /// which left a blank page for seconds (ux-audit item 21). Then a closed port says so in
    /// Plain's words with Try Again (item 22).
    func testLocalHTTPAddressLoadsAtOnceAndARefusedOneSaysSo() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        let field = app.textFields["searchField"]
        app.buttons["addressPill"].tap()
        XCTAssertTrue(field.waitFor(timeout: 2))
        field.typeText("http://127.0.0.1:\(server.port)/b")
        let start = Date()
        field.typeText("\n")
        // The HTTPS try took about 5 s before it fell back; UI queries add 2 to 3 s of their own.
        app.waitForPage("Page B", timeout: 4.5)
        print("[plain-measure] Go on http://127.0.0.1 to Page B: \(Int(Date().timeIntervalSince(start) * 1000)) ms")

        // A port that was listening a moment ago and is closed now: refused.
        let closed = try TestServer()
        try closed.start()
        let port = closed.port
        closed.stop()
        app.buttons["addressPill"].tap()
        XCTAssertTrue(field.waitFor(timeout: 2))
        field.typeText("http://127.0.0.1:\(port)/nothing\n")
        XCTAssertTrue(app.staticTexts["The site refused the connection."].waitFor(timeout: 5))
        XCTAssertTrue(app.buttons["Try Again"].exists)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "refused"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Back on a link-opened tab's first page closes it and slides back to the opener, which
    /// takes touches at once (the motion never blocks input).
    func testBackClosesALinkOpenedTabBackToItsOpener() throws {
        let app = try launch()
        app.submit(server.address("/opener"))
        app.waitForPage("Opener Page")
        app.webViews.links["Open B in a new tab"].tap()
        app.waitForPage("Page B")
        app.buttons["back"].tap()
        app.waitForPage("Opener Page", timeout: 3)
        XCTAssertFalse(app.webViews.staticTexts["Page B"].waitFor(timeout: 1), "the slide left nothing behind")
        app.webViews.links["Read the long page"].tap()
        app.waitForPage("Long Read")
    }

    func testPageLoadsThroughTheEngineAndComesBackAfterRelaunch() throws {
        var app = try launch(["-PlainTestStore", "-PlainResetStore"])
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        let pill = app.buttons["addressPill"]
        XCTAssertEqual(pill.value as? String, "http://" + server.address("/a"))
        XCTAssertFalse(app.buttons["back"].isEnabled, "a first page has nothing to go back to")
        app.webViews.links["Go to B"].tap()
        app.waitForPage("Page B")
        XCTAssertTrue(app.buttons["back"].isEnabled)
        // Leaving the app saves every tab (the engine also saves a second after each load).
        XCUIApplication.leaveForAnotherApp()
        // The app saves its tabs on leaving; nothing on screen shows when that is done.
        pause(2)
        app.terminate()

        app = try launch(["-PlainTestStore"])
        // The last page, as it was: the bar resting, no keyboard.
        app.waitForPage("Page B")
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        let restoredPill = app.buttons["addressPill"]
        XCTAssertTrue(restoredPill.waitFor(timeout: 2))
        XCTAssertEqual(restoredPill.value as? String, "http://" + server.address("/b"))
        // History came back with it.
        let back = app.buttons["back"]
        XCTAssertTrue(back.isEnabled)
        back.tap()
        app.waitForPage("Page A")
    }

    func testDesktopSiteIsRememberedAcrossReloads() throws {
        let app = try launch()
        app.submit(server.address("/ua"))
        // A phone-sized pane starts mobile; a wide one (the Duo's inner screen, an iPad) starts
        // desktop, as WebKit recommends for its width. The toggle goes to the other one either way.
        let mobile = app.webViews.staticTexts["Mobile UA"], desktop = app.webViews.staticTexts["Desktop UA"]
        let loaded = NSPredicate { _, _ in mobile.exists || desktop.exists }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: loaded, object: nil)], timeout: 10), .completed)
        let first = mobile.exists ? "Mobile UA" : "Desktop UA"
        let other = mobile.exists ? "Desktop UA" : "Mobile UA"

        pageMenu(app, pick: "Desktop Site")
        app.waitForPage(other)
        pageMenu(app, pick: "menu.reload")
        app.waitForPage(other)
        // Another page of the same site loads the same way too.
        app.submit(server.address("/ua?again"))
        app.waitForPage(other)

        pageMenu(app, pick: "Desktop Site")
        app.waitForPage(first)
        pageMenu(app, pick: "menu.reload")
        app.waitForPage(first)
    }

    func testBlockingTurnsOffAndOnForTheSite() throws {
        let app = try launch()
        app.submit(server.address("/blocking"))
        // The first launch on a simulator compiles the rule lists in the background (seconds);
        // reload until they apply.
        let blocked = app.webViews.staticTexts["Ad blocked"]
        let deadline = Date().addingTimeInterval(90)
        while !blocked.waitFor(timeout: 3), Date() < deadline {
            pageMenu(app, pick: "menu.reload")
        }
        XCTAssertTrue(blocked.exists, "the rule lists never blocked the test ad")

        pageMenu(app, pick: "Content Blocking")
        app.waitForPage("Ad loaded")
        pageMenu(app, pick: "menu.reload")
        app.waitForPage("Ad loaded")

        pageMenu(app, pick: "Content Blocking")
        app.waitForPage("Ad blocked")
    }

    func testReaderOpensOnAnArticleAndBackReturnsToThePage() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        XCTAssertNil(menuItem(app, "Show Reader", timeout: 1), "Page A is no article: no Show Reader")

        app.submit(server.address("/article"))
        app.waitForPage("The Quiet Page")
        // The readerable check reports at DOMContentLoaded; the menu reads its answer.
        var show = menuItem(app, "Show Reader")
        if show == nil { show = menuItem(app, "Show Reader") }
        try XCTUnwrap(show, "an article offers Show Reader").tap()

        // The reader is a web view of its own: its first page waits on WebKit's processes.
        let reader = app.webViews["readerView"]
        XCTAssertTrue(reader.waitFor(timeout: webKitWait), "the reader view did not open")
        XCTAssertTrue(reader.staticTexts["The Quiet Page"].waitFor(timeout: 5))
        XCTAssertTrue(app.buttons["back"].isEnabled, "Back closes the reader")

        app.buttons["back"].tap()
        let gone = NSPredicate(format: "exists == false")
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: gone, object: reader)], timeout: 3), .completed)
        app.waitForPage("The Quiet Page")

        // A link in the reader closes it and opens in the tab.
        pageMenu(app, pick: "Show Reader")
        XCTAssertTrue(reader.waitFor(timeout: webKitWait))
        let link = reader.links["read page B"]
        XCTAssertTrue(link.waitFor(timeout: 5))
        link.tap()
        app.waitForPage("Page B")
        XCTAssertFalse(reader.exists)
    }
}
