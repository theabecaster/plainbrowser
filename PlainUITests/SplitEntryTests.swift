import UIKit
import XCTest

/// A split is one tab entry (docs/research/split-tab-entry.md): two tabs side by side merge into
/// one capsule in the strip and one row in the sidebar; the entry stays while another tab is on
/// screen and brings the split back; its menu separates the tabs, swaps their sides or closes a
/// half.
///
/// They need a window wide enough for a split in landscape: the Duo's inner screen unfolded
/// (`scripts/duo-fold.sh <sim> Open`) or an iPad, which the test turns to landscape itself.
/// Elsewhere they skip.
@MainActor
final class SplitEntryTests: XCTestCase {
    private var server: TestServer!

    private func url(_ path: String) -> String { "http://" + server.address(path) }

    /// Launches with `pages` open (the last one on screen) in Tab Layout `layout`.
    private func launch(
        pages: [String] = ["/a", "/b", "/c"], privatePages: [String] = [], layout: String = "above", extra: [String] = []
    ) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil {
            server = try TestServer()
            try server.start()
            addTeardownBlock { [server] in server?.stop() }
        }
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCUIDevice.shared.orientation = .landscapeLeft
            addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
        }
        let app = XCUIApplication.isolated()
        // No test here drags: an entry's or a row's menu opens without the drag lift under it,
        // which XCUITest would wait 60 s on (`TestIsolation.disablesMenuDrag`).
        var arguments = ["-PlainTabLayout", layout, "-PlainUITestNoMenuDrag"] + extra
        if !pages.isEmpty { arguments += ["-PlainOpen", pages.map(url).joined(separator: ",")] }
        if !privatePages.isEmpty { arguments += ["-PlainOpenPrivate", privatePages.map(url).joined(separator: ",")] }
        app.launchArguments += arguments
        app.launch()
        XCTAssertTrue(app.buttons["addressPill"].waitForExistence(timeout: 8))
        let width = app.windows.firstMatch.frame.width
        try XCTSkipUnless(width >= 900, "needs a window a split fits in (window is \(Int(width)) pt wide)")
        return app
    }

    private func wait(
        _ what: String, timeout: TimeInterval = 6, file: StaticString = #filePath, line: UInt = #line, until condition: @escaping () -> Bool
    ) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        if XCTWaiter().wait(for: [expectation], timeout: timeout) != .completed {
            // What the screen showed instead (the Duo's inner screen is not `main`).
            for (index, screen) in XCUIScreen.screens.enumerated() {
                let attachment = XCTAttachment(screenshot: screen.screenshot())
                attachment.name = "failed-\(index)"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            XCTFail(what, file: file, line: line)
        }
    }

    private func stripTabs(_ app: XCUIApplication) -> XCUIElementQuery {
        app.otherElements["tabStrip"].descendants(matching: .any).matching(identifier: "stripTab")
    }

    private func stripSplits(_ app: XCUIApplication) -> XCUIElementQuery {
        app.otherElements["tabStrip"].descendants(matching: .any).matching(identifier: "stripSplit")
    }

    private func stripTab(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        stripTabs(app).matching(NSPredicate(format: "label == %@ OR label == %@", title, "Private, \(title)")).firstMatch
    }

    private func heading(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        app.webViews.staticTexts["Page \(name)"]
    }

    private func pillShows(_ app: XCUIApplication, _ path: String) -> Bool {
        (app.buttons["addressPill"].value as? String)?.hasSuffix(path) == true
    }

    /// Three tabs with their titles in the strip and B on screen, then B opened in the other
    /// pane: C | B, B focused.
    private func openSplit(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        loadTabs(app, file: file, line: line)
        // The page menu's Open in Other Pane: B moves to the new pane, and the first pane takes
        // its neighbour, C.
        let pill = app.buttons["addressPill"]
        pill.press(forDuration: 1.0)
        let other = app.buttons["menu.otherPane"]
        XCTAssertTrue(other.waitForExistence(timeout: 3), "Open in Other Pane is not in the page menu", file: file, line: line)
        other.tap()
        let c = heading(app, "C"), pageB = heading(app, "B")
        wait("pages C and B side by side", timeout: 10, file: file, line: line) {
            c.exists && pageB.exists && c.frame.maxX <= pageB.frame.minX
        }
    }

    /// Shows each of the three tabs once, B last: a tab opened behind another loads its page
    /// (and gets its title) only when it first shows.
    private func loadTabs(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let tabs = stripTabs(app)
        wait("three tabs in the strip", timeout: 30, file: file, line: line) { tabs.count == 3 && self.heading(app, "C").exists }
        for (index, name) in [(0, "A"), (2, "C"), (1, "B")] {
            tabs.element(boundBy: index).tap()
            wait("page \(name) shows", timeout: 20, file: file, line: line) { self.heading(app, name).exists }
        }
        wait("three titled tabs", timeout: 20, file: file, line: line) {
            ["A", "B", "C"].allSatisfy { self.stripTab(app, "Plain Test \($0)").exists }
        }
    }

    private func entryMenu(_ app: XCUIApplication, pick item: String, file: StaticString = #filePath, line: UInt = #line) {
        let entry = stripSplits(app).firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 8), "no split entry in the strip", file: file, line: line)
        entry.press(forDuration: 1.0)
        let action = app.buttons[item]
        XCTAssertTrue(action.waitForExistence(timeout: 3), "\"\(item)\" is not in the entry's menu", file: file, line: line)
        action.tap()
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

    // MARK: The strip

    func testASplitIsOneEntryThatStaysAndComesBack() throws {
        let app = try launch()
        openSplit(app)
        let entry = stripSplits(app).firstMatch
        wait("the two tabs are one entry") { entry.exists && self.stripTabs(app).count == 1 }
        XCTAssertEqual(entry.label, "Split, Plain Test C and Plain Test B", "left | right as the panes are")
        XCTAssertEqual(entry.value as? String, "Selected, Plain Test B focused")
        XCTAssertTrue(entry.isSelected)
        // As wide as two tabs: nothing else in the strip moved when they merged.
        let single = stripTab(app, "Plain Test A")
        XCTAssertGreaterThan(entry.frame.width, single.frame.width * 1.9)
        shot("split-entry-on-screen")

        // Another tab shows alone; the entry stays.
        single.tap()
        let a = heading(app, "A")
        wait("page A alone") { a.exists && !self.heading(app, "B").exists && !self.heading(app, "C").exists && a.frame.minX < 100 }
        XCTAssertTrue(entry.exists, "the split is still one entry")
        XCTAssertFalse(entry.isSelected)
        XCTAssertEqual(stripTabs(app).count, 1)
        shot("split-entry-parked")

        // A tap on its left half brings the split back with that half focused.
        entry.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)).tap()
        let c = heading(app, "C"), b = heading(app, "B")
        wait("the split is back", timeout: 10) { c.exists && b.exists && c.frame.maxX <= b.frame.minX && !a.exists }
        wait("the left half has the focus") { self.pillShows(app, "/c") }
        XCTAssertEqual(entry.value as? String, "Selected, Plain Test C focused")
        // A tap on the other half of the entry moves the focus; both pages stay.
        entry.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5)).tap()
        wait("the right half has the focus") { self.pillShows(app, "/b") }
        XCTAssertTrue(c.exists && b.exists)
    }

    /// The strip stays when a split opens and when it ends: the panes changing width leaves the
    /// pages the reader left at their top there, and only the reader's scrolling takes the strip
    /// away (seen on the Duo's inner screen: the strip hid the moment a split opened).
    func testTheStripStaysWhenTheSplitOpensAndEnds() throws {
        let app = try launch()
        openSplit(app)
        stripStays(app, "the split opened")
        entryMenu(app, pick: "splitEntry.separate")
        wait("three tabs again") { self.stripTabs(app).count == 3 }
        stripStays(app, "the split ended")
    }

    /// The strip shows, and keeps showing for three seconds (a page relaid out for its new width
    /// settles in that time).
    private func stripStays(_ app: XCUIApplication, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<6 {
            let entries = stripTabs(app).allElementsBoundByIndex + stripSplits(app).allElementsBoundByIndex
            if !entries.contains(where: { $0.exists && $0.isHittable }) {
                shot("strip-gone")
                return XCTFail("the strip hid when \(what)", file: file, line: line)
            }
            usleep(500_000)
        }
    }

    func testSeparateTabsMakesTwoTabsAndShowsTheFocusedOne() throws {
        let app = try launch()
        openSplit(app)
        entryMenu(app, pick: "splitEntry.separate")
        wait("three tabs again, no entry") { self.stripTabs(app).count == 3 && self.stripSplits(app).count == 0 }
        let b = heading(app, "B")
        wait("the focused page takes the window") { b.exists && b.frame.minX < 100 && !self.heading(app, "C").exists }
        XCTAssertTrue(pillShows(app, "/b"))
        // In place: where the entry was, left then right.
        let frames = ["Plain Test A", "Plain Test C", "Plain Test B"].map { stripTab(app, $0).frame.minX }
        XCTAssertEqual(frames, frames.sorted(), "the tabs stand where the entry was, left then right")
        // Each is a tab of its own: C shows alone.
        stripTab(app, "Plain Test C").tap()
        let c = heading(app, "C")
        wait("page C alone") { c.exists && !b.exists && c.frame.minX < 100 }
    }

    func testSwapSidesTradesThePanesAndTheHalves() throws {
        let app = try launch()
        openSplit(app)
        entryMenu(app, pick: "splitEntry.swap")
        // The pages' own web views, not their headings: equal panes trade places without a resize,
        // and WebKit keeps a moved page's text where it was for accessibility (seen on the iPad).
        let c = app.webViews.containing(.staticText, identifier: "Page C").firstMatch
        let b = app.webViews.containing(.staticText, identifier: "Page B").firstMatch
        wait("B is on the left now", timeout: 20) { c.exists && b.exists && b.frame.maxX <= c.frame.minX + 1 }
        let entry = stripSplits(app).firstMatch
        wait("the entry reads B then C") { entry.label == "Split, Plain Test B and Plain Test C" }
        XCTAssertEqual(entry.value as? String, "Selected, Plain Test B focused", "the focus follows its page")
        XCTAssertTrue(pillShows(app, "/b"))
        shot("split-entry-swapped")
    }

    func testCloseLeftEndsTheSplitAndTheRightPageFillsTheWindow() throws {
        let app = try launch()
        openSplit(app)
        entryMenu(app, pick: "splitEntry.closeLeft")
        let b = heading(app, "B")
        wait("page B alone", timeout: 10) { b.exists && b.frame.minX < 100 && !self.heading(app, "C").exists }
        wait("two tabs, no entry") { self.stripTabs(app).count == 2 && self.stripSplits(app).count == 0 }
        XCTAssertFalse(stripTab(app, "Plain Test C").exists, "the left tab closed")
        XCTAssertTrue(pillShows(app, "/b"))
    }

    /// Close Split in the entry's menu: both tabs go as one close, and its Reopen brings the
    /// split back whole (docs/research/tab-model-2026-11-30.md, section 5).
    func testCloseSplitClosesBothAsOneAndReopenBringsTheSplitBack() throws {
        let app = try launch()
        openSplit(app)
        entryMenu(app, pick: "splitEntry.closeSplit")
        let a = heading(app, "A")
        wait("page A alone", timeout: 10) { a.exists && !self.heading(app, "B").exists && !self.heading(app, "C").exists }
        wait("one tab, no entry") { self.stripTabs(app).count == 1 && self.stripSplits(app).count == 0 }
        let reopen = app.buttons["toastButton"]
        XCTAssertTrue(reopen.waitForExistence(timeout: 3), "Close Split offers Reopen")
        reopen.tap()
        let c = heading(app, "C"), b = heading(app, "B")
        wait("the split is back", timeout: 10) {
            self.stripSplits(app).count == 1 && c.exists && b.exists && c.frame.maxX <= b.frame.minX
        }
    }

    func testCloseRightEndsTheSplitAndTheLeftPageFillsTheWindow() throws {
        let app = try launch()
        openSplit(app)
        entryMenu(app, pick: "splitEntry.closeRight")
        let c = heading(app, "C")
        wait("page C alone", timeout: 10) { c.exists && c.frame.minX < 100 && !self.heading(app, "B").exists }
        wait("two tabs, no entry") { self.stripTabs(app).count == 2 && self.stripSplits(app).count == 0 }
        XCTAssertFalse(stripTab(app, "Plain Test B").exists, "the right tab closed")
        wait("the bar is the remaining page's") { self.pillShows(app, "/c") }
    }

    /// Taps the close button of `half` (0 left, 1 right) on the split's entry in the strip: each
    /// half has its own at its trailing end while the split is on screen (owner, 2026-11-30: "I
    /// cant even close the other pane, only one is closable").
    private func tapClose(_ app: XCUIApplication, half: Int, file: StaticString = #filePath, line: UInt = #line) {
        let entry = stripSplits(app).firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 8), "no split entry in the strip", file: file, line: line)
        // 22 pt in from the half's trailing end: the middle of its 44 pt close button.
        let x = (CGFloat(half + 1) * entry.frame.width / 2 - 22) / entry.frame.width
        entry.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.5)).tap()
    }

    func testTheUnfocusedHalfClosesWithItsOwnButton() throws {
        let app = try launch()
        openSplit(app)
        // C | B, B focused: C's own close, without focusing it first.
        tapClose(app, half: 0)
        let b = heading(app, "B")
        wait("page B alone", timeout: 10) { b.exists && b.frame.minX < 100 && !self.heading(app, "C").exists }
        wait("two tabs, no entry") { self.stripTabs(app).count == 2 && self.stripSplits(app).count == 0 }
        XCTAssertFalse(stripTab(app, "Plain Test C").exists, "the left tab closed")
        XCTAssertTrue(pillShows(app, "/b"))
    }

    func testTheFocusedHalfClosesWithItsOwnButton() throws {
        let app = try launch()
        openSplit(app)
        tapClose(app, half: 1)
        let c = heading(app, "C")
        wait("page C alone", timeout: 10) { c.exists && c.frame.minX < 100 && !self.heading(app, "B").exists }
        wait("two tabs, no entry") { self.stripTabs(app).count == 2 && self.stripSplits(app).count == 0 }
        XCTAssertFalse(stripTab(app, "Plain Test B").exists, "the right tab closed")
        wait("the bar is the remaining page's") { self.pillShows(app, "/c") }
    }

    func testMenuOfAParkedEntrySeparatesWithoutTouchingThePage() throws {
        let app = try launch()
        openSplit(app)
        stripTab(app, "Plain Test A").tap()
        let a = heading(app, "A")
        wait("page A alone") { a.exists && !self.heading(app, "B").exists }
        entryMenu(app, pick: "splitEntry.swap")
        let entry = stripSplits(app).firstMatch
        wait("the entry's halves traded places") { entry.label == "Split, Plain Test B and Plain Test C" }
        XCTAssertTrue(a.exists, "the page on screen stays")
        entryMenu(app, pick: "splitEntry.separate")
        wait("three tabs, no entry") { self.stripTabs(app).count == 3 && self.stripSplits(app).count == 0 }
        XCTAssertTrue(a.exists && pillShows(app, "/a"), "the page on screen stays")
    }

    func testVoiceOverActionsOnTheEntry() throws {
        let app = try launch()
        openSplit(app)
        let entry = stripSplits(app).firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 3))
        XCTAssertTrue(entry.label.contains("Plain Test C") && entry.label.contains("Plain Test B"), "it reads both titles")
        // The entry and both pages are reachable: the split is on screen, not a hidden pane.
        XCTAssertTrue(heading(app, "C").isHittable && heading(app, "B").isHittable)
    }

    // MARK: The sidebar

    func testSidebarShowsTheSplitAsOneRow() throws {
        let app = try launch(layout: "left")
        let sidebar = app.otherElements["sideTabs"]
        let rows = sidebar.descendants(matching: .any).matching(identifier: "sideTab")
        wait("three rows", timeout: 30) { rows.count == 3 && self.heading(app, "C").exists }
        for (index, name) in [(1, "B"), (0, "A"), (2, "C")] {
            rows.element(boundBy: index).tap()
            wait("page \(name) shows", timeout: 20) { self.heading(app, name).exists }
        }
        let rowB = rows.matching(NSPredicate(format: "label == %@", "Plain Test B")).firstMatch
        wait("B's row has its title", timeout: 20) { rowB.exists }
        rowB.press(forDuration: 1.0)
        let other = app.buttons["sideTabs.otherPane"]
        XCTAssertTrue(other.waitForExistence(timeout: 3))
        other.tap()
        let c = heading(app, "C"), b = heading(app, "B")
        wait("pages C and B side by side", timeout: 10) { c.exists && b.exists && c.frame.maxX <= b.frame.minX }
        let split = sidebar.descendants(matching: .any).matching(identifier: "sideSplit").firstMatch
        wait("one row for the split") { split.exists && rows.count == 1 }
        XCTAssertEqual(split.label, "Split, Plain Test C and Plain Test B")
        XCTAssertGreaterThan(split.frame.height, rows.firstMatch.frame.height * 1.9, "two tabs tall")
        shot("split-row-on-screen")

        // Another tab, then back through the row.
        rows.firstMatch.tap()
        let a = heading(app, "A")
        wait("page A alone") { a.exists && !b.exists && !c.exists }
        XCTAssertTrue(split.exists)
        shot("split-row-parked")
        split.tap()
        wait("the split is back", timeout: 10) { c.exists && b.exists && c.frame.maxX <= b.frame.minX }

        // Its menu separates.
        split.press(forDuration: 1.0)
        let separate = app.buttons["splitEntry.separate"]
        XCTAssertTrue(separate.waitForExistence(timeout: 3))
        separate.tap()
        wait("three rows again") { rows.count == 3 && !split.exists }
    }

    // MARK: Private

    func testAPrivateSplitIsOneEntryInThePrivateStrip() throws {
        let app = try launch(pages: ["/a"], privatePages: ["/a", "/b", "/c"])
        wait("the private tabs are listed", timeout: 30) {
            self.stripTabs(app).count == 3 && app.buttons["addressPill"].label == "Private Address"
        }
        openSplit(app)
        let entry = stripSplits(app).firstMatch
        wait("one private entry") { entry.exists && self.stripTabs(app).count == 1 }
        XCTAssertEqual(entry.label, "Private, Split, Plain Test C and Plain Test B")
        shot("split-entry-private")
        entryMenu(app, pick: "splitEntry.separate")
        wait("three private tabs again") { self.stripTabs(app).count == 3 && self.stripSplits(app).count == 0 }
        XCTAssertEqual(app.buttons["addressPill"].label, "Private Address", "still private")
    }

    // MARK: Relaunch

    func testAParkedSplitComesBackAfterARelaunch() throws {
        var app = try launch(extra: ["-PlainTestStore", "-PlainResetStore"])
        openSplit(app)
        stripTab(app, "Plain Test A").tap()
        let a = heading(app, "A")
        wait("page A alone") { a.exists && !self.heading(app, "B").exists }
        // The session is written off the main thread, at once.
        Thread.sleep(forTimeInterval: 1.5)
        app.terminate()
        app = try launch(pages: [], extra: ["-PlainTestStore"])
        let entry = stripSplits(app).firstMatch
        wait("the entry is back", timeout: 15) { entry.exists && self.stripTabs(app).count == 1 }
        XCTAssertEqual(entry.label, "Split, Plain Test C and Plain Test B")
        // The launch may open the search field over the restored page.
        if app.buttons["search.cancel"].exists { app.buttons["search.cancel"].tap() }
        entry.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5)).tap()
        let c = heading(app, "C"), b = heading(app, "B")
        wait("the split shows again", timeout: 15) { c.exists && b.exists && c.frame.maxX <= b.frame.minX }
    }
}
