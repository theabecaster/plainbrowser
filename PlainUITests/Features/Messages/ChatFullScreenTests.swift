import XCTest

/// A chat that fills the window, and every way in and out of it (owner, TestFlight 2026-12-18, the
/// Duo's inner screen: "i am on chat full screen and press the tab switch button on the address bar
/// then the bar is gone, this experience is confusing"). On a wide screen (the Duo's inner screen,
/// an iPad) a chat fills the window as the side pane at Full Width, under the top bar; on a phone
/// and the Duo's outer screen it is Messages' full-screen surface.
///
/// The `testAudit…` captures walk each control and gesture from that state, shots apart in time
/// (on request only: `TEST_RUNNER_PLAIN_CAPTURE=1`, which `scripts/matrix.sh` sets):
/// `scripts/matrix.sh --rows duo-inner,duo-outer,17 -only-testing:PlainUITests/ChatFullScreenTests`.
/// What the three classes below share: the server, the way in and the shots. (A protocol, not a
/// base class: `scripts/lib/check_select.py` finds UI test classes by `class X: XCTestCase`.)
@MainActor
protocol ChatFullScreenSteps: XCTestCase {
    var server: TestServer! { get set }
    /// The device's orientation before a test turned it, put back after.
    var startOrientation: UIDeviceOrientation? { get set }
}

@MainActor
extension ChatFullScreenSteps {
    func startServer() throws {
        continueAfterFailure = false
        server = try TestServer()
        try server.start()
    }

    func stopServer() {
        if let orientation = startOrientation { XCUIDevice.shared.orientation = orientation }
        server?.stop()
    }

    // MARK: Pieces

    /// The way in, then `act`, with shots of the state before and at 0.15 s, 0.6 s and 2 s after.
    func audit(_ name: String, settle: Bool = true, _ act: (XCUIApplication) -> Void) throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try enterFullScreenChat(wideOnly: false)
        shot(app, "audit-\(name)-0before")
        act(app)
        for (index, wait) in [0.15, 0.45, 1.4].enumerated() {
            pause(wait)
            shot(app, "audit-\(name)-\(index + 1)after")
        }
        if settle {
            pause(1.5)
            shot(app, "audit-\(name)-4rest")
        }
        app.terminate()
    }

    /// Two pages in one tab (A, then B: Back has somewhere to go), Messages opened from the bar on
    /// its first chat, and the chat filling the window: Full Width beside the page where the pane
    /// shows, the full-screen surface elsewhere.
    func enterFullScreenChat(wideOnly: Bool, extra: [String] = []) throws -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainNoLaunchSearch"] + extra
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        let wide = app.windows.firstMatch.frame.width >= 600
        if wideOnly { try XCTSkipUnless(wide, "needs a wide screen (the side pane)") }
        app.go(to: server.address("/a"), heading: "Page A")
        app.go(to: server.address("/b"), heading: "Page B")
        let messages = app.buttons["bar.messages"].firstMatch
        XCTAssertTrue(messages.waitForHittable(5), "the bar's Messages")
        // The bar settles as the page finishes loading (the pill's Reload comes in): a tap in
        // that moment can land beside the button, so a second one follows if nothing opened.
        pause(0.5)
        tap(app, messages)
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        if !list.waitFor(timeout: 5) { tap(app, messages) }
        XCTAssertTrue(list.waitFor(timeout: 15), "Messages' list")
        pause(1)
        let rows = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'messages.pinned' OR identifier == 'messages.row'"))
        XCTAssertTrue(rows.firstMatch.waitFor(timeout: 10), "a chat's row")
        tap(app, rows.allElementsBoundByIndex.first { $0.isHittable } ?? rows.firstMatch)
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 30), "the chat")
        pause(1)
        let expand = app.buttons["sidePane.expand"].firstMatch
        if expand.exists, expand.isHittable {
            if expand.label == "Full Width" { tap(app, expand) }
            let pane = app.otherElements["sidePane"].firstMatch
            let width = app.windows.firstMatch.frame.width
            XCTAssertTrue(waitUntil(timeout: 5) { abs(pane.frame.width - width) <= 1 }, "the chat has the whole width")
        } else if wideOnly {
            XCTFail("the pane's Full Width button")
        }
        pause(1.2)
        return app
    }

    func tapIfThere(_ app: XCUIApplication, _ query: XCUIElement) {
        let element = query.firstMatch
        guard element.exists else { return }
        tap(app, element)
    }

    /// A tap at the element's frame in the window (the Duo's inner screen reports the app's frame
    /// in the screen's portrait axes).
    func tap(_ app: XCUIApplication, _ element: XCUIElement) {
        let window = app.windows.firstMatch
        let frame = element.frame
        guard window.exists, !frame.isEmpty else { return element.tap() }
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.midX - window.frame.minX, dy: frame.midY - window.frame.minY)).tap()
    }

    /// Every screen (the Duo lists both; the sheets step keeps the one that shows something).
    func shot(_ app: XCUIApplication, _ name: String) {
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
}

/// The switcher from a chat at Full Width (wide screens; elsewhere it skips).
@MainActor
final class ChatFullScreenTests: XCTestCase, ChatFullScreenSteps {
    var server: TestServer!
    var startOrientation: UIDeviceOrientation?
    override func setUp() async throws { try startServer() }
    override func tearDown() async throws { stopServer() }

    // MARK: The switcher from a full-width chat

    /// Tabs on the top bar over a Full Width chat: the switcher opens over the chat (it takes a
    /// touch: Done answers), and Done comes back to the chat as it was, the bar with it. Before
    /// the fix the switcher opened under the pane: the bar faded out, the chat stayed, and a tap
    /// where Done was landed in the chat.
    func testTabsOverAFullWidthChatShowsTheSwitcherAndDoneComesBack() throws {
        let app = try enterFullScreenChat(wideOnly: true)
        let window = app.windows.firstMatch.frame
        let pane = app.otherElements["sidePane"].firstMatch
        tap(app, app.tabsButton)
        let done = app.buttons["galleryDone"].firstMatch
        XCTAssertTrue(done.waitFor(timeout: 3), "the switcher's Done")
        pause(1)
        // A real touch where Done is drawn: under the pane it went to the chat.
        tap(app, done)
        XCTAssertTrue(done.waitForAbsence(timeout: 3), "Done took the touch: the switcher was on top")
        XCTAssertTrue(app.buttons["addressPill"].firstMatch.waitForHittable(3), "the bar is back")
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.exists, "back on the chat")
        XCTAssertEqual(pane.frame.width, window.width, accuracy: 1, "the chat still fills the window")
        app.terminate()
    }

    /// A card picked from that switcher is a page asked for: its page shows, and the chat steps
    /// back beside it (state rules, "The page with the pane over the whole width").
    func testACardPickedOverAFullWidthChatShowsItsPage() throws {
        let app = try enterFullScreenChat(wideOnly: true)
        let window = app.windows.firstMatch.frame
        let pane = app.otherElements["sidePane"].firstMatch
        tap(app, app.tabsButton)
        let card = app.descendants(matching: .any).matching(identifier: "tabCard").firstMatch
        XCTAssertTrue(card.waitFor(timeout: 3), "the page's card")
        pause(1)
        tap(app, card)
        XCTAssertTrue(app.buttons["galleryDone"].firstMatch.waitForAbsence(timeout: 3), "the card took the touch")
        XCTAssertTrue(app.webViews.staticTexts["Page B"].firstMatch.waitForHittable(3), "the page shows")
        XCTAssertTrue(waitUntil(timeout: 3) { pane.frame.width < window.width - 100 }, "the chat stepped back beside it (\(pane.frame))")
        XCTAssertTrue(app.buttons["addressPill"].firstMatch.waitForHittable(3), "the bar is back")
        app.terminate()
    }

    /// Back on the top bar over a Full Width chat moves the page, so the page comes into view
    /// with it: the chat steps back beside it (before, Back went back out of sight).
    func testBackOverAFullWidthChatShowsThePageItMoves() throws {
        let app = try enterFullScreenChat(wideOnly: true)
        let window = app.windows.firstMatch.frame
        let pane = app.otherElements["sidePane"].firstMatch
        tap(app, app.buttons["back"].firstMatch)
        XCTAssertTrue(app.webViews.staticTexts["Page A"].firstMatch.waitForHittable(5), "the page went back, in view")
        XCTAssertTrue(waitUntil(timeout: 3) { pane.frame.width < window.width - 100 }, "the chat stepped back beside it (\(pane.frame))")
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.exists, "the chat stays open")
        app.terminate()
    }

    /// The pill over a Full Width chat: the field is the page's, so the page comes forward with
    /// it (the chat steps back beside it) and the field opens as usual.
    func testThePillOverAFullWidthChatBringsThePageForward() throws {
        let app = try enterFullScreenChat(wideOnly: true)
        let window = app.windows.firstMatch.frame
        let pane = app.otherElements["sidePane"].firstMatch
        tap(app, app.buttons["addressPill"].firstMatch)
        XCTAssertTrue(app.textFields["searchField"].firstMatch.waitFor(timeout: 3), "the field opens")
        XCTAssertTrue(waitUntil(timeout: 3) { pane.frame.width < window.width - 100 }, "the chat stepped back (\(pane.frame))")
        app.terminate()
    }

    /// More over a Full Width chat: a page item (Reload) brings the page forward, then acts; an
    /// item that needs no page (Settings) acts in place, the chat still filling the window.
    func testMoreOverAFullWidthChatBringsThePageForwardOnlyForPageItems() throws {
        let app = try enterFullScreenChat(wideOnly: true)
        let window = app.windows.firstMatch.frame
        let pane = app.otherElements["sidePane"].firstMatch
        tap(app, app.buttons["more"].firstMatch)
        let settings = app.buttons["menu.settings"].firstMatch
        XCTAssertTrue(settings.waitFor(timeout: 3), "More's Settings")
        tap(app, settings)
        XCTAssertTrue(app.otherElements["settingsSheet"].firstMatch.waitFor(timeout: 5), "Settings opens")
        XCTAssertEqual(pane.frame.width, window.width, accuracy: 1, "the chat still fills the window under Settings")
        app.terminate()

        let again = try enterFullScreenChat(wideOnly: true)
        let pane2 = again.otherElements["sidePane"].firstMatch
        tap(again, again.buttons["more"].firstMatch)
        let reload = again.buttons["menu.reload"].firstMatch
        XCTAssertTrue(reload.waitFor(timeout: 3), "More's Reload")
        tap(again, reload)
        XCTAssertTrue(waitUntil(timeout: 4) { pane2.frame.width < window.width - 100 }, "Reload brought the page forward (\(pane2.frame))")
        XCTAssertTrue(again.webViews.staticTexts["Page B"].firstMatch.waitForHittable(5), "the page shows")
        again.terminate()
    }
}

/// The Duo's outer screen: Messages fills the window beside the vertical bar, whose page buttons
/// work (design lead, 2026-12-18): each brings the page forward, then acts; Tabs opens the
/// switcher over Messages and Done comes back to it. Elsewhere (no vertical bar) they skip.
@MainActor
final class ChatFullScreenOuterTests: XCTestCase, ChatFullScreenSteps {
    var server: TestServer!
    var startOrientation: UIDeviceOrientation?
    override func setUp() async throws { try startServer() }
    override func tearDown() async throws { stopServer() }

    private func enterOuter() throws -> XCUIApplication {
        let app = try enterFullScreenChat(wideOnly: false)
        let narrow = app.windows.firstMatch.frame.width < 600
        try XCTSkipUnless(narrow && app.tabsButton.exists, "needs the Duo's vertical bar (the outer screen)")
        return app
    }

    func testBackBesideMessagesShowsThePageItMoves() throws {
        let app = try enterOuter()
        let back = app.buttons["back"].firstMatch
        XCTAssertTrue(waitUntil(timeout: 3) { back.isEnabled }, "Back works beside Messages")
        tap(app, back)
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitForAbsence(timeout: 5), "Messages went down")
        XCTAssertTrue(app.webViews.staticTexts["Page A"].firstMatch.waitForHittable(5), "the page went back, in view")
        app.terminate()
    }

    func testTabsBesideMessagesShowsTheSwitcherAndDoneComesBack() throws {
        let app = try enterOuter()
        XCTAssertTrue(waitUntil(timeout: 3) { app.tabsButton.isEnabled }, "Tabs works beside Messages")
        tap(app, app.tabsButton)
        let done = app.buttons["galleryDone"].firstMatch
        XCTAssertTrue(done.waitFor(timeout: 3), "the switcher")
        pause(1)
        tap(app, done)
        XCTAssertTrue(done.waitForAbsence(timeout: 3), "Done took the touch: the switcher was on top")
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitForHittable(3), "back on the chat")
        app.terminate()
    }

    func testNewTabBesideMessagesOpensIt() throws {
        let app = try enterOuter()
        let newTab = app.buttons["newTab"].firstMatch
        XCTAssertTrue(waitUntil(timeout: 3) { newTab.isEnabled }, "New Tab works beside Messages")
        tap(app, newTab)
        XCTAssertTrue(app.textFields["searchField"].firstMatch.waitFor(timeout: 5), "the new tab's field opens")
        XCTAssertFalse(app.descendants(matching: .any)["chat.conversation"].firstMatch.isHittable, "Messages went down")
        app.terminate()
    }

    /// With the keyboard up the vertical bar is short: Messages, the way back, stays.
    func testMessagesStaysInTheShortBarWhileTyping() throws {
        let app = try enterOuter()
        let field = app.descendants(matching: .any)["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 3))
        tap(app, field)
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5), "the keyboard")
        pause(1)
        XCTAssertTrue(app.buttons["bar.messages"].firstMatch.waitForHittable(3), "Messages stays in the short bar")
        app.terminate()
    }
}

/// The audit's captures (on request only): each control and gesture from a chat filling the window.
@MainActor
final class ChatFullScreenCaptureTests: XCTestCase, ChatFullScreenSteps {
    var server: TestServer!
    var startOrientation: UIDeviceOrientation?
    override func setUp() async throws { try startServer() }
    override func tearDown() async throws { stopServer() }

    // MARK: Audit captures (on request only)

    func testAudit01Rest() throws { try audit("rest") { _ in } }

    func testAudit02Tabs() throws {
        try audit("tabs") { app in
            guard app.tabsButton.exists else { return XCTContext.runActivity(named: "no Tabs button") { _ in } }
            self.tap(app, app.tabsButton)
        }
    }

    func testAudit03TabsThenDone() throws {
        try audit("tabs-done", settle: false) { app in
            guard app.tabsButton.exists else { return }
            self.tap(app, app.tabsButton)
            pause(1.5)
            self.shot(app, "audit-tabs-done-gallery")
            let done = app.buttons["galleryDone"].firstMatch
            if done.waitFor(timeout: 2) { self.tap(app, done) }
        }
    }

    func testAudit04Back() throws { try audit("back") { app in self.tapIfThere(app, app.buttons["back"]) } }

    func testAudit05Pill() throws { try audit("pill") { app in self.tapIfThere(app, app.buttons["addressPill"]) } }

    func testAudit06More() throws { try audit("more") { app in self.tapIfThere(app, app.buttons["more"]) } }

    func testAudit07MessagesButton() throws { try audit("messages") { app in self.tapIfThere(app, app.buttons["bar.messages"]) } }

    func testAudit08NewTab() throws { try audit("newtab") { app in self.tapIfThere(app, app.buttons["newTab"]) } }

    func testAudit09Composer() throws {
        try audit("composer") { app in
            self.tapIfThere(app, app.descendants(matching: .any)["chat.composer.field"])
        }
    }

    func testAudit10ChatBack() throws { try audit("chatback") { app in self.tapIfThere(app, app.buttons["chat.back"]) } }

    func testAudit11Rotate() throws {
        try audit("rotate") { _ in
            let now = XCUIDevice.shared.orientation
            self.startOrientation = now
            XCUIDevice.shared.orientation = now.isPortrait ? .landscapeLeft : .portrait
        }
    }

    func testAudit12PillSwipe() throws {
        try audit("pillswipe") { app in
            let pill = app.buttons["addressPill"].firstMatch
            guard pill.exists, pill.isHittable else { return }
            pill.swipeRight()
        }
    }

    func testAudit13PillSwipeUp() throws {
        try audit("pillswipeup") { app in
            let pill = app.buttons["addressPill"].firstMatch
            guard pill.exists, pill.isHittable else { return }
            pill.swipeUp()
        }
    }

    func testAudit14LeadingEdge() throws {
        try audit("leadingedge") { app in
            let window = app.windows.firstMatch
            let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.5))
            start.press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5)))
        }
    }

    func testAudit15TrailingEdge() throws {
        try audit("trailingedge") { app in
            let window = app.windows.firstMatch
            let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.995, dy: 0.5))
            start.press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5)))
        }
    }

    func testAudit16ShowPage() throws {
        try audit("showpage") { app in self.tapIfThere(app, app.buttons["sidePane.expand"]) }
    }

    func testAudit17TabsHold() throws {
        try audit("tabshold") { app in
            guard app.tabsButton.exists, app.tabsButton.isHittable else { return }
            app.tabsButton.press(forDuration: 1)
        }
    }

    func testAudit18Forward() throws { try audit("forward") { app in self.tapIfThere(app, app.buttons["forward"]) } }

    /// The new flow as a strip, the motion at 15 % so the shots follow it: Tabs over the chat,
    /// the switcher fading in over it, Done, and the chat with its bar back.
    func testAudit19StripTabsAndDone() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try enterFullScreenChat(wideOnly: false, extra: ["-PlainAnimationSpeed", "0.15"])
        guard app.tabsButton.exists else { return app.terminate() }
        shot(app, "strip-00")
        tap(app, app.tabsButton)
        for frame in 1...10 { shot(app, String(format: "strip-%02d", frame)) }
        let done = app.buttons["galleryDone"].firstMatch
        if done.waitFor(timeout: 5) { pause(2); tap(app, done) }
        for frame in 11...22 { shot(app, String(format: "strip-%02d", frame)) }
        app.terminate()
    }
}

@MainActor
private extension XCUIElement {
    /// True as soon as the element is there and takes a touch, false after `timeout`.
    func waitForHittable(_ timeout: TimeInterval) -> Bool {
        waitUntil(timeout: timeout) { exists && isHittable }
    }
}
