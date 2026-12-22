import XCTest

/// The sidebar's split gestures (owner, 2026-12-02: "the sidebar mode should allow me to hover a
/// tab over another one and make them one split session as well as some other gesture to split
/// them back into individuals"): a tab dragged onto the middle of another row becomes one split
/// with it, the target on the left, the dragged tab on the right and focused; between two rows the
/// drag still reorders; a split's row refuses a tab; a pinch apart on a split's row separates it;
/// ⌘Z undoes both.
///
/// They need a window a split fits in: the Duo's inner screen unfolded (`scripts/duo-fold.sh <sim>
/// Open`) or an iPad, which the test turns to landscape itself. Elsewhere they skip.
@MainActor
final class SidebarSplitDragTests: XCTestCase {
    private var server: TestServer!

    private func url(_ path: String) -> String { "http://" + server.address(path) }

    private func launch(
        pages: [String] = ["/a", "/b", "/c"], privatePages: [String] = [], extra: [String] = []
    ) throws -> XCUIApplication {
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
        var arguments = ["-PlainInMemoryStore", "-PlainTabLayout", "left", "-PlainSidebar", "expanded"]
        if !pages.isEmpty { arguments += ["-PlainOpen", pages.map(url).joined(separator: ",")] }
        if !privatePages.isEmpty { arguments += ["-PlainOpenPrivate", privatePages.map(url).joined(separator: ",")] }
        app.launchArguments += arguments + extra
        app.launch()
        XCTAssertTrue(app.buttons["addressPill"].waitFor(timeout: 8))
        let width = app.windows.firstMatch.frame.width
        try XCTSkipUnless(width >= 900, "needs a window a split fits in (window is \(Int(width)) pt wide)")
        return app
    }

    private func wait(
        _ what: String, timeout: TimeInterval = 8, file: StaticString = #filePath, line: UInt = #line, until condition: @escaping () -> Bool
    ) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        if fastWait(for: [expectation], timeout: timeout) != .completed {
            attachEveryScreen("failed")
            XCTFail(what, file: file, line: line)
        }
    }

    private func sidebar(_ app: XCUIApplication) -> XCUIElement { app.otherElements["sideTabs"] }

    private func rows(_ app: XCUIApplication) -> XCUIElementQuery {
        sidebar(app).descendants(matching: .any).matching(identifier: "sideTab")
    }

    private func splits(_ app: XCUIApplication) -> XCUIElementQuery {
        sidebar(app).descendants(matching: .any).matching(identifier: "sideSplit")
    }

    private func row(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        rows(app).matching(NSPredicate(format: "label == %@ OR label == %@", title, "Private, \(title)")).firstMatch
    }

    private func heading(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        app.webViews.staticTexts["Page \(name)"]
    }

    /// The point on a row where its tile is: the row is as wide as the titled sidebar, and the
    /// rail clips it, so its middle can be under the page.
    private func tile(_ element: XCUIElement, dy: CGFloat = 0.5) -> XCUICoordinate {
        element.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: dy)).withOffset(CGVector(dx: 26, dy: 0))
    }

    /// Shows each tab once, `names` in that order: a tab opened behind another loads its page
    /// (and gets its title) only when it first shows.
    private func loadRows(_ app: XCUIApplication, _ names: [String] = ["A", "B", "C"], file: StaticString = #filePath, line: UInt = #line) {
        wait("\(names.count) rows", timeout: 30, file: file, line: line) { self.rows(app).count == names.count }
        for (index, name) in names.enumerated() {
            rows(app).element(boundBy: index).tap()
            wait("page \(name) shows", timeout: 20, file: file, line: line) { self.heading(app, name).exists }
        }
        wait("titled rows", timeout: 20, file: file, line: line) {
            names.allSatisfy { self.row(app, "Plain Test \($0)").exists }
        }
    }

    /// Holds `from`'s row, moves onto the middle of `onto`'s and rests there past the dwell, then
    /// lets go.
    private func drag(_ from: XCUIElement, onto: XCUICoordinate, rest: TimeInterval = 0.8) {
        tile(from).press(forDuration: 0.8, thenDragTo: onto, withVelocity: .slow, thenHoldForDuration: rest)
    }

    /// Drags C's row up onto A's. Upward, away from the lifted row's menu: XCUITest's synthetic
    /// drag keeps that menu up, under the row, until the drop, and a drag that ends downward lets
    /// go on its Open in Other Pane, which also makes a split (2026-12-02: the downward combines
    /// these tests made were that menu item, never the drop).
    private func combineCOntoA(_ app: XCUIApplication) {
        drag(row(app, "Plain Test C"), onto: tile(row(app, "Plain Test A")))
    }

    // MARK: Combine

    func testDraggingATabOntoAnotherRowMakesASplit() throws {
        let app = try launch()
        loadRows(app)
        combineCOntoA(app)
        let split = splits(app).firstMatch
        wait("one split row and B's row") { split.exists && self.rows(app).count == 1 }
        XCTAssertEqual(split.label, "Split, Plain Test A and Plain Test C", "the target on the left, the dragged tab on the right")
        let pageA = heading(app, "A"), pageC = heading(app, "C")
        wait("pages A and C side by side", timeout: 10) { pageA.exists && pageC.exists && pageA.frame.maxX <= pageC.frame.minX }
        wait("C, the dragged tab, has the focus") { (app.buttons["addressPill"].value as? String)?.hasSuffix("/c") == true }
        attachEveryScreen("combined")
    }

    func testDroppingBetweenRowsStillReorders() throws {
        let app = try launch()
        loadRows(app)
        let a = row(app, "Plain Test A"), c = row(app, "Plain Test C")
        // The top quarter of the first row: the gap above it, never onto it. (Upward, away from
        // the row's menu, which XCUITest's long press shows under the row.)
        let gap = tile(a, dy: 0.1)
        drag(c, onto: gap, rest: 0.5)
        wait("C moved to the top, three rows, no split") {
            self.splits(app).count == 0 && self.rows(app).count == 3 && c.frame.minY < a.frame.minY
        }
    }

    func testASplitRowRefusesATab() throws {
        let app = try launch()
        loadRows(app)
        combineCOntoA(app)
        let split = splits(app).firstMatch
        wait("one split") { split.exists && self.rows(app).count == 1 }
        // Onto the split's row: refused, nothing changes.
        drag(row(app, "Plain Test B"), onto: tile(split))
        // Proves nothing changes.
        pause(1)
        XCTAssertEqual(splits(app).count, 1)
        XCTAssertEqual(split.label, "Split, Plain Test A and Plain Test C", "the split keeps its two tabs")
        XCTAssertTrue(row(app, "Plain Test B").exists && rows(app).count == 1, "B is still a tab of its own")
        // The split dragged onto a tab (no split of three) is not driven here: B is the row under
        // the split, and a downward synthetic drag lets go on the split's lifted menu
        // (`combineCOntoA`). `SidebarCombine.intent`'s `pairs` refuses it (SidebarCombineTests).
    }

    func testAPrivateTabCombinesInThePrivateList() throws {
        let app = try launch(pages: [], privatePages: ["/a", "/b", "/c"])
        loadRows(app)
        combineCOntoA(app)
        let split = splits(app).firstMatch
        wait("one private split") { split.exists && self.rows(app).count == 1 }
        XCTAssertEqual(split.label, "Private, Split, Plain Test A and Plain Test C")
        attachEveryScreen("combined-private")
    }

    // MARK: Separate

    /// Shows B alone, so the split is parked and the sidebar back at its titled width: XCUITest
    /// pinches at an element's middle, which the rail (a split on screen) leaves under the page.
    private func parkSplit(_ app: XCUIApplication, _ split: XCUIElement) {
        row(app, "Plain Test B").tap()
        wait("page B alone, the rows titled", timeout: 10) {
            self.heading(app, "B").exists && !self.heading(app, "A").exists && split.frame.width > 200
        }
        split.waitForStableFrame()
    }

    func testPinchApartOnASplitRowSeparatesIt() throws {
        let app = try launch()
        loadRows(app)
        combineCOntoA(app)
        let split = splits(app).firstMatch
        wait("one split") { split.exists && self.rows(app).count == 1 }
        parkSplit(app, split)
        // XCUITest's fingers start a few points apart on a 44 pt row: scale 8 spreads them past
        // the 28 pt line, as a hand does.
        split.pinch(withScale: 8, velocity: 8)
        wait("three rows, no split") { self.rows(app).count == 3 && !split.exists }
        // The page on screen stays.
        XCTAssertTrue(heading(app, "B").exists && !heading(app, "A").exists)
        attachEveryScreen("separated")
    }

    /// ⌘Z undoes Split Tabs and ⇧⌘Z does it again; the same for Separate Tabs. Each step's
    /// opposite is registered as it runs, so the user can go back and forth. The drag's lifted
    /// menu held the keys at the drop: the browser takes them back once it ends.
    func testUndoAndRedoASplitAndASeparate() throws {
        let app = try launch()
        loadRows(app)
        combineCOntoA(app)
        let split = splits(app).firstMatch
        let isSplit = { self.splits(app).count == 1 && self.rows(app).count == 1 }
        let isSeparate = { self.splits(app).count == 0 && self.rows(app).count == 3 }
        wait("one split", until: isSplit)
        // The change registers its undo as its animation ends; nothing on screen shows that.
        pause(0.6)
        try app.typeKeyReachingPlain("z", modifierFlags: .command)
        wait("Undo Split: three tabs", until: isSeparate)
        try app.typeKeyReachingPlain("z", modifierFlags: [.command, .shift])
        wait("Redo Split: one split again", until: isSplit)
        XCTAssertEqual(split.label, "Split, Plain Test A and Plain Test C", "the same two, the same sides")

        parkSplit(app, split)
        split.pinch(withScale: 8, velocity: 8)
        wait("separated", until: isSeparate)
        // The change registers its undo as its animation ends; nothing on screen shows that.
        pause(0.6)
        try app.typeKeyReachingPlain("z", modifierFlags: .command)
        wait("Undo Separate: one split", until: isSplit)
        try app.typeKeyReachingPlain("z", modifierFlags: [.command, .shift])
        wait("Redo Separate: three tabs", until: isSeparate)
    }

    /// Open in Other Pane from a row's menu starts a split: the same Split Tabs undo and redo. A
    /// test of its own, with no drag lift under the menu: XCUITest waits 60 s for the app to idle
    /// before each step while one is held there (docs/decisions.md, "UI test idle stalls").
    func testUndoAndRedoOpenInOtherPane() throws {
        let app = try launch(extra: ["-PlainUITestNoMenuDrag"])
        loadRows(app)
        let isSplit = { self.splits(app).count == 1 && self.rows(app).count == 1 }
        let isSeparate = { self.splits(app).count == 0 && self.rows(app).count == 3 }
        row(app, "Plain Test B").tap()
        wait("page B alone") { self.heading(app, "B").exists && !self.heading(app, "C").exists }
        tile(row(app, "Plain Test C")).press(forDuration: 0.8)
        let other = app.descendants(matching: .any).matching(identifier: "sideTabs.otherPane").firstMatch
        XCTAssertTrue(other.waitFor(timeout: 4), "the row's menu offers Open in Other Pane")
        other.tap()
        wait("Open in Other Pane: one split", until: isSplit)
        // The change registers its undo as its animation ends; nothing on screen shows that.
        pause(0.6)
        try app.typeKeyReachingPlain("z", modifierFlags: .command)
        wait("Undo Split: three tabs, B on screen alone") { isSeparate() && self.heading(app, "B").exists && !self.heading(app, "C").exists }
        try app.typeKeyReachingPlain("z", modifierFlags: [.command, .shift])
        wait("Redo Split: one split again", until: isSplit)
    }

    // MARK: Captures

    /// The rows in right-to-left (titled, then the rail) and at the largest accessibility size,
    /// for reading: mirrored rows, the × capped with the title.
    func testCaptureTheRowsInRightToLeftAndAtTheLargestSize() throws {
        // Shots only, no checks: a capture, on request like the others.
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try launch(extra: SidePaneDividerTests.rightToLeft)
        wait("three rows", timeout: 30) { self.rows(app).count == 3 }
        // Settle before the shot.
        pause(1.5)
        attachEveryScreen("rtl-expanded")
        app.buttons["sideTabs.titles"].tap()
        wait("the rail") { self.sidebar(app).frame.width < 80 }
        // Settle before the shot.
        pause(1)
        attachEveryScreen("rtl-rail")
        app.terminate()

        let large = try launch(extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        wait("three rows", timeout: 30) { self.rows(large).count == 3 }
        // Settle before the shot.
        pause(1.5)
        attachEveryScreen("ax5-expanded")
    }

    func testASmallPinchLeavesTheSplit() throws {
        let app = try launch()
        loadRows(app)
        combineCOntoA(app)
        let split = splits(app).firstMatch
        wait("one split") { split.exists && self.rows(app).count == 1 }
        parkSplit(app, split)
        split.pinch(withScale: 1.05, velocity: 0.5)
        // Proves nothing changes.
        pause(1)
        XCTAssertTrue(split.exists && rows(app).count == 1, "a pinch under the line changes nothing")
    }
}
