import XCTest

/// Pictures and the film of the tab switcher over a page with the side pane open (owner,
/// 2026-12-22: nothing stands beside the switcher): the page beside the pane, the switcher at
/// rest, and the page and pane back, with Reader, a chat, the whole width, the sidebar, a split
/// and a private page. On a phone and the closed Duo: the page and the switcher, for "unchanged".
/// For design review: skips itself unless `PLAIN_CAPTURE=1` reaches the runner. Film it with
/// `scripts/matrix.sh --record --rows duo-inner,ipad-mini -only-testing:PlainUITests/SwitcherNoPaneCaptureTests`.
@MainActor
final class SwitcherNoPaneCaptureTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        continueAfterFailure = true
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        server = try startTestServer()
    }

    private var pages: String { ["/a", "/b", "/pinch-article", "/article"].map { "http://" + server.address($0) }.joined(separator: ",") }

    func testCapture1Reader() { walk("1-reader", ["-PlainSidePane", "reader"], waits: "sidePane.readerView") }

    func testCapture2Messages() {
        walk("2-chat", ["-PlainMessagesFixtures", "-PlainMessagesOpen", "conversation:0"], waits: "chat.conversation")
    }

    func testCapture3FullWidth() { walk("3-full", ["-PlainSidePane", "history", "-PlainSidePaneWidth", "full"]) }

    func testCapture4Sidebar() {
        walk("4-sidebar", ["-PlainSidePane", "reader", "-PlainTabLayout", "left", "-PlainSidebar", "expanded"], sidebar: true)
    }

    func testCapture5Split() { walk("5-split", ["-PlainSplit", "-PlainSidePane", "history"]) }

    func testCapture6Private() throws {
        let app = launch(["-PlainSidePane", "history"])
        guard app.otherElements["sidePane"].waitFor(timeout: 15) else { throw XCTSkip("no side pane on this screen") }
        app.openSwitcher()
        app.buttons["galleryPrivate"].tap()
        pause(1)
        shot("6-private-empty")
        app.buttons["New Private Tab"].firstMatch.tap()
        app.go(to: server.address("/long"), heading: "Long Read")
        pause(1.5)
        turn(app, "6-private")
        app.terminate()
    }

    /// A tab with no picture yet, picked: the film shows its card's face grow into the page.
    func testCapture7CardFace() {
        let app = launch([])
        pause(2)
        app.openSwitcher()
        guard app.scrollViews["tabGallery"].waitFor(timeout: 5) else { return XCTFail("the switcher opens") }
        pause(1)
        shot("7-face-1-switcher")
        // Never shown, so never drawn. On a phone it lies under the card in front, its left edge out.
        let cards = app.scrollViews["tabGallery"].descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == 'tabCard' AND NOT label CONTAINS 'Quiet'"))
        guard cards.firstMatch.waitFor(timeout: 5) else { return XCTFail("a card with no picture") }
        let nearest = cards.element(boundBy: cards.count - 1)
        print("face: tap at \(Date().timeIntervalSince1970)")
        nearest.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.5)).tap()
        pause(2)
        shot("7-face-2-page")
        app.terminate()
    }

    /// The same with a private tab: its card's face is dark in either appearance, and stays so.
    func testCapture8PrivateFace() {
        let app = launch([])
        app.openSwitcher()
        app.buttons["galleryPrivate"].tap()
        let newTab = app.buttons["New Private Tab"].firstMatch
        guard newTab.waitFor(timeout: 5) else { return XCTFail("the private side opens") }
        newTab.tap()
        app.go(to: server.address("/a"), heading: "Page A")
        let link = app.webViews.links["Go to B"], item = app.buttons["linkMenu.openInBackground"]
        for _ in 0..<2 where !item.exists {
            link.press(forDuration: 1.2)
            _ = item.waitFor(timeout: 6)
        }
        guard item.exists else { return XCTFail("the link menu offers Open in Background") }
        item.tap()
        pause(2)
        app.openSwitcher()
        let card = app.scrollViews["tabGallery"].descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == 'tabCard' AND label CONTAINS 'Test B'")).firstMatch
        guard card.waitFor(timeout: 5) else { return XCTFail("the private tab that was never shown has a card") }
        pause(1)
        shot("8-private-face-1-switcher")
        print("face: tap at \(Date().timeIntervalSince1970)")
        card.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.5)).tap()
        pause(2)
        shot("8-private-face-2-page")
        app.terminate()
    }

    private func launch(_ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainSeedHistory", "-PlainNoLaunchSearch", "-PlainOpen", pages] + arguments
        app.launch()
        if ProcessInfo.processInfo.environment["PLAIN_MATRIX_ORIENTATION"] == "landscape" {
            XCUIDevice.shared.orientation = .landscapeLeft
        }
        XCTAssertTrue(app.waitForFirstScreen())
        return app
    }

    private func walk(_ name: String, _ arguments: [String], waits place: String = "sidePane", sidebar: Bool = false) {
        let app = launch(arguments)
        _ = app.descendants(matching: .any)[place].firstMatch.waitFor(timeout: 12)
        pause(3)
        turn(app, name, sidebar: sidebar)
        app.terminate()
    }

    /// The page, the switcher, back by Done, in again and back by another card.
    private func turn(_ app: XCUIApplication, _ name: String, sidebar: Bool = false) {
        let open = {
            if sidebar, app.buttons["sideTabs.allTabs"].exists { app.buttons["sideTabs.allTabs"].tap() } else { app.openSwitcher() }
        }
        shot("\(name)-1-page")
        // A chat fills a phone's window: there is no switcher to open from it.
        guard !name.contains("chat") || app.windows.firstMatch.frame.width > 600 else { return }
        open()
        guard app.scrollViews["tabGallery"].waitFor(timeout: 5) else { return shot("\(name)-2-no-switcher") }
        pause(1)
        shot("\(name)-2-switcher")
        let done = app.buttons["galleryDone"]
        if done.exists { done.tap() }
        pause(1.5)
        shot("\(name)-3-back")
        open()
        guard app.scrollViews["tabGallery"].waitFor(timeout: 5) else { return }
        pause(1)
        let cards = app.scrollViews["tabGallery"].descendants(matching: .any).matching(identifier: "tabCard")
        if cards.count > 1 { cards.element(boundBy: 0).tap() }
        pause(1.5)
        shot("\(name)-4-picked")
    }

    private func shot(_ name: String) { attachEveryScreen("nopane-\(name)") }
}
