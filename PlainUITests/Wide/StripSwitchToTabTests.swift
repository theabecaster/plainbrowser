import XCTest

/// Switching to an already-open tab from a fresh New Tab ("Switch to Tab") closes the untouched
/// empty tab and moves the tab strip's selection to the tab shown. Needs a strip: the Duo's inner
/// screen or an iPad; elsewhere it skips.
@MainActor
final class StripSwitchToTabTests: XCTestCase {
    private var server: TestServer!
    private var lastApp: XCUIApplication?

    private func launch(_ paths: [String]) throws -> XCUIApplication {
        try skipUnlessAWideWindowIsPossible()
        continueAfterFailure = false
        if server == nil {
            server = try startTestServer()
        }
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCUIDevice.shared.orientation = .landscapeLeft
            addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
        }
        let app = XCUIApplication.isolated()
        app.launchArguments += [
            "-PlainInMemoryStore", "-PlainTabLayout", "above", "-PlainUITestNoMenuDrag",
            "-PlainOpen", paths.map { "http://" + server.address($0) }.joined(separator: ","),
        ]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen(timeout: 10))
        try XCTSkipUnless(strip(app).waitFor(timeout: 8), "no tab strip in this window")
        return app
    }

    private func strip(_ app: XCUIApplication) -> XCUIElement { app.otherElements["tabStrip"] }

    private func stripTabs(_ app: XCUIApplication) -> XCUIElementQuery {
        strip(app).descendants(matching: .any).matching(identifier: "stripTab")
    }

    private func wait(_ what: String, timeout: TimeInterval = 6, until condition: @escaping () -> Bool) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        if fastWait(for: [expectation], timeout: timeout) != .completed {
            for (index, screen) in XCUIScreen.screens.enumerated() {
                let attachment = XCTAttachment(screenshot: screen.screenshot())
                attachment.name = "failed-\(index)"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            let tabs = lastApp.map {
                stripTabs($0).allElementsBoundByIndex.map { "\($0.label)=\($0.value as? String ?? "-")" }.joined(separator: ", ")
            } ?? "-"
            XCTFail("\(what); strip tabs: [\(tabs)]")
        }
    }

    /// Two pages open, a fresh New Tab opened, typing page A's address and picking "Switch to Tab"
    /// shows page A, closes the empty New Tab and selects page A in the strip.
    func testSwitchToAnOpenTabFromANewTabSelectsItInTheStrip() throws {
        let app = try launch(["/a", "/b"])
        lastApp = app
        wait("both pages loaded in the strip", timeout: 20) {
            self.stripTabs(app).count == 2
                && self.stripTabs(app).matching(NSPredicate(format: "label == 'Plain Test A'")).firstMatch.exists
                && self.stripTabs(app).matching(NSPredicate(format: "label == 'Plain Test B'")).firstMatch.exists
        }

        app.tapNewTab()
        let field = app.textFields["searchField"]
        wait("the new tab's field is focused") { field.exists && field.hasKeyboardFocus }
        field.waitForStableFrame()
        field.typeText(server.address("/a"))

        let row = app.buttons["suggestion.tab.0"]
        XCTAssertTrue(row.waitFor(timeout: 3), "a Switch to Tab row shows")
        XCTAssertEqual(row.label, "Plain Test A")
        XCTAssertTrue((row.value as? String)?.hasPrefix("Switch to Tab") == true)
        row.tap()

        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 5), "page A's tab shows")
        wait("the empty New Tab closed, leaving two tabs") { self.stripTabs(app).count == 2 }
        wait("page A is selected in the strip") {
            let selected = self.stripTabs(app).matching(NSPredicate(format: "value == 'Selected'")).firstMatch
            return selected.exists && selected.label == "Plain Test A" && selected.isSelected
        }
        let tabB = stripTabs(app).matching(NSPredicate(format: "label == 'Plain Test B'")).firstMatch
        XCTAssertTrue(tabB.exists)
        XCTAssertFalse(tabB.isSelected, "page B is no longer selected")
    }
}
