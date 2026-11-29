import UIKit
import XCTest

/// Split tabs on iPad, regular tabs only: Open in Other Pane from the page menu puts the page in a
/// second pane beside its neighbour, in landscape and in a portrait wide enough for two panes of
/// `FixedChoices.splitMinimumPaneWidth` (375 pt); a narrower window never offers it.
/// Close Pane gives the other page the window back.
///
/// iPad only (the Duo's inner screen has `DuoTests`). The device rotates through XCUIDevice.
@MainActor
final class IPadSplitTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ orientation: UIDeviceOrientation) throws -> XCUIApplication {
        continueAfterFailure = false
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "iPad only (the Duo's inner screen has DuoTests)")
        if server == nil {
            server = try TestServer()
            try server.start()
            addTeardownBlock { [server] in server?.stop() }
        }
        XCUIDevice.shared.orientation = orientation
        addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainPaneProbe"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        return app
    }

    private func wait(
        _ what: String, timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line, until condition: @escaping () -> Bool
    ) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [expectation], timeout: timeout), .completed, what, file: file, line: line)
    }

    private func go(_ app: XCUIApplication, to path: String, heading: String, file: StaticString = #filePath, line: UInt = #line) {
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].tap()
            XCTAssertTrue(field.waitForExistence(timeout: 2), file: file, line: line)
        }
        field.typeText(server.address(path) + "\n")
        XCTAssertTrue(app.webViews.staticTexts[heading].waitForExistence(timeout: 10), "page \"\(heading)\" did not show", file: file, line: line)
    }

    /// The page menu from a long press on the pill.
    private func openPageMenu(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let pill = app.buttons["addressPill"]
        XCTAssertTrue(pill.waitForExistence(timeout: 2), file: file, line: line)
        pill.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["menu.share"].waitForExistence(timeout: 3) || app.collectionViews.firstMatch.exists,
                      "the page menu did not open", file: file, line: line)
    }

    private func pageMenu(_ app: XCUIApplication, pick item: String, file: StaticString = #filePath, line: UInt = #line) {
        let pill = app.buttons["addressPill"]
        XCTAssertTrue(pill.waitForExistence(timeout: 2), file: file, line: line)
        pill.press(forDuration: 1.0)
        let action = app.buttons[item]
        XCTAssertTrue(action.waitForExistence(timeout: 3), "\"\(item)\" is not in the page menu", file: file, line: line)
        action.tap()
    }

    /// Page A, then page B in a new tab (from the Tabs button's menu): two regular tabs, B shown.
    private func openTwoTabs(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        go(app, to: "/a", heading: "Page A", file: file, line: line)
        let tabs = app.buttons["tabs"]
        XCTAssertTrue(tabs.waitForExistence(timeout: 2), file: file, line: line)
        tabs.press(forDuration: 1.0)
        let newTab = app.buttons["menu.newTab"]
        XCTAssertTrue(newTab.waitForExistence(timeout: 3), "New Tab is not in the tabs menu", file: file, line: line)
        newTab.tap()
        go(app, to: "/b", heading: "Page B", file: file, line: line)
        let strip = app.otherElements["tabStrip"].descendants(matching: .any).matching(identifier: "stripTab")
        wait("two tabs in the strip", file: file, line: line) { strip.count == 2 }
    }

    /// Pages A and B both on screen, side by side, A first; then Close Pane closes the focused
    /// pane (B's, the new one): A stays, and B's tab stays open.
    private func splitOpensAndCloses(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        pageMenu(app, pick: "menu.otherPane", file: file, line: line)
        let a = app.webViews.staticTexts["Page A"]
        let b = app.webViews.staticTexts["Page B"]
        wait("pages A and B side by side", timeout: 10, file: file, line: line) {
            a.exists && b.exists && a.frame.maxX <= b.frame.minX
        }
        let half = app.windows.firstMatch.frame.midX
        XCTAssertLessThan(a.frame.minX, half, "A is in the first pane", file: file, line: line)
        XCTAssertGreaterThanOrEqual(b.frame.minX, half - 40, "B is in the second pane", file: file, line: line)
        // The split as drawn, kept for review (the window's shape names it).
        let window = app.windows.firstMatch.frame
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "split-\(Int(window.width))x\(Int(window.height))"
        shot.lifetime = .keepAlways
        add(shot)

        // A touch on the dim pane focuses it (the veil takes no touches), and the dim moves over.
        a.tap()
        let pill = app.buttons["addressPill"]
        wait("the touched pane has the focus", file: file, line: line) { (pill.value as? String)?.hasSuffix("/a") == true }
        Thread.sleep(forTimeInterval: 0.4)
        attachEveryScreen("split-focus-first-\(Int(window.width))x\(Int(window.height))")
        b.tap()
        wait("focus back on the second pane", file: file, line: line) { (pill.value as? String)?.hasSuffix("/b") == true }

        pageMenu(app, pick: "menu.closePane", file: file, line: line)
        XCTAssertTrue(b.waitForNonExistence(timeout: 5), "the closed pane's page left the screen", file: file, line: line)
        wait("the other page stays", timeout: 3, file: file, line: line) { a.exists && a.frame.minX < half / 2 }
        XCTAssertEqual(app.otherElements["tabStrip"].descendants(matching: .any).matching(identifier: "stripTab").count, 2,
                       "the closed pane's tab stays open", file: file, line: line)
    }

    func testSplitOpensAndClosesInLandscape() throws {
        let app = try launch(.landscapeLeft)
        let window = app.windows.firstMatch.frame
        XCTAssertGreaterThan(window.width, window.height, "the window turned to landscape")
        openTwoTabs(app)
        splitOpensAndCloses(app)
    }

    /// The dim over the pane that is not focused takes no touches: a tap on a link in the dim
    /// page follows the link there, and the pane takes the focus.
    func testATapOnTheDimPaneReachesItsPage() throws {
        let app = try launch(.landscapeLeft)
        openTwoTabs(app)
        pageMenu(app, pick: "menu.otherPane")
        let a = app.webViews.staticTexts["Page A"]
        let b = app.webViews.staticTexts["Page B"]
        wait("pages A and B side by side", timeout: 10) { a.exists && b.exists && a.frame.maxX <= b.frame.minX }
        // B's pane has the focus (its tab has no page to go back to); A's is dim. Its link goes to B.
        let back = app.buttons["back"]
        XCTAssertFalse(back.exists && back.isEnabled, "the focused pane's tab has nowhere back")
        app.webViews.links["Go to B"].tap()
        let headings = app.webViews.staticTexts.matching(identifier: "Page B")
        wait("the dim pane's page followed its link", timeout: 10) { headings.count == 2 && !a.exists }
        // Both panes show /b now; the bar acts on the tapped one, which has A to go back to.
        wait("the tapped pane has the focus") { back.exists && back.isEnabled }
    }

    /// A tab dragged out of the strip and dropped on the pages opens in the other pane: the split
    /// opens with it in the second pane, and the two tabs become the split's one entry
    /// (docs/research/split-tab-entry.md). The entry drags as one: dropped on the pages it changes
    /// nothing (the split already shows; Swap Sides trades the panes).
    func testDroppingATabOnThePagesOpensItInTheOtherPane() throws {
        let app = try launch(.landscapeLeft)
        openTwoTabs(app)
        let a = app.webViews.staticTexts["Page A"]
        let b = app.webViews.staticTexts["Page B"]
        let stripItems = app.otherElements["tabStrip"].descendants(matching: .any)
        let strip = stripItems.matching(identifier: "stripTab")
        let entries = stripItems.matching(identifier: "stripSplit")
        let window = app.windows.firstMatch
        let probe = app.descendants(matching: .any)["duo.paneProbe"]
        func drag(_ item: XCUIElement, atX x: CGFloat) {
            XCTAssertTrue(item.waitForExistence(timeout: 3), "\(item) is in the strip")
            let target = window.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.6))
            item.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                .press(forDuration: 1.0, thenDragTo: target, withVelocity: .slow, thenHoldForDuration: 1.0)
        }
        /// `left` and `right` side by side, in that order; on a miss, the screen and the probe's
        /// account of the drop say where it stopped.
        func expectSideBySide(_ left: XCUIElement, _ right: XCUIElement, _ what: String, line: UInt = #line) {
            let sideBySide = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                left.exists && right.exists && left.frame.maxX <= right.frame.minX
            }, object: nil)
            guard XCTWaiter().wait(for: [sideBySide], timeout: 10) != .completed else { return }
            attachEveryScreen("split-drop-missed")
            XCTFail("\(what): A \(a.exists ? "\(a.frame)" : "gone") B \(b.exists ? "\(b.frame)" : "gone") probe \((probe.value as? String) ?? "none")",
                    line: line)
        }
        // B shows; A's tab dropped on the pages opens A in a second pane beside it.
        drag(strip.matching(NSPredicate(format: "label == %@", "Plain Test A")).firstMatch, atX: 0.7)
        expectSideBySide(b, a, "B and A side by side, A in the new pane")
        attachEveryScreen("split-by-drop")
        let entry = entries.firstMatch
        wait("the two tabs are the split's one entry") { entry.exists && strip.count == 0 }
        XCTAssertEqual(entry.label, "Split, Plain Test B and Plain Test A", "left | right as the panes are")
        // The entry dropped on the first pane: the split already shows, nothing moves.
        let before = (probe.value as? String) ?? ""
        drag(entry, atX: 0.25)
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in (probe.value as? String) == before }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [settled], timeout: 3), .completed,
                       "the entry's drop moved the panes: \((probe.value as? String) ?? "none")")
        XCTAssertTrue(entries.count == 1 && strip.count == 0, "the split is still one entry")
        attachEveryScreen("split-entry-dropped")
        // A touch on the page still reaches it after the drag: the target takes no touches. A
        // touch on the pane without the focus (B's on the left, A's on the right) moves it there.
        let pill = app.buttons["addressPill"]
        let aFocused = (pill.value as? String)?.hasSuffix("/a") == true
        window.coordinate(withNormalizedOffset: CGVector(dx: aFocused ? 0.25 : 0.75, dy: 0.6)).tap()
        wait("the touched pane has the focus") { (pill.value as? String)?.hasSuffix(aFocused ? "/b" : "/a") == true }
    }

    /// Portrait: two 375 pt panes fit in a window at least 750 pt wide (the iPad Pro 13" and the
    /// current mini both are), and the split shows there with narrower panes than in landscape.
    /// A narrower window never offers Open in Other Pane.
    func testSplitInPortraitOnlyWhereTwoPanesFit() throws {
        let app = try launch(.portrait)
        let width = app.windows.firstMatch.frame.width
        openTwoTabs(app)
        if width >= 750 {
            splitOpensAndCloses(app)
        } else {
            openPageMenu(app)
            XCTAssertFalse(app.buttons["menu.otherPane"].exists, "a \(Int(width)) pt window has no room for two panes")
        }
    }
}
