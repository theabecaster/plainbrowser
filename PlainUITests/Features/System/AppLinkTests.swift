import XCTest

/// Links that belong to an app (docs/research/app-links.md): a link from another app goes to the
/// app that claims it before Plain makes a tab, a redirect that ends in an app closes the tab
/// Plain made, and custom schemes ask (mail does not, on a real tap). The simulator's Shortcuts
/// claims `www.icloud.com/shortcuts/` (`TestServer.appLink`); it stands in for Spotify, Instagram
/// and YouTube, which need the device.
@MainActor
final class AppLinkTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        continueAfterFailure = false
        server = try TestServer()
        try server.start()
    }

    override func tearDown() async throws {
        server.stop()
    }

    private func launch(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += arguments
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
        return app
    }

    private static let scheme: String = {
        guard let scheme = Bundle(for: AppLinkTests.self).object(forInfoDictionaryKey: "PlainLinkScheme") as? String,
              scheme.hasPrefix("plainbrowser") else { preconditionFailure("PlainUITests/Info.plist has no PlainLinkScheme") }
        return scheme
    }()

    /// Hands Plain a web link as another app does. The simulator's default browser is Safari, so
    /// a web link opened through the system never reaches Plain; a Debug build's Plain link with
    /// `from=app` takes the same path as one that does (`PlainLink.command(from:)`).
    private func openFromAnotherApp(_ address: String, confirmTimeout: TimeInterval = 3) {
        var components = URLComponents(string: "\(Self.scheme)://open")!
        components.queryItems = [URLQueryItem(name: "url", value: address), URLQueryItem(name: "from", value: "app")]
        XCUIDevice.shared.system.open(components.url!)
        let confirm = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"]
        if confirm.waitFor(timeout: confirmTimeout) { confirm.tap() }
    }

    private func page(_ path: String) -> String { "http://" + server.address(path) }

    /// Another app came forward over Plain.
    private func waitUntilAnAppTookOver(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let left = NSPredicate { _, _ in app.state == .runningBackground || app.state == .runningBackgroundSuspended }
        let result = fastWait(for: [XCTNSPredicateExpectation(predicate: left, object: nil)], timeout: 20)
        XCTAssertEqual(result, .completed, "no app took the link: Plain is still in front", file: file, line: line)
    }

    private func expectTabCount(_ app: XCUIApplication, _ count: Int, file: StaticString = #filePath, line: UInt = #line) {
        // Back from another app, Plain's window zooms in for a moment and the bar's frames move
        // with it: a tap aimed during that lands beside the button (on Messages, seen in the
        // recordings). The tap waits until the button (Tabs, or on the phone bar More) stands still.
        let button = app.hasPhoneBar(timeout: 4) ? app.buttons["more"].firstMatch : app.tabsButton
        XCTAssertTrue(button.waitFor(timeout: 4), file: file, line: line)
        XCTAssertTrue(button.waitForStableFrame(), "the bar's button never stood still", file: file, line: line)
        app.openSwitcher(file: file, line: line)
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitFor(timeout: 3), file: file, line: line)
        let value = count == 1 ? "1 tab" : "\(count) tabs"
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: gallery)
        XCTAssertEqual(
            fastWait(for: [expectation], timeout: 4), .completed,
            "expected \(count); found \(String(describing: gallery.value))", file: file, line: line
        )
        app.buttons["galleryDone"].tap()
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 3), file: file, line: line)
    }

    private var question: String { "Open this link in another app?" }

    private func expectNoQuestion(_ app: XCUIApplication, for seconds: TimeInterval, _ why: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(app.alerts[question].waitFor(timeout: seconds), why, file: file, line: line)
    }

    // MARK: Links from other apps

    func testALinkAnAppClaimsOpensTheAppAndMakesNoTab() {
        let app = launch()
        app.go(to: server.address("/a"), heading: "Page A", timeout: 15)
        openFromAnotherApp(TestServer.appLink)
        waitUntilAnAppTookOver(app)
        // Coming back, Plain is as it was.
        app.activate()
        app.waitForPage("Page A", timeout: 15)
        expectTabCount(app, 1)
    }

    func testALinkNoAppClaimsOpensInANewTab() {
        let app = launch()
        app.go(to: server.address("/a"), heading: "Page A", timeout: 15)
        openFromAnotherApp(page("/b"))
        app.waitForPage("Page B", timeout: 15)
        XCTAssertEqual(app.state, .runningForeground)
        expectTabCount(app, 2)
    }

    func testAColdLaunchFromAnotherAppsLinkOpensThePage() {
        let app = XCUIApplication.introSeen()
        app.open(URL(string: page("/b"))!)
        app.waitForPage("Page B", timeout: 15)
    }

    /// Restoring a window whose side pane was left open at launch must not invalidate the intent
    /// ticket of a link from another app that cold-launched Plain.
    func testAColdLaunchLinkOpensWhenThePaneWasLeftOpen() throws {
        try skipUnlessAWideWindowIsPossible()
        let first = launch(["-PlainTestStore", "-PlainResetStore"])
        let width = first.windows.firstMatch.frame.width
        if width < 600 { first.terminate() }
        try XCTSkipUnless(width >= 600, "needs a wide window for the side pane (window is \(Int(width)) pt wide)")
        first.go(to: server.address("/a"), heading: "Page A", timeout: 15)
        first.buttons["more"].firstMatch.tap()
        let history = first.buttons["menu.history"]
        XCTAssertTrue(history.waitFor(timeout: 3), "\"menu.history\" is not in More")
        history.tap()
        XCTAssertTrue(first.otherElements["sidePane"].waitFor(timeout: 3), "History opens in the side pane")
        XCUIApplication.leaveForAnotherApp()
        first.waitForBackground()
        first.terminate()

        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestStore"]
        app.open(URL(string: page("/b"))!)
        app.waitForPage("Page B", timeout: 15)
        XCTAssertTrue(app.otherElements["sidePane"].waitFor(timeout: 5), "the saved side pane restored alongside the link")
    }

    func testTwoLinksOpenTwoTabsInOrder() {
        let app = launch()
        openFromAnotherApp(page("/a"))
        openFromAnotherApp(page("/b"))
        app.waitForPage("Page B", timeout: 15)
        expectTabCount(app, 2)
        // The first link's tab is the one before it.
        app.openTabsMenu()
        let close = app.buttons["menu.closeTab"]
        XCTAssertTrue(close.waitFor(timeout: 3))
        close.tap()
        app.waitForPage("Page A", timeout: 15)
    }

    // MARK: Redirects

    func testARedirectToAnAppsLinkOpensTheAppAndClosesTheTabPlainMade() {
        let app = launch()
        app.go(to: server.address("/a"), heading: "Page A", timeout: 15)
        openFromAnotherApp(page("/to-app"))
        waitUntilAnAppTookOver(app)
        app.activate()
        // The tab before it shows again, and the tab made for the link is gone.
        app.waitForPage("Page A", timeout: 15)
        expectTabCount(app, 1)
        XCTAssertFalse(app.buttons["toastButton"].exists, "no Reopen offer: the tab never showed a page")
    }

    func testATwoHopChainToAnAppsLinkOpensTheApp() {
        let app = launch()
        app.go(to: server.address("/a"), heading: "Page A", timeout: 15)
        openFromAnotherApp(page("/hop-app"))
        waitUntilAnAppTookOver(app)
        app.activate()
        app.waitForPage("Page A", timeout: 15)
        expectTabCount(app, 1)
    }

    func testARedirectToAPlainPageLoadsIt() {
        let app = launch()
        app.go(to: server.address("/a"), heading: "Page A", timeout: 15)
        openFromAnotherApp(page("/hop-b"))
        app.waitForPage("Page B", timeout: 15)
        XCTAssertEqual(app.state, .runningForeground)
        expectTabCount(app, 2)
    }

    /// A widget's link is the user's ask for Plain: the same chain stays in Plain (WebKit loads
    /// the link's web page; whatever it shows, Plain stays in front with its new tab).
    func testAWidgetsLinkIsNeverOfferedToAnApp() {
        let app = launch()
        app.go(to: server.address("/a"), heading: "Page A", timeout: 15)
        var components = URLComponents(string: "\(Self.scheme)://open")!
        components.queryItems = [URLQueryItem(name: "url", value: page("/to-app"))]
        XCUIDevice.shared.system.open(components.url!)
        let confirm = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"]
        if confirm.waitFor(timeout: 3) { confirm.tap() }
        // Proves no app takes the link: Plain stays in front the whole time.
        XCTAssertFalse(waitUntil(timeout: 6) { app.state != .runningForeground }, "a link the user asked Plain for went to an app")
        expectTabCount(app, 2)
    }

    private func messagesOnScreen(_ app: XCUIApplication) -> Bool {
        let window = app.windows.firstMatch.frame
        let messages = app.descendants(matching: .any)["messages"].firstMatch
        guard messages.exists else { return false }
        let seen = messages.frame.intersection(window)
        return !seen.isNull && seen.width > messages.frame.width - 1 && seen.height > messages.frame.height - 1
    }

    // MARK: The late answer

    func testALinkWithNoAnswerShowsItsTabUnloaded() {
        let app = launch(["-PlainAppLinkAnswer", "never"])
        app.go(to: server.address("/a"), heading: "Page A", timeout: 15)
        openFromAnotherApp(page("/b"))
        // Nothing for the first seconds; then the tab, with the link's address, loading nothing.
        let pill = app.buttons["addressPill"]
        let held = NSPredicate { _, _ in pill.addressShown == self.page("/b") }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: held, object: nil)], timeout: 10), .completed)
        XCTAssertFalse(app.webViews.staticTexts["Page B"].exists)
        XCTAssertFalse(app.webViews.staticTexts["Page A"].exists)
        expectTabCount(app, 2)
    }

    /// A link from another app whose app check answers late after Messages opened still opens its
    /// tab once, while Messages stays on screen.
    func testALinkFromAnotherAppAnsweredLateLeavesMessagesOpenedAfterIt() {
        let app = launch(["-PlainMessagesDesign", "standard", "-PlainAppLinkAnswer", "late:2500"])
        app.go(to: server.address("/a"), heading: "Page A", timeout: 15)
        let messagesButton = app.buttons["bar.messages"].firstMatch
        XCTAssertTrue(messagesButton.waitFor(timeout: 10), "the bar has Messages")
        let arrivals = app.descendants(matching: .any)["debug.arrivals"].firstMatch
        openFromAnotherApp(page("/b"), confirmTimeout: 0.7)
        XCTAssertTrue(
            waitUntil(timeout: 5) { (arrivals.value as? String)?.contains("arrival=pending") == true },
            "arrival must be pending before tapping Messages (\(arrivals.value as? String ?? "nil"))"
        )
        let start = Date()
        messagesButton.tap()
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 2, "Messages opened while arrival was pending (\(elapsed) s)")
        XCTAssertTrue(waitUntil(timeout: 3) { self.messagesOnScreen(app) }, "Messages opened")
        pause(4)
        XCTAssertTrue(messagesOnScreen(app), "Messages opened after the link stays on screen once iOS answers")
        let done = app.buttons["messages.done"].firstMatch
        if done.exists {
            done.tap()
            XCTAssertTrue(done.waitForNonExistence(timeout: 3))
        }
        XCTAssertTrue(
            waitUntil(timeout: 10) {
                let value = arrivals.value as? String ?? ""
                return value.contains("arrival=answered loads=1") && value.contains("droppedPane=1")
            },
            "arrival resolved after Messages tap with exactly one tab load and dropped pane effect (\(arrivals.value as? String ?? "nil"))"
        )
        app.waitForPage("Page B", timeout: 10)
        let pill = app.buttons["addressPill"]
        XCTAssertTrue(
            waitUntil(timeout: 5) { (pill.value as? String) == self.page("/b") },
            "final URL is Page B (got \(pill.value as? String ?? "nil"))"
        )
        expectTabCount(app, 2)
    }

    /// A link from another app whose 3 s arrival wait times out after Messages opened still opens
    /// its unloaded tab and loads it once on the late answer, while Messages stays on screen.
    func testALinkFromAnotherAppTimedOutLeavesMessagesOpenedAfterIt() {
        let app = launch(["-PlainMessagesDesign", "standard", "-PlainAppLinkAnswer", "late:6000"])
        app.go(to: server.address("/a"), heading: "Page A", timeout: 15)
        let messagesButton = app.buttons["bar.messages"].firstMatch
        XCTAssertTrue(messagesButton.waitFor(timeout: 10), "the bar has Messages")
        let arrivals = app.descendants(matching: .any)["debug.arrivals"].firstMatch
        openFromAnotherApp(page("/b"), confirmTimeout: 1.5)
        XCTAssertTrue(
            waitUntil(timeout: 5) { (arrivals.value as? String)?.contains("arrival=pending") == true },
            "arrival must be pending before tapping Messages (\(arrivals.value as? String ?? "nil"))"
        )
        let start = Date()
        messagesButton.tap()
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 2.5, "Messages opened while arrival was pending (\(elapsed) s)")
        XCTAssertTrue(waitUntil(timeout: 3) { self.messagesOnScreen(app) }, "Messages opened")
        pause(7)
        XCTAssertTrue(messagesOnScreen(app), "Messages opened after the link stays on screen after the 3 s unloaded-tab timeout and late answer")
        let done = app.buttons["messages.done"].firstMatch
        if done.exists {
            done.tap()
            XCTAssertTrue(done.waitForNonExistence(timeout: 3))
        }
        XCTAssertTrue(
            waitUntil(timeout: 10) {
                (arrivals.value as? String) == "arrival=answered loads=1 timedout=1 droppedPane=1"
            },
            "timed-out arrival resolved after Messages tap with exactly one held-tab load and dropped pane effect (\(arrivals.value as? String ?? "nil"))"
        )
        app.waitForPage("Page B", timeout: 10)
        let pill = app.buttons["addressPill"]
        XCTAssertTrue(
            waitUntil(timeout: 5) { (pill.value as? String) == self.page("/b") },
            "final URL is Page B (got \(pill.value as? String ?? "nil"))"
        )
        expectTabCount(app, 2)
    }

    // MARK: Custom schemes

    func testAnAppSchemeAsksACancelStopsScriptRetriesAndATapAsksAgain() {
        let app = launch()
        app.go(to: server.address("/schemes"), heading: "Schemes", timeout: 15)
        app.webViews.links["Open in Spotify"].tap()
        let alert = app.alerts[question]
        XCTAssertTrue(alert.waitFor(timeout: 5))
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 3))
        // The page's script tries again with no touch: nothing.
        app.webViews.buttons["Script app later"].tap()
        expectNoQuestion(app, for: 5, "a script asked again after a Cancel")
        // A real tap asks again; with no such app, Open says so.
        app.webViews.links["Open in Spotify"].tap()
        XCTAssertTrue(alert.waitFor(timeout: 5))
        alert.buttons["Open"].tap()
        XCTAssertTrue(app.staticTexts["Couldn't open this link."].waitFor(timeout: 5))
    }

    func testShortcutsAlwaysAsksAndATappedMailLinkDoesNot() {
        let app = launch()
        app.go(to: server.address("/schemes"), heading: "Schemes", timeout: 15)
        app.webViews.links["Run a shortcut"].tap()
        let alert = app.alerts[question]
        XCTAssertTrue(alert.waitFor(timeout: 5))
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 3))
        app.webViews.links["Send mail"].tap()
        expectNoQuestion(app, for: 3, "a tapped mail link asked")
    }

    func testAScriptsClickOnAMailLinkAsks() {
        let app = launch()
        app.go(to: server.address("/schemes"), heading: "Schemes", timeout: 15)
        // The tap is on the button; the script's click on the link comes 2.5 s later.
        app.webViews.buttons["Script mail later"].tap()
        let alert = app.alerts[question]
        XCTAssertTrue(alert.waitFor(timeout: 8), "a script's click on a mail link opened it without asking")
        alert.buttons["Cancel"].tap()
    }
}
