import XCTest

/// A link from outside Plain while a chat is open (owner, 2026-12-18: "if I open the app by
/// clicking a link, even if what I had before had messages showing, it should collapse messages
/// and show the page of the link in its tab properly, so when I click a link my messages aren't
/// exposed"). The link's page comes in front in its tab, its address in the bar; Messages in every
/// form steps away (the full-screen chat, the side pane on the Duo's inner screen, at any width),
/// the chat's keyboard goes, and Messages opened again is on the same chat with the draft kept.
/// A cold launch from a link never shows the chat left in the pane, not even for a moment.
///
/// Frames, two shots apart in time (on request only, `TEST_RUNNER_PLAIN_CAPTURE=1`, which
/// `scripts/matrix.sh` sets):
/// `scripts/matrix.sh --quick --rows 17,duo-inner,duo-outer -only-testing:PlainUITests/LinkFromOutsideTests`.
@MainActor
final class LinkFromOutsideTests: XCTestCase {
    private var server: TestServer!
    private static let draft = "See you at eight"

    override func setUp() async throws {
        continueAfterFailure = false
        server = try TestServer()
        try server.start()
    }

    override func tearDown() async throws {
        server?.stop()
    }

    /// A chat open (the full-screen chat on a phone, the side pane beside the page on a wide
    /// screen) with a draft typed: the link's page comes in front, and Messages comes back as it was.
    func testALinkPutsItsPageInFrontOfTheChat() throws {
        let app = launch()
        let wide = try openChatWithDraft(app, fullWidth: false)
        followLink(app, "/a", heading: "Page A", name: wide ? "pane" : "fullscreen")
        reopenMessages(app)
        app.terminate()
    }

    /// The same over a chat with the whole width (the side pane at Full Width, wide screens; elsewhere
    /// it skips: the chat there is the full-screen one above).
    func testALinkPutsItsPageInFrontOfAFullWidthChat() throws {
        let app = launch()
        guard try openChatWithDraft(app, fullWidth: true) else {
            app.terminate()
            throw XCTSkip("no side pane on this screen")
        }
        followLink(app, "/a", heading: "Page A", name: "fullwidth")
        reopenMessages(app)
        app.terminate()
    }

    /// Plain launched by a link, left with a chat open: the link's page is the first thing on
    /// screen, no chat at any check on the way, and Messages opens again on its own.
    func testAColdLaunchFromALinkNeverShowsTheChat() throws {
        var app = launch(["-PlainTestStore", "-PlainResetStore"])
        _ = try openChatWithDraft(app, fullWidth: false, typesDraft: false)
        XCUIApplication.leaveForAnotherApp()
        XCTAssertTrue(app.waitForBackground(), "Plain left the screen")
        app.terminate()

        app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestStore", "-PlainMessagesDesign", "standard"]
        app.open(link("/b"))
        // Looked at again and again from launch until the page shows (the system's "Open"
        // answered on the way, if it asks): the chat never once, hittable or not.
        let page = app.webViews.staticTexts["Page B"].firstMatch
        let confirm = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"]
        var sawMessages = false
        var shots = 0
        let shown = waitUntil(timeout: 20) {
            if messagesReachable(app, evenUnhittable: true) { sawMessages = true }
            if confirm.exists { confirm.tap() }
            if shots < 3 { shot(app, "cold-\(shots)"); shots += 1 }
            return page.exists
        }
        XCTAssertTrue(shown, "the link's page is on screen")
        XCTAssertFalse(sawMessages, "no chat showed on the way to the link's page")
        assertPageInFront(app, path: "/b")
        shot(app, "cold-rest")
        let messages = app.buttons["bar.messages"].firstMatch
        tap(app, messages)
        let content = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier IN %@", ["messages", "messages.list", "chat.conversation"])).firstMatch
        XCTAssertTrue(content.waitFor(timeout: 10), "Messages opens again")
        // (A phone's bar steps away under the full-screen surface; where it stays, it says open.)
        XCTAssertTrue(waitUntil(timeout: 5) { !messages.exists || messages.isSelected }, "and the button says so")
        shot(app, "cold-messages-again")
        app.terminate()
    }

    // MARK: Steps

    private func launch(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainNoLaunchSearch"] + extra
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        app.go(to: server.address("/long"), heading: "Long Read")
        return app
    }

    /// Messages from the bar, its first chat, and a draft typed with the keyboard up. With
    /// `fullWidth`, the pane takes the whole width. Returns whether the chat is in the side pane.
    @discardableResult
    private func openChatWithDraft(_ app: XCUIApplication, fullWidth: Bool, typesDraft: Bool = true) throws -> Bool {
        let messages = app.buttons["bar.messages"].firstMatch
        XCTAssertTrue(messages.waitFor(timeout: 20), "the bar's Messages")
        pause(0.5)
        tap(app, messages)
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        if !list.waitFor(timeout: 5) { tap(app, messages) }
        XCTAssertTrue(list.waitFor(timeout: 15), "Messages' list")
        // Messages takes no touch while it arrives: the row is tapped once it rests.
        pause(1.2)
        let rows = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'messages.pinned' OR identifier == 'messages.row'"))
        XCTAssertTrue(rows.firstMatch.waitFor(timeout: 10), "a chat's row")
        tap(app, rows.allElementsBoundByIndex.first { $0.isHittable } ?? rows.firstMatch)
        XCTAssertTrue(chat(app).waitFor(timeout: 30), "the chat")
        pause(1)
        let wide = app.otherElements["sidePane"].firstMatch.exists
        if fullWidth {
            guard wide else { return false }
            let expand = app.buttons["sidePane.expand"].firstMatch
            XCTAssertTrue(expand.waitFor(timeout: 5), "the pane's Full Width button")
            if expand.label == "Full Width" { tap(app, expand) }
            let pane = app.otherElements["sidePane"].firstMatch
            let width = app.windows.firstMatch.frame.width
            XCTAssertTrue(waitUntil(timeout: 5) { abs(pane.frame.width - width) <= 1 }, "the chat has the whole width")
            pause(1)
        }
        if typesDraft {
            let field = app.textViews["chat.composer.field"].firstMatch
            XCTAssertTrue(field.waitFor(timeout: 5), "the chat's field")
            tap(app, field)
            XCTAssertTrue(waitUntil(timeout: 5) { field.hasKeyboardFocus }, "the field has the keyboard")
            field.typeText(Self.draft)
            pause(0.6)
        }
        shot(app, "0-before")
        return wide
    }

    /// The link arrives from outside while Plain runs (another app's open, as Plain the default
    /// browser): shots as it comes in, then the page in front.
    private func followLink(_ app: XCUIApplication, _ path: String, heading: String, name: String) {
        XCUIDevice.shared.system.open(link(path))
        answerOpen()
        for (index, wait) in [0.15, 0.45, 1.4].enumerated() {
            pause(wait)
            shot(app, "\(name)-\(index + 1)-after")
        }
        XCTAssertTrue(app.webViews.staticTexts[heading].firstMatch.waitFor(timeout: 15), "the link's page is on screen")
        pause(1)
        assertPageInFront(app, path: path)
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertFalse(field.exists && field.hasKeyboardFocus, "the chat's keyboard went")
        shot(app, "\(name)-4-rest")
    }

    /// The page is in front: no chat element can be reached, the bar says Messages is closed and
    /// shows the link's address.
    private func assertPageInFront(_ app: XCUIApplication, path: String) {
        XCTAssertFalse(messagesReachable(app), "no message shows")
        let messages = app.buttons["bar.messages"].firstMatch
        XCTAssertTrue(messages.waitFor(timeout: 5), "the bar is there")
        XCTAssertFalse(messages.isSelected, "the bar's Messages says closed")
        let pill = app.buttons["addressPill"].firstMatch
        let address = server.address(path)
        let host = String(address.prefix { $0 != "/" })
        XCTAssertTrue(waitUntil(timeout: 5) { (pill.value as? String)?.contains(host) == true },
                      "the bar shows the link's address: \(String(describing: pill.value))")
    }

    /// Messages from the bar again: the same chat, the draft still in its field.
    private func reopenMessages(_ app: XCUIApplication) {
        let messages = app.buttons["bar.messages"].firstMatch
        tap(app, messages)
        XCTAssertTrue(chat(app).waitFor(timeout: 10), "Messages opens again on the same chat")
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 5), "the chat's field")
        XCTAssertTrue(waitUntil(timeout: 5) { (field.value as? String)?.contains(Self.draft) == true },
                      "the draft is kept: \(String(describing: field.value))")
        shot(app, "5-messages-again")
    }

    private func chat(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["chat.conversation"].firstMatch
    }

    /// A chat or Messages' list a finger could reach on screen (`evenUnhittable`: or one on screen
    /// under something, still in view).
    private func messagesReachable(_ app: XCUIApplication, evenUnhittable: Bool = false) -> Bool {
        let window = app.windows.firstMatch.frame
        for id in ["chat.conversation", "messages.list", "chat.composer.field"] {
            let element = app.descendants(matching: .any)[id].firstMatch
            guard element.exists, evenUnhittable || element.isHittable else { continue }
            let seen = element.frame.intersection(window)
            if !seen.isNull, seen.width > 1, seen.height > 1 { return true }
        }
        return false
    }

    /// The app under test's own scheme (`plainbrowser`, or `plainbrowser.dev`): a link as another
    /// app hands it over (`from=app`, as iOS gives Plain the default browser's links).
    private func link(_ path: String) -> URL {
        var components = URLComponents(string: "\(Self.scheme)://open")!
        components.queryItems = [
            URLQueryItem(name: "url", value: "http://" + server.address(path)), URLQueryItem(name: "from", value: "app"),
        ]
        return components.url!
    }

    private static let scheme: String = {
        guard let scheme = Bundle(for: LinkFromOutsideTests.self).object(forInfoDictionaryKey: "PlainLinkScheme") as? String,
              scheme.hasPrefix("plainbrowser") else { preconditionFailure("PlainUITests/Info.plist has no PlainLinkScheme") }
        return scheme
    }()

    /// A link opened from outside an app asks "Open in Plain?" first: the test answers Open.
    private func answerOpen() {
        let confirm = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"]
        if confirm.waitFor(timeout: 3) { confirm.tap() }
    }

    /// A tap at the element's frame in the window (the Duo's inner screen reports the app's frame
    /// in the screen's portrait axes).
    private func tap(_ app: XCUIApplication, _ element: XCUIElement) {
        let window = app.windows.firstMatch
        let frame = element.frame
        guard window.exists, !frame.isEmpty else { return element.tap() }
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.midX - window.frame.minX, dy: frame.midY - window.frame.minY)).tap()
    }

    /// Every screen, on request only (`TEST_RUNNER_PLAIN_CAPTURE=1`).
    private func shot(_ app: XCUIApplication, _ name: String) {
        guard ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1" else { return }
        for screen in XCUIScreen.screens {
            let image = screen.screenshot()
            let size = image.image.size
            let suffix = XCUIScreen.screens.count > 1 ? "-\(Int(size.width))x\(Int(size.height))" : ""
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = "\(name)\(suffix)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
