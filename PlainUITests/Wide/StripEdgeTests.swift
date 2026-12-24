import XCTest

/// The strip's edges fade only while tabs continue past them (owner, 2026-11-30: "single tab in
/// the duo inner tab the tab bar looks weird like a weird gradient on the single tab bar"). A
/// close or a cancelled New Tab that leaves the tabs fitting must lift the fade it set while they
/// overflowed. Reads the strip's Debug value ("…; faded none"). Needs a strip: the Duo's inner
/// screen or an iPad; elsewhere it skips.
@MainActor
final class StripEdgeTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ paths: [String], extra: [String] = []) throws -> XCUIApplication {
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
        ] + extra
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
            XCTFail("\(what); strip value: \(lastApp.map { strip($0).value as? String ?? "-" } ?? "-")")
        }
    }

    private var lastApp: XCUIApplication?

    private func fadesNothing(_ app: XCUIApplication) -> Bool {
        (strip(app).value as? String)?.hasSuffix("faded none") == true
    }

    /// The strip at the largest text size, for the contact sheet: its words and × stay inside their
    /// tabs (duo-ax-layout, 2026-12-21; `SideTabsViewTests` measures them).
    func testCaptureTheStripAtTheLargestText() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try launch(["/a", "/article"], extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        lastApp = app
        wait("two tabs", timeout: 20) { self.stripTabs(app).count == 2 }
        pause(1)
        attachShowingScreen("strip-largest-text")
    }

    /// Two tabs, the one on screen closed with its own ×: one tab is left, whole, no fade.
    func testClosingDownToOneTabLeavesNoFade() throws {
        let app = try launch(["/a", "/b"])
        lastApp = app
        wait("two tabs", timeout: 20) { self.stripTabs(app).count == 2 }
        let focused = stripTabs(app).matching(NSPredicate(format: "value == 'Selected'")).firstMatch
        XCTAssertTrue(focused.waitFor(timeout: 5))
        // The × sits in the tab's last 44 pt.
        focused.coordinate(withNormalizedOffset: CGVector(dx: (focused.frame.width - 22) / focused.frame.width, dy: 0.5)).tap()
        // The same close as ⌘W: the Reopen toast (read at once: it leaves on its own).
        XCTAssertTrue(app.buttons["toastButton"].waitFor(timeout: 3), "the strip's close offers Reopen, as ⌘W does")
        wait("one tab") { self.stripTabs(app).count == 1 }
        wait("no edge fades with one tab") { self.fadesNothing(app) }
    }

    /// A New Tab from a page, its field closed (it stays), then closed with its own ×: the strip
    /// is back to two tabs with no fade, the New Tab's own path to a shrinking strip.
    func testClosedNewTabLeavesNoFade() throws {
        let app = try launch(["/a", "/b"])
        lastApp = app
        wait("two tabs", timeout: 20) { self.stripTabs(app).count == 2 }
        app.tapNewTab()
        let field = app.textFields["searchField"]
        wait("the field is up") { field.exists && field.hasKeyboardFocus }
        let cancel = app.buttons["search.cancel"]
        let grabber = app.buttons["search.close"]
        wait("a way to close the field") { cancel.exists || grabber.exists }
        (cancel.exists ? cancel : grabber).tap()
        wait("three tabs, the New Tab kept") { self.stripTabs(app).count == 3 }
        wait("no edge fades with three tabs fitting") { self.fadesNothing(app) }
        let focused = stripTabs(app).matching(NSPredicate(format: "value == 'Selected'")).firstMatch
        XCTAssertTrue(focused.waitFor(timeout: 5))
        focused.coordinate(withNormalizedOffset: CGVector(dx: (focused.frame.width - 22) / focused.frame.width, dy: 0.5)).tap()
        wait("two tabs again") { self.stripTabs(app).count == 2 }
        wait("no edge fades with the tabs fitting") { self.fadesNothing(app) }
    }
}
