import XCTest

/// An ordinary web link in a chat (owner, 2026-12-26: "when I open regular non social links from
/// messages should open a new tab with that link and dismiss messages. rn it's doing something
/// weird and opening a tab I had previously closed"). Each tap opens one new tab that loads that
/// link, whether the message shows it as a card or as text, and never a page seen before.
/// The local server stands in for the site.
@MainActor
final class ChatLinksTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        continueAfterFailure = false
        server = try TestServer()
        try server.start()
    }

    override func tearDown() async throws {
        server?.stop()
    }

    /// The page a link opened was read on, then closed: the same link tapped again opens the
    /// link's own page in a new tab, not the page that was closed.
    func testALinkCardTappedAgainNeverBringsBackTheClosedPage() throws {
        let app = launch()
        openChat(app)
        tapCard(app)
        app.waitForPage("Page A")
        app.webViews.links["Go to B"].firstMatch.tap()
        app.waitForPage("Page B")
        shot(app, "1-page-b")
        closeWhatTheLinkOpened(app)
        openChat(app)
        shot(app, "2-chat-again")
        tapCard(app)
        pause(3)
        shot(app, "3-second-tap")
        XCTAssertFalse(app.webViews.staticTexts["Page B"].firstMatch.exists, "the page that was closed is not back")
        app.waitForPage("Page A")
        app.terminate()
    }

    /// A card's tap: one new tab, on screen, and Messages out of the way.
    func testALinkCardOpensANewTab() throws {
        let app = launch()
        let before = tabCount(app)
        openChat(app)
        shot(app, "card-tap-0-before")
        tapCard(app)
        for index in 1...5 { shot(app, "card-tap-\(index)") }
        app.waitForPage("Page A")
        pause(1)
        shot(app, "card-new-tab")
        assertInATab(app, tabs: before + 1)
        app.terminate()
    }

    /// The same for a link in a message's text, after a tab was closed by hand.
    func testATextLinkOpensANewTabAfterOneWasClosed() throws {
        let app = launch()
        app.pickInTabsMenu("menu.newTab")
        app.go(to: server.address("/b"), heading: "Page B")
        app.pickInTabsMenu("menu.closeTab")
        app.waitForPage("Long Read")
        let before = tabCount(app)
        openChat(app)
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 5), "the chat's field")
        app.tapMiddle(of: field)
        field.typeText("http://" + server.address("/a"))
        app.buttons["chat.composer.send"].firstMatch.tap()
        let bubble = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", server.address("/a")))
        XCTAssertTrue(waitUntil(timeout: 10) { bubble.allElementsBoundByIndex.contains { $0.identifier != "chat.composer.field" && $0.isHittable } })
        pause(1)
        shot(app, "text-1-bubble")
        let sent = bubble.allElementsBoundByIndex.last { $0.identifier != "chat.composer.field" && $0.isHittable }
        app.tapMiddle(of: try XCTUnwrap(sent))
        app.waitForPage("Page A")
        pause(1)
        shot(app, "text-2-tab")
        assertInATab(app, tabs: before + 1)
        app.terminate()
    }

    /// Two quick taps are one tab; the same link later is one more. Closing it lands on the page
    /// that was there, and Messages opened again is the same chat with its draft.
    func testQuickTapsOpenOneTabAndTheWayBackIsKept() throws {
        let app = launch()
        let before = tabCount(app)
        openChat(app)
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 5), "the chat's field")
        app.tapMiddle(of: field)
        field.typeText("See you at eight")
        let card = card(app)
        XCTAssertTrue(card.waitFor(timeout: 10), "the link's card")
        // Its caption: over the keyboard on a short window the card's middle is under the header.
        pause(1)
        let caption = app.point(in: card, at: CGVector(dx: 0.3, dy: 0.9))
        shot(app, "quick-taps-0-before")
        caption.doubleTap()
        for index in 1...4 { shot(app, "quick-taps-\(index)") }
        app.waitForPage("Page A")
        pause(1)
        assertInATab(app, tabs: before + 1)
        XCTAssertFalse(app.keyboards.firstMatch.exists, "the chat's keyboard went")
        app.buttons["bar.messages"].firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 10), "Messages is on the same chat")
        pause(1.5)
        shot(app, "chat-back-with-draft")
        XCTAssertEqual(field.value as? String, "See you at eight", "the draft is kept")
        tapCard(app)
        XCTAssertTrue(waitUntil(timeout: 10) { self.tabCount(app) == before + 2 }, "the same link again is one more tab")
        app.waitForPage("Page A")
        pause(1)
        app.pickInTabsMenu("menu.closeTab")
        pause(1)
        app.pickInTabsMenu("menu.closeTab")
        app.waitForPage("Long Read")
        app.terminate()
    }

    /// With no tab of the user's (the start screen), the link's tab is the only one: no empty
    /// tab is left beside it. A link that cannot load says so in that tab.
    func testALinkFromTheStartScreenIsTheOnlyTab() throws {
        let app = launch(page: false)
        openChat(app)
        tapCard(app)
        app.waitForPage("Page A")
        pause(1)
        shot(app, "start-screen")
        assertInATab(app, tabs: 1)
        server.stop()
        openChat(app)
        tapCard(app)
        XCTAssertTrue(waitUntil(timeout: 15) { self.tabCount(app) == 2 }, "a link that cannot load has its tab")
        pause(2)
        shot(app, "cannot-load")
        XCTAssertFalse(app.webViews.staticTexts["Page A"].firstMatch.exists, "never the page before it")
        app.terminate()
    }

    /// In a private window the link's tab is private too: the window keeps its mode.
    func testALinkFromAPrivateWindowStaysPrivate() throws {
        let app = launch()
        app.pickInTabsMenu("menu.newPrivateTab")
        app.go(to: server.address("/b"), heading: "Page B")
        let before = tabCount(app)
        openChat(app)
        tapCard(app)
        app.waitForPage("Page A")
        pause(1)
        shot(app, "private")
        assertInATab(app, tabs: before + 1)
        app.pickInTabsMenu("menu.closeTab")
        app.waitForPage("Page B")
        app.terminate()
    }

    /// A link whose site hands over to an app: no empty tab stays behind.
    func testALinkThatEndsInAnAppLeavesNoTab() throws {
        let app = launch(card: "/to-app")
        let before = tabCount(app)
        openChat(app)
        tapCard(app)
        XCTAssertTrue(app.waitForBackground(timeout: 20), "the app took it")
        app.activate()
        app.waitForPage("Long Read", timeout: 15)
        pause(1.5)
        shot(app, "back-from-the-app")
        XCTAssertEqual(tabCount(app), before, "no empty tab")
        app.terminate()
    }

    // MARK: Steps

    private func launch(_ extra: [String] = [], page: Bool = true, card: String = "/a") -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "conversation:3", "-PlainNoLaunchSearch",
            "-PlainFixturePost", "http://" + server.address(card),
        ] + extra
        app.launch()
        let chat = app.descendants(matching: .any)["chat.conversation"].firstMatch
        XCTAssertTrue(chat.waitFor(timeout: 30), "the chat")
        pause(1.5)
        // Over the page Messages covers the bar: back to the list, then Done. Beside it, it stays.
        if !app.descendants(matching: .any)["sidePane"].firstMatch.exists {
            app.buttons["chat.back"].firstMatch.tap()
            let done = app.buttons["messages.done"].firstMatch
            XCTAssertTrue(waitUntil(timeout: 5) { done.exists && done.isHittable }, "the list's Done")
            done.tap()
            pause(1)
        }
        if page { app.go(to: server.address("/long"), heading: "Long Read") }
        return app
    }

    /// The chat with the link: on screen already, where Messages was left, or from the list.
    private func openChat(_ app: XCUIApplication) {
        let chat = app.descendants(matching: .any)["chat.conversation"].firstMatch
        if !(chat.exists && app.showsInWindow(chat)) {
            let button = app.buttons["bar.messages"].firstMatch
            XCTAssertTrue(button.waitFor(timeout: 10), "the bar has Messages")
            button.tap()
            pause(1.5)
            if !(chat.exists && app.showsInWindow(chat)) {
                app.descendants(matching: .any).matching(identifier: "messages.row")
                    .matching(NSPredicate(format: "label CONTAINS %@", "Mia")).firstMatch.tap()
            }
        }
        XCTAssertTrue(chat.waitFor(timeout: 10), "the chat")
        pause(1.5)
    }

    private func card(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Ivy Tran")).firstMatch
    }

    private func tapCard(_ app: XCUIApplication) {
        let card = card(app)
        XCTAssertTrue(card.waitFor(timeout: 10), "the link's card")
        app.tapMiddle(of: card)
    }

    private func closeWhatTheLinkOpened(_ app: XCUIApplication) {
        let close = app.buttons["postViewer.close"].firstMatch
        if close.exists {
            app.tapMiddle(of: close)
        } else {
            app.pickInTabsMenu("menu.closeTab")
        }
        pause(1.5)
    }

    private func tabCount(_ app: XCUIApplication) -> Int {
        Int(app.barTabCount().prefix { $0.isNumber }) ?? 0
    }

    private func assertInATab(_ app: XCUIApplication, tabs: Int) {
        XCTAssertFalse(app.descendants(matching: .any)["postViewer"].firstMatch.exists, "an ordinary link is a tab, not a look over the chat")
        let chat = app.descendants(matching: .any)["chat.conversation"].firstMatch
        XCTAssertFalse(chat.exists && app.showsInWindow(chat), "Messages is out of the way")
        XCTAssertFalse(app.descendants(matching: .any)["sidePane"].firstMatch.exists, "beside the page too")
        XCTAssertTrue(waitUntil(timeout: 5) { self.tabCount(app) == tabs }, "one new tab (\(app.barTabCount()))")
        XCTAssertEqual(app.buttons["addressPill"].firstMatch.addressShown?.hasSuffix("/a"), true, "the bar shows the link")
    }

    private func shot(_ app: XCUIApplication, _ name: String) { attachShowingScreen(name) }
}
