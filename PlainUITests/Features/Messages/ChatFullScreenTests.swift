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
@MainActor
class ChatFullScreenBase: XCTestCase {
    var server: TestServer!
    /// The device's orientation before a test turned it, put back after.
    var startOrientation: UIDeviceOrientation?

    override func setUp() async throws {
        continueAfterFailure = false
        server = try TestServer()
        try server.start()
    }

    override func tearDown() async throws {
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
    func enterFullScreenChat(wideOnly: Bool) throws -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainNoLaunchSearch"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        let wide = app.windows.firstMatch.frame.width >= 600
        if wideOnly { try XCTSkipUnless(wide, "needs a wide screen (the side pane)") }
        app.go(to: server.address("/a"), heading: "Page A")
        app.go(to: server.address("/b"), heading: "Page B")
        let messages = app.buttons["bar.messages"].firstMatch
        XCTAssertTrue(messages.waitFor(timeout: 5), "the bar's Messages")
        tap(app, messages)
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        XCTAssertTrue(list.waitFor(timeout: 15), "Messages' list")
        pause(1)
        let rows = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'messages.pinned' OR identifier == 'messages.row'"))
        XCTAssertTrue(rows.firstMatch.waitFor(timeout: 10), "a chat's row")
        tap(app, rows.allElementsBoundByIndex.first { $0.isHittable } ?? rows.firstMatch)
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 10), "the chat")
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

    /// Whether `element` is what a touch at its centre lands on (XCUITest's `isHittable` says yes
    /// for a view under another): its frame's centre is inside the frontmost element there.
    func isOnTop(_ app: XCUIApplication, _ element: XCUIElement) -> Bool {
        guard element.exists, element.isHittable else { return false }
        let pane = app.otherElements["sidePane"].firstMatch
        guard pane.exists, !pane.frame.isEmpty else { return true }
        // The pane is above the switcher when it covers Done's centre and is drawn (not hidden).
        let centre = CGPoint(x: element.frame.midX, y: element.frame.midY)
        return !pane.frame.contains(centre)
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
final class ChatFullScreenTests: ChatFullScreenBase {
    // MARK: The switcher from a full-width chat

    /// Tabs on the top bar over a Full Width chat: the switcher opens over everything, the chat
    /// steps back beside the page, and Done comes back to the page with the chat beside it. Before
    /// the fix the switcher opened under the pane: the bar faded out and the chat stayed, with
    /// nothing on screen to say where the user was.
    func testTabsOverAFullWidthChatShowsTheSwitcher() throws {
        let app = try enterFullScreenChat(wideOnly: true)
        let window = app.windows.firstMatch.frame
        let pane = app.otherElements["sidePane"].firstMatch
        app.tabsButton.tap()
        let done = app.buttons["galleryDone"].firstMatch
        XCTAssertTrue(done.waitFor(timeout: 3), "the switcher's Done")
        pause(1)
        XCTAssertTrue(app.buttons["galleryRegular"].firstMatch.isHittable, "the switcher's bar is on screen")
        // Nothing of the pane over the switcher: it gave the page its room (or left) on the way.
        let covered = pane.exists && pane.frame.width >= window.width - 1 && !pane.frame.isEmpty
        XCTAssertFalse(covered, "the chat no longer fills the window over the switcher (\(pane.frame))")
        XCTAssertTrue(isOnTop(app, done), "Done takes the touch: nothing covers the switcher")
        done.tap()
        XCTAssertTrue(app.buttons["addressPill"].firstMatch.waitForHittable(3), "the bar is back")
        XCTAssertTrue(app.webViews.staticTexts["Page B"].firstMatch.waitForHittable(3), "the page shows")
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.exists, "the chat stays open beside it")
        app.terminate()
    }
}

/// The audit's captures (on request only): each control and gesture from a chat filling the window.
@MainActor
final class ChatFullScreenCaptureTests: ChatFullScreenBase {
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
}

@MainActor
private extension XCUIElement {
    /// True as soon as the element is there and takes a touch, false after `timeout`.
    func waitForHittable(_ timeout: TimeInterval) -> Bool {
        waitUntil(timeout: timeout) { exists && isHittable }
    }
}
