import UIKit
import XCTest

/// A split is one card in the wide switcher (docs/research/tab-model-2026-11-30.md, F5 and
/// section 6.1): its two pages side by side at a seam, one × (Close Split), one menu, one swipe;
/// closing it is one close that Reopen brings back as the split; a split on screen survives a
/// relaunch.
///
/// They need a window a split fits in: the Duo's inner screen unfolded (`scripts/duo-fold.sh
/// <sim> Open`) or an iPad, which the test turns to landscape itself. Elsewhere they skip.
@MainActor
final class SplitCardTests: XCTestCase {
    private var server: TestServer!

    private func url(_ path: String) -> String { "http://" + server.address(path) }

    /// `dragsCards`: the cards keep their drag lift (a test that drags); otherwise a card's menu
    /// opens without it, which XCUITest would wait 60 s on (`TestIsolation.disablesMenuDrag`).
    private func launch(pages: [String] = ["/a", "/b", "/c"], extra: [String] = [], dragsCards: Bool = false) throws -> XCUIApplication {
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
        var arguments = ["-PlainTabLayout", "above"] + (dragsCards ? [] : ["-PlainUITestNoMenuDrag"]) + extra
        if !pages.isEmpty { arguments += ["-PlainOpen", pages.map(url).joined(separator: ",")] }
        app.launchArguments += arguments
        app.launch()
        XCTAssertTrue(app.buttons["addressPill"].waitFor(timeout: 8))
        let width = app.windows.firstMatch.frame.width
        try XCTSkipUnless(width >= 900, "needs a window a split fits in (window is \(Int(width)) pt wide)")
        return app
    }

    private func wait(
        _ what: String, timeout: TimeInterval = 6, file: StaticString = #filePath, line: UInt = #line, until condition: @escaping () -> Bool
    ) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        if fastWait(for: [expectation], timeout: timeout) != .completed {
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

    private func heading(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        app.webViews.staticTexts["Page \(name)"]
    }

    private func cards(_ app: XCUIApplication) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(identifier: "tabCard")
    }

    /// Each tab shown once (B last), then B opened in the other pane: C | B, B focused.
    private func openSplit(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let tabs = stripTabs(app)
        wait("three tabs in the strip", timeout: 30, file: file, line: line) { tabs.count == 3 && self.heading(app, "C").exists }
        for (index, name) in [(0, "A"), (2, "C"), (1, "B")] {
            tabs.element(boundBy: index).tap()
            wait("page \(name) shows", timeout: 20, file: file, line: line) { self.heading(app, name).exists }
        }
        let pill = app.buttons["addressPill"]
        pill.press(forDuration: 1.0)
        let other = app.buttons["menu.otherPane"]
        XCTAssertTrue(other.waitFor(timeout: 3), "Open in Other Pane is not in the page menu", file: file, line: line)
        other.tap()
        let c = heading(app, "C"), b = heading(app, "B")
        wait("pages C and B side by side", timeout: 10, file: file, line: line) { c.exists && b.exists && c.frame.maxX <= b.frame.minX }
    }

    private func openSwitcher(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        app.openSwitcher()
        XCTAssertTrue(app.buttons["galleryDone"].waitFor(timeout: 5), "the switcher opened", file: file, line: line)
    }

    private func card(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        cards(app).matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
    }

    // MARK: One card

    /// The split's two pages sit side by side at a seam as one card, with one ×: Close Split.
    func testASplitIsOneCardWithOneClose() throws {
        let app = try launch()
        openSplit(app)
        openSwitcher(app)
        let c = card(app, "Plain Test C"), b = card(app, "Plain Test B"), a = card(app, "Plain Test A")
        wait("three pages as cards") { a.exists && b.exists && c.exists }
        XCTAssertEqual(app.buttons.matching(identifier: "closeSplit").count, 1, "one × for the split")
        XCTAssertEqual(c.value as? String, "Split with Plain Test B")
        // The halves meet at a seam narrower than the grid's gap, in one row.
        XCTAssertEqual(c.frame.midY, b.frame.midY, accuracy: 1, "one row")
        let seam = b.frame.minX - c.frame.maxX
        XCTAssertLessThan(seam, 10, "the halves read as one card (seam \(seam))")
        // One card wide (owner, 2026-12-01: "One card wide, same scale").
        XCTAssertEqual(b.frame.maxX - c.frame.minX, a.frame.width, accuracy: 3, "the split takes one card's width")
        attachEveryScreen("split-card")
        // A tap on a half brings the split back with that half focused.
        c.tap()
        let pageC = heading(app, "C"), pageB = heading(app, "B")
        wait("the split shows again", timeout: 10) { pageC.exists && pageB.exists && pageC.frame.maxX <= pageB.frame.minX }
    }

    /// Close Split closes both as one close; the switcher's Reopen brings the split back whole.
    func testCloseSplitIsOneCloseAndReopenBringsTheSplitBack() throws {
        let app = try launch()
        openSplit(app)
        openSwitcher(app)
        let close = app.buttons["closeSplit"]
        XCTAssertTrue(close.waitFor(timeout: 5))
        close.tap()
        wait("only A is left") { self.cards(app).count == 1 && self.card(app, "Plain Test A").exists }
        let reopen = app.buttons["reopenTab"]
        XCTAssertTrue(reopen.waitFor(timeout: 3), "a split of pages offers Reopen")
        reopen.tap()
        wait("the split card is back", timeout: 8) {
            self.cards(app).count == 3 && app.buttons.matching(identifier: "closeSplit").count == 1
        }
    }

    /// The split card's menu: Separate Tabs makes two cards of their own.
    func testTheSplitCardsMenuSeparates() throws {
        let app = try launch()
        openSplit(app)
        openSwitcher(app)
        let c = card(app, "Plain Test C")
        XCTAssertTrue(c.waitFor(timeout: 5))
        c.press(forDuration: 1.0)
        let separate = app.buttons["splitCard.separate"]
        XCTAssertTrue(separate.waitFor(timeout: 3), "Separate Tabs is in the split card's menu")
        XCTAssertTrue(app.buttons["splitCard.close"].exists, "Close Split is in the menu")
        separate.tap()
        wait("three cards of their own") {
            self.cards(app).count == 3 && app.buttons.matching(identifier: "closeSplit").count == 0
        }
    }

    /// Close Other Tabs on a split card keeps the whole card: both halves stay, A goes.
    func testCloseOtherTabsOnASplitCardKeepsBothHalves() throws {
        let app = try launch()
        openSplit(app)
        openSwitcher(app)
        let c = card(app, "Plain Test C")
        XCTAssertTrue(c.waitFor(timeout: 5))
        c.press(forDuration: 1.0)
        let others = app.buttons["menu.closeOtherTabs"]
        XCTAssertTrue(others.waitFor(timeout: 3), "Close Other Tabs is in the split card's menu")
        XCTAssertEqual(others.label, "Close 1 Other Tab", "only A: the split's halves are one entry")
        others.tap()
        wait("A gone, the split card whole") {
            self.cards(app).count == 2 && !self.card(app, "Plain Test A").exists
                && app.buttons.matching(identifier: "closeSplit").count == 1
        }
    }

    /// The split card drags as one, by either half, as the strip and the sidebar move a split
    /// whole: dropped on A's place, both halves land there together, still one card, and the list
    /// keeps them side by side.
    func testTheSplitCardDragsAsOne() throws {
        let app = try launch(dragsCards: true)
        openSplit(app)
        openSwitcher(app)
        let c = card(app, "Plain Test C"), b = card(app, "Plain Test B"), a = card(app, "Plain Test A")
        wait("three pages as cards") { a.exists && b.exists && c.exists }
        XCTAssertLessThan(a.frame.midX, c.frame.midX, "A comes first")
        // Picked up by its right half, held on A's place long enough for a picture of the lift.
        b.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)).press(
            forDuration: 1.0, thenDragTo: a.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.6)),
            withVelocity: .slow, thenHoldForDuration: 2.0
        )
        wait("the split card sits before A, whole", timeout: 8) {
            c.frame.maxX <= b.frame.minX && b.frame.maxX < a.frame.minX + 1
                && app.buttons.matching(identifier: "closeSplit").count == 1
        }
        attachEveryScreen("split-card-dragged")
        // The strip reads the same list: the split's entry first, then A.
        app.buttons["galleryDone"].tap()
        let strip = app.otherElements["tabStrip"]
        let entry = strip.descendants(matching: .any).matching(identifier: "stripSplit").firstMatch
        let tabA = strip.descendants(matching: .any).matching(identifier: "stripTab").firstMatch
        wait("the strip shows the split before A") { entry.exists && tabA.exists && entry.frame.maxX <= tabA.frame.minX }
    }

    // MARK: Relaunch

    /// A split on screen comes back on screen after a relaunch, and stays one card.
    func testASplitOnScreenSurvivesARelaunch() throws {
        var app = try launch(extra: ["-PlainTestStore", "-PlainResetStore"])
        openSplit(app)
        // The session is written off the main thread, at once.
        pause(1.5)
        app.terminate()
        app = try launch(pages: [], extra: ["-PlainTestStore"])
        if app.buttons["search.cancel"].waitFor(timeout: 3) { app.buttons["search.cancel"].tap() }
        let c = heading(app, "C"), b = heading(app, "B")
        wait("the split shows again", timeout: 20) { c.exists && b.exists && c.frame.maxX <= b.frame.minX }
        openSwitcher(app)
        wait("one split card") { app.buttons.matching(identifier: "closeSplit").count == 1 }
    }

    /// A split of two sleeping pages (a relaunch left it off screen) opened from its card over a
    /// slow network: each half shows its card's picture until its page answers, never an empty sheet.
    func testASleepingSplitShowsItsPicturesUntilItsPagesAnswer() throws {
        var app = try launch(pages: ["/c", "/launch-slow", "/launch-slow"], extra: ["-PlainTestStore", "-PlainResetStore"])
        let tabs = stripTabs(app)
        let pages = app.webViews.staticTexts.matching(identifier: "Launch Page")
        wait("three tabs in the strip", timeout: 30) { tabs.count == 3 && pages.count == 1 }
        tabs.element(boundBy: 0).tap()
        wait("page C", timeout: 20) { self.heading(app, "C").exists && pages.count == 0 }
        for index in [2, 1] {
            tabs.element(boundBy: index).tap()
            wait("page \(index) shows", timeout: 20) { pages.count == 1 }
            // Its own page, not the last tab's on its way out: a later answer takes 5 s.
            pause(6)
        }
        app.buttons["addressPill"].press(forDuration: 1.0)
        let other = app.buttons["menu.otherPane"]
        XCTAssertTrue(other.waitFor(timeout: 3))
        other.tap()
        wait("side by side", timeout: 10) { pages.count == 2 }
        pause(1)
        tabs.element(boundBy: 0).tap()
        wait("page C alone", timeout: 10) { self.heading(app, "C").exists && pages.count == 0 }
        pause(1.5)
        app.terminate()

        app = try launch(pages: [], extra: ["-PlainTestStore"])
        if app.buttons["search.cancel"].waitFor(timeout: 3) { app.buttons["search.cancel"].tap() }
        openSwitcher(app)
        let half = card(app, "Plain Launch")
        XCTAssertTrue(half.waitFor(timeout: 5), "the split's card")
        attachEveryScreen("sleeping-split-1-card")
        half.tap()
        XCTAssertTrue(app.buttons["galleryDone"].waitForNonExistence(timeout: 5))
        attachEveryScreen("sleeping-split-2-landed")
        let after = app.webViews.staticTexts.matching(identifier: "Launch Page")
        wait("both pages answered", timeout: 20) { after.count == 2 }
        pause(1)
        attachEveryScreen("sleeping-split-3-answered")
    }
}
