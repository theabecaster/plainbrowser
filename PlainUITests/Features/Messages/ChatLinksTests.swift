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
        tapCard(app)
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

    // MARK: Steps

    private func launch(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "conversation:3", "-PlainNoLaunchSearch",
            "-PlainFixturePost", "http://" + server.address("/a"),
        ] + extra
        app.launch()
        let chat = app.descendants(matching: .any)["chat.conversation"].firstMatch
        XCTAssertTrue(chat.waitFor(timeout: 30), "the chat")
        pause(1.5)
        let done = app.buttons["messages.done"].firstMatch
        if done.exists, done.isHittable { done.tap() }
        pause(1)
        app.go(to: server.address("/long"), heading: "Long Read")
        return app
    }

    /// Messages from the bar, on the chat it was left on; nothing where the chat is on screen.
    private func openChat(_ app: XCUIApplication) {
        let chat = app.descendants(matching: .any)["chat.conversation"].firstMatch
        if !(chat.exists && app.showsInWindow(chat)) {
            let button = app.buttons["bar.messages"].firstMatch
            XCTAssertTrue(button.waitFor(timeout: 10), "the bar has Messages")
            button.tap()
        }
        XCTAssertTrue(chat.waitFor(timeout: 10), "the same chat")
        pause(1.5)
    }

    private func tapCard(_ app: XCUIApplication) {
        let card = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Ivy Tran")).firstMatch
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
        let wide = app.descendants(matching: .any)["sidePane"].firstMatch.exists
        let chat = app.descendants(matching: .any)["chat.conversation"].firstMatch
        if !wide { XCTAssertFalse(chat.exists && app.showsInWindow(chat), "Messages is out of the way") }
        XCTAssertTrue(waitUntil(timeout: 5) { self.tabCount(app) == tabs }, "one new tab (\(app.barTabCount()))")
        XCTAssertEqual(app.buttons["addressPill"].firstMatch.addressShown?.hasSuffix("/a"), true, "the bar shows the link")
    }

    private func shot(_ app: XCUIApplication, _ name: String) { attachShowingScreen(name) }
}
