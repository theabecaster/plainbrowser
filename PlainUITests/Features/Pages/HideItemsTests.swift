import XCTest

/// Hide Distracting Items through the page sheet (state rules §4), and Full Page's answer. The
/// engine side (selectors, refusals, the start script, private tabs, the PDF) is tested in
/// WebEngineTests (HiddenItemsTests).
@MainActor
final class HideItemsTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ extra: [String] = []) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil {
            server = try startTestServer()
        }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainFullPageProbe"] + extra
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
        return app
    }

    private func openPageMenu(_ app: XCUIApplication) {
        let more = app.buttons["more"]
        XCTAssertTrue(more.waitFor(timeout: 2))
        more.tap()
        XCTAssertTrue(app.buttons["menu.settings"].waitFor(timeout: 3))
    }

    private func startPicking(_ app: XCUIApplication) {
        app.openSiteSettings()
        let hide = app.buttons["menu.hideItems"]
        XCTAssertTrue(hide.waitFor(timeout: 2), "Hide Distracting Items is in the page sheet's Site Settings")
        hide.tap()
        XCTAssertTrue(app.otherElements["hideItems.bar"].waitFor(timeout: 3) || app.buttons["hideItems.done"].waitFor(timeout: 1))
        XCTAssertEqual(app.staticTexts["hideItems.status"].label, "Tap Items to Hide")
    }

    private func probeFullPage(_ app: XCUIApplication) -> String {
        let report = app.staticTexts["fullPageProbe"].exists ? app.staticTexts["fullPageProbe"] : app.otherElements["fullPageProbe"]
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName("dev.plain.fullPageProbe" as CFString), nil, nil, true
        )
        let answered = NSPredicate(format: "label BEGINSWITH 'pdf' OR label == 'none'")
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: answered, object: report)], timeout: 10), .completed)
        return report.label
    }

    func testCaptureHideKeepAfterReloadThenShowHiddenItems() throws {
        let app = try launch()
        app.go(to: server.address("/clutter"), heading: "Cluttered Page")
        print("PLAINMARK pick \(Date().timeIntervalSince1970)")
        startPicking(app)
        attachEveryScreen("h1-picking")
        print("PLAINMARK hide \(Date().timeIntervalSince1970)")
        app.webViews.staticTexts["Big Promo Box"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Big Promo Box"].waitForNonExistence(timeout: 3), "the tap hid it")
        XCTAssertEqual(app.staticTexts["hideItems.status"].label, "1 Item Hidden")
        XCTAssertTrue(app.webViews.staticTexts["Cluttered Page"].exists, "the article stays")
        attachEveryScreen("h2-one-hidden")
        print("PLAINMARK done \(Date().timeIntervalSince1970)")
        app.buttons["hideItems.done"].tap()
        XCTAssertTrue(app.buttons["hideItems.done"].waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.buttons["more"].waitFor(timeout: 2), "the bar is back")

        // Remembered for the site: a reload doesn't bring it back.
        openPageMenu(app)
        app.buttons["menu.reload"].tap()
        // The reload replaces the page, whose heading is the same before and after.
        pause(1.5)
        XCTAssertTrue(app.webViews.staticTexts["Cluttered Page"].waitFor(timeout: 10))
        XCTAssertFalse(app.webViews.staticTexts["Big Promo Box"].exists, "still hidden after a reload")

        // Show Hidden Items, from Site Settings' Hidden Items.
        app.openSiteSettings()
        let hidden = app.buttons["menu.hiddenItems"]
        XCTAssertTrue(hidden.waitFor(timeout: 2), "Hidden Items once the site has hidden items")
        attachEveryScreen("h3-sheet-hidden-chip")
        hidden.tap()
        let show = app.buttons["menu.showHiddenItems"]
        XCTAssertTrue(show.waitFor(timeout: 2))
        attachEveryScreen("h4-hidden-menu")
        show.tap()
        XCTAssertTrue(app.webViews.staticTexts["Big Promo Box"].waitFor(timeout: 3), "it's back")
    }

    func testCancelBringsBackWhatWasHidden() throws {
        let app = try launch()
        app.go(to: server.address("/clutter"), heading: "Cluttered Page")
        startPicking(app)
        app.webViews.staticTexts["Sidebar Ad"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Sidebar Ad"].waitForNonExistence(timeout: 3))
        app.buttons["hideItems.cancel"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Sidebar Ad"].waitFor(timeout: 3), "Cancel brings it back")
        app.openSiteSettings()
        XCTAssertTrue(app.buttons["menu.hideItems"].waitFor(timeout: 2))
        XCTAssertFalse(app.buttons["menu.hiddenItems"].exists, "nothing was kept")
    }

    func testFullPageForAPageAndNothingOnTheStartScreen() throws {
        let app = try launch()
        XCTAssertEqual(probeFullPage(app), "none", "the start screen has no full page")
        app.textFields["searchField"].typeText(server.address("/clutter") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Cluttered Page"].waitFor(timeout: 10))
        // The page lays out in full before the full-page probe.
        pause(1)
        XCTAssertTrue(probeFullPage(app).hasPrefix("pdf 1 0"), "one page, the editor opens at its top")
    }

}
