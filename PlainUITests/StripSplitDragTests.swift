import XCTest

/// The strip's split gestures, the sidebar's turned horizontal (owner, 2026-12-02: "hover a tab
/// over another one and make them one split session as well as some other gesture to split them
/// back into individuals"): a tab dragged onto the middle of another tab and rested there becomes
/// one split with it, the target on the left, the dragged tab on the right and focused; a split's
/// entry refuses a tab; a pinch apart on a split's entry separates it. Reordering between tabs is
/// `TabReorderTests`.
///
/// They need a window a split fits in: the Duo's inner screen unfolded (`scripts/duo-fold.sh <sim>
/// Open`) or an iPad, which the test turns to landscape itself. Elsewhere they skip.
@MainActor
final class StripSplitDragTests: XCTestCase {
    private var server: TestServer!

    private func url(_ path: String) -> String { "http://" + server.address(path) }

    private func launch(_ extra: [String] = []) throws -> XCUIApplication {
        continueAfterFailure = false
        server = try TestServer()
        try server.start()
        addTeardownBlock { [server] in server?.stop() }
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCUIDevice.shared.orientation = .landscapeLeft
            addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
        }
        let app = XCUIApplication.isolated()
        app.launchArguments += [
            "-PlainInMemoryStore", "-PlainTabLayout", "above", "-PlainOpen", ["/a", "/b", "/c"].map(url).joined(separator: ","),
        ] + extra
        app.launch()
        XCTAssertTrue(app.buttons["addressPill"].waitForExistence(timeout: 8))
        let width = app.windows.firstMatch.frame.width
        try XCTSkipUnless(width >= 900, "needs a window a split fits in (window is \(Int(width)) pt wide)")
        return app
    }

    private func wait(
        _ what: String, timeout: TimeInterval = 8, file: StaticString = #filePath, line: UInt = #line, until condition: @escaping () -> Bool
    ) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        if XCTWaiter().wait(for: [expectation], timeout: timeout) != .completed {
            shot("failed")
            XCTFail(what, file: file, line: line)
        }
    }

    private func shot(_ name: String) {
        for screen in XCUIScreen.screens {
            let image = screen.screenshot()
            let size = image.image.size
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = XCUIScreen.screens.count > 1 ? "\(name)@\(Int(size.width))x\(Int(size.height))" : name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    private func strip(_ app: XCUIApplication) -> XCUIElement { app.otherElements["tabStrip"] }

    private func tabs(_ app: XCUIApplication) -> XCUIElementQuery {
        strip(app).descendants(matching: .any).matching(identifier: "stripTab")
    }

    private func splits(_ app: XCUIApplication) -> XCUIElementQuery {
        strip(app).descendants(matching: .any).matching(identifier: "stripSplit")
    }

    private func tab(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        tabs(app).matching(NSPredicate(format: "label == %@", title)).firstMatch
    }

    private func heading(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        app.webViews.staticTexts["Page \(name)"]
    }

    /// Shows each tab once: a tab opened behind another loads its page (and its title) only when
    /// it first shows.
    private func loadTabs(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        wait("three tabs", timeout: 30, file: file, line: line) { self.tabs(app).count == 3 }
        for (index, name) in [(0, "A"), (2, "C"), (1, "B")] {
            tabs(app).element(boundBy: index).tap()
            wait("page \(name) shows", timeout: 20, file: file, line: line) { self.heading(app, name).exists }
        }
        wait("titled tabs", timeout: 20, file: file, line: line) {
            ["A", "B", "C"].allSatisfy { self.tab(app, "Plain Test \($0)").exists }
        }
    }

    private func middle(_ element: XCUIElement) -> XCUICoordinate {
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    }

    /// Holds `from`, moves onto the middle of `onto` and rests there past the dwell, then lets go.
    private func drag(_ from: XCUIElement, onto: XCUIElement, rest: TimeInterval = 0.8) {
        middle(from).press(forDuration: 0.8, thenDragTo: middle(onto), withVelocity: .slow, thenHoldForDuration: rest)
        // The drop's moment, to find the landing in a recording made alongside (`simctl io recordVideo`).
        print("[ssd] dropped \(Date().timeIntervalSince1970)")
    }

    private func combine(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        drag(tab(app, "Plain Test A"), onto: tab(app, "Plain Test C"))
        let split = splits(app).firstMatch
        wait("one split entry and B's tab", file: file, line: line) { split.exists && self.tabs(app).count == 1 }
        return split
    }

    func testDraggingATabOntoAnotherTabMakesASplit() throws {
        let app = try launch()
        loadTabs(app)
        let split = combine(app)
        XCTAssertEqual(split.label, "Split, Plain Test C and Plain Test A", "the target on the left, the dragged tab on the right")
        let pageC = heading(app, "C"), pageA = heading(app, "A")
        wait("pages C and A side by side", timeout: 10) { pageC.exists && pageA.exists && pageC.frame.maxX <= pageA.frame.minX }
        wait("A, the dragged tab, has the focus") { (app.buttons["addressPill"].value as? String)?.hasSuffix("/a") == true }
        shot("combined")
        // Parked: the joined icons on their shared plate.
        tab(app, "Plain Test B").tap()
        wait("page B alone", timeout: 10) { self.heading(app, "B").exists && !self.heading(app, "A").exists }
        Thread.sleep(forTimeInterval: 1)
        shot("parked")
    }

    /// A tab moved in the strip, once the tip's time has come (forced here): the one-time tip
    /// over the strip says a tab dropped on another makes a split.
    func testSplitTipAfterATabDrag() throws {
        let app = try launch(["-PlainShowTip", "split"])
        loadTabs(app)
        let from = tab(app, "Plain Test A"), to = tab(app, "Plain Test C")
        // Past C's far edge, not its middle: a move, not a split.
        middle(from).press(
            forDuration: 0.8, thenDragTo: to.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)),
            withVelocity: .default, thenHoldForDuration: 0.4
        )
        XCTAssertTrue(app.staticTexts["Drop a Tab on Another"].waitForExistence(timeout: 5), "the split tip shows after a drag")
        XCTAssertEqual(splits(app).count, 0, "a move made no split")
        Thread.sleep(forTimeInterval: 0.8)
        shot("split-tip")
    }

    func testASplitEntryRefusesATab() throws {
        let app = try launch()
        loadTabs(app)
        let split = combine(app)
        // Onto the split's entry: refused, nothing changes.
        drag(tab(app, "Plain Test B"), onto: split)
        Thread.sleep(forTimeInterval: 1)
        XCTAssertEqual(splits(app).count, 1)
        XCTAssertEqual(split.label, "Split, Plain Test C and Plain Test A", "the split keeps its two tabs")
        XCTAssertTrue(tab(app, "Plain Test B").exists && tabs(app).count == 1, "B is still a tab of its own")
        // The split dragged onto a tab: no split of three.
        drag(split, onto: tab(app, "Plain Test B"))
        Thread.sleep(forTimeInterval: 1)
        XCTAssertEqual(splits(app).count, 1)
        XCTAssertEqual(tabs(app).count, 1)
    }

    func testPinchApartOnASplitEntrySeparatesIt() throws {
        let app = try launch()
        loadTabs(app)
        let split = combine(app)
        // A small pinch, under the line, changes nothing.
        split.pinch(withScale: 1.05, velocity: 0.5)
        Thread.sleep(forTimeInterval: 1)
        XCTAssertTrue(split.exists && tabs(app).count == 1, "a pinch under the line leaves the split")
        // XCUITest's fingers start a few points apart: scale 8 spreads them past the 28 pt line,
        // as a hand does.
        split.pinch(withScale: 8, velocity: 8)
        wait("three tabs, no split") { self.tabs(app).count == 3 && self.splits(app).count == 0 }
        shot("separated")
    }
}
