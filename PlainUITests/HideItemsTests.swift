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
            server = try TestServer()
            try server.start()
            addTeardownBlock { [server] in server?.stop() }
        }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainFullPageProbe"] + extra
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitForExistence(timeout: 5))
        return app
    }

    private func go(_ app: XCUIApplication, to path: String, heading: String) {
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].tap()
            XCTAssertTrue(field.waitForExistence(timeout: 2))
        }
        field.typeText(server.address(path) + "\n")
        XCTAssertTrue(app.webViews.staticTexts[heading].waitForExistence(timeout: 10), "page \"\(heading)\" did not show")
    }

    private func openPageMenu(_ app: XCUIApplication) {
        let more = app.buttons["more"]
        XCTAssertTrue(more.waitForExistence(timeout: 2))
        more.tap()
        XCTAssertTrue(app.buttons["menu.settings"].waitForExistence(timeout: 3))
    }

    private func startPicking(_ app: XCUIApplication) {
        openPageMenu(app)
        let hide = app.buttons["menu.hideItems"]
        XCTAssertTrue(hide.waitForExistence(timeout: 2), "Hide Distracting Items is in the page sheet")
        hide.tap()
        XCTAssertTrue(app.otherElements["hideItems.bar"].waitForExistence(timeout: 3) || app.buttons["hideItems.done"].waitForExistence(timeout: 1))
        XCTAssertEqual(app.staticTexts["hideItems.status"].label, "Tap Items to Hide")
    }

    private func probeFullPage(_ app: XCUIApplication) -> String {
        let report = app.staticTexts["fullPageProbe"].exists ? app.staticTexts["fullPageProbe"] : app.otherElements["fullPageProbe"]
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName("dev.plain.fullPageProbe" as CFString), nil, nil, true
        )
        let answered = NSPredicate(format: "label BEGINSWITH 'pdf' OR label == 'none'")
        expectation(for: answered, evaluatedWith: report)
        waitForExpectations(timeout: 10)
        return report.label
    }

    func testCaptureHideKeepAfterReloadThenShowHiddenItems() throws {
        let app = try launch()
        go(app, to: "/clutter", heading: "Cluttered Page")
        print("PLAINMARK pick \(Date().timeIntervalSince1970)")
        startPicking(app)
        shot("h1-picking")
        print("PLAINMARK hide \(Date().timeIntervalSince1970)")
        app.webViews.staticTexts["Big Promo Box"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Big Promo Box"].waitForNonExistence(timeout: 3), "the tap hid it")
        XCTAssertEqual(app.staticTexts["hideItems.status"].label, "1 Item Hidden")
        XCTAssertTrue(app.webViews.staticTexts["Cluttered Page"].exists, "the article stays")
        shot("h2-one-hidden")
        print("PLAINMARK done \(Date().timeIntervalSince1970)")
        app.buttons["hideItems.done"].tap()
        XCTAssertTrue(app.buttons["hideItems.done"].waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.buttons["more"].waitForExistence(timeout: 2), "the bar is back")

        // Remembered for the site: a reload doesn't bring it back.
        openPageMenu(app)
        app.buttons["menu.reload"].tap()
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertTrue(app.webViews.staticTexts["Cluttered Page"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.webViews.staticTexts["Big Promo Box"].exists, "still hidden after a reload")

        // Show Hidden Items, from the chip's menu.
        openPageMenu(app)
        let hidden = app.buttons["menu.hiddenItems"]
        XCTAssertTrue(hidden.waitForExistence(timeout: 2), "the chip opens a menu once the site has hidden items")
        shot("h3-sheet-hidden-chip")
        hidden.tap()
        let show = app.buttons["menu.showHiddenItems"]
        XCTAssertTrue(show.waitForExistence(timeout: 2))
        shot("h4-hidden-menu")
        show.tap()
        XCTAssertTrue(app.webViews.staticTexts["Big Promo Box"].waitForExistence(timeout: 3), "it's back")
    }

    func testCancelBringsBackWhatWasHidden() throws {
        let app = try launch()
        go(app, to: "/clutter", heading: "Cluttered Page")
        startPicking(app)
        app.webViews.staticTexts["Sidebar Ad"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Sidebar Ad"].waitForNonExistence(timeout: 3))
        app.buttons["hideItems.cancel"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Sidebar Ad"].waitForExistence(timeout: 3), "Cancel brings it back")
        openPageMenu(app)
        XCTAssertFalse(app.buttons["menu.hiddenItems"].exists, "nothing was kept")
        XCTAssertTrue(app.buttons["menu.hideItems"].exists)
    }

    func testFullPageForAPageAndNothingOnTheStartScreen() throws {
        let app = try launch()
        XCTAssertEqual(probeFullPage(app), "none", "the start screen has no full page")
        app.textFields["searchField"].typeText(server.address("/clutter") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Cluttered Page"].waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 1)
        XCTAssertTrue(probeFullPage(app).hasPrefix("pdf 1 0"), "one page, the editor opens at its top")
    }

    private func shot(_ name: String) {
        for screen in XCUIScreen.screens {
            let image = screen.screenshot()
            let size = image.image.size
            let suffix = XCUIScreen.screens.count > 1 ? "-\(Int(size.width))x\(Int(size.height))" : ""
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = "\(name)\(suffix)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
