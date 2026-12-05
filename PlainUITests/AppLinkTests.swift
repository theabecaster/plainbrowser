import XCTest

/// Links that belong to an app (docs/research/app-links.md): a link from another app goes to the
/// app that claims it before Plain makes a tab, a redirect that ends in an app closes the tab
/// Plain made, and custom schemes ask (mail does not, on a real tap). The simulator's Maps claims
/// `maps.apple.com/?q=`; it stands in for Spotify, Instagram and YouTube, which need the device.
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
        XCTAssertTrue(app.textFields["searchField"].waitForExistence(timeout: 5))
        return app
    }

    private func go(_ app: XCUIApplication, to path: String, heading: String) {
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].tap()
            XCTAssertTrue(field.waitForExistence(timeout: 2))
        }
        field.typeText(server.address(path) + "\n")
        waitForPage(app, heading)
    }

    private func waitForPage(_ app: XCUIApplication, _ heading: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(
            app.webViews.staticTexts[heading].waitForExistence(timeout: 15), "page \"\(heading)\" did not show",
            file: file, line: line
        )
    }

    private static let scheme: String = {
        guard let scheme = Bundle(for: AppLinkTests.self).object(forInfoDictionaryKey: "PlainLinkScheme") as? String,
              scheme.hasPrefix("plainbrowser") else { preconditionFailure("PlainUITests/Info.plist has no PlainLinkScheme") }
        return scheme
    }()

    /// Hands Plain a web link as another app does. The simulator's default browser is Safari, so
    /// a web link opened through the system never reaches Plain; a Debug build's Plain link with
    /// `from=app` takes the same path as one that does (`PlainLink.command(from:)`).
    private func openFromAnotherApp(_ address: String) {
        var components = URLComponents(string: "\(Self.scheme)://open")!
        components.queryItems = [URLQueryItem(name: "url", value: address), URLQueryItem(name: "from", value: "app")]
        XCUIDevice.shared.system.open(components.url!)
        let confirm = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"]
        if confirm.waitForExistence(timeout: 3) { confirm.tap() }
    }

    private func page(_ path: String) -> String { "http://" + server.address(path) }

    /// Another app came forward over Plain.
    private func waitUntilAnAppTookOver(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let left = NSPredicate { _, _ in app.state == .runningBackground || app.state == .runningBackgroundSuspended }
        let result = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: left, object: nil)], timeout: 20)
        XCTAssertEqual(result, .completed, "no app took the link: Plain is still in front", file: file, line: line)
    }

    private func expectTabCount(_ app: XCUIApplication, _ count: Int, file: StaticString = #filePath, line: UInt = #line) {
        let tabs = app.buttons["tabs"]
        XCTAssertTrue(tabs.waitForExistence(timeout: 4), file: file, line: line)
        tabs.tap()
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitForExistence(timeout: 3), file: file, line: line)
        let value = count == 1 ? "1 tab" : "\(count) tabs"
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: gallery)
        XCTAssertEqual(
            XCTWaiter.wait(for: [expectation], timeout: 4), .completed,
            "expected \(count); found \(String(describing: gallery.value))", file: file, line: line
        )
        app.buttons["galleryDone"].tap()
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 3), file: file, line: line)
    }

    private var question: String { "Open this link in another app?" }

    private func expectNoQuestion(_ app: XCUIApplication, for seconds: TimeInterval, _ why: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(app.alerts[question].waitForExistence(timeout: seconds), why, file: file, line: line)
    }

    // MARK: Links from other apps

    func testALinkAnAppClaimsOpensTheAppAndMakesNoTab() {
        let app = launch()
        go(app, to: "/a", heading: "Page A")
        openFromAnotherApp(TestServer.mapsLink)
        waitUntilAnAppTookOver(app)
        // Coming back, Plain is as it was.
        app.activate()
        waitForPage(app, "Page A")
        expectTabCount(app, 1)
    }

    func testALinkNoAppClaimsOpensInANewTab() {
        let app = launch()
        go(app, to: "/a", heading: "Page A")
        openFromAnotherApp(page("/b"))
        waitForPage(app, "Page B")
        XCTAssertEqual(app.state, .runningForeground)
        expectTabCount(app, 2)
    }

    func testAColdLaunchFromAnotherAppsLinkOpensThePage() {
        let app = XCUIApplication.introSeen()
        app.open(URL(string: page("/b"))!)
        waitForPage(app, "Page B")
    }

    func testTwoLinksOpenTwoTabsInOrder() {
        let app = launch()
        openFromAnotherApp(page("/a"))
        openFromAnotherApp(page("/b"))
        waitForPage(app, "Page B")
        expectTabCount(app, 2)
        // The first link's tab is the one before it.
        app.buttons["tabs"].press(forDuration: 1.0)
        let close = app.buttons["menu.closeTab"]
        XCTAssertTrue(close.waitForExistence(timeout: 3))
        close.tap()
        waitForPage(app, "Page A")
    }

    // MARK: Redirects

    func testARedirectToAnAppsLinkOpensTheAppAndClosesTheTabPlainMade() {
        let app = launch()
        go(app, to: "/a", heading: "Page A")
        openFromAnotherApp(page("/to-maps"))
        waitUntilAnAppTookOver(app)
        app.activate()
        // The tab before it shows again, and the tab made for the link is gone.
        waitForPage(app, "Page A")
        expectTabCount(app, 1)
        XCTAssertFalse(app.buttons["toastButton"].exists, "no Reopen offer: the tab never showed a page")
    }

    func testATwoHopChainToAnAppsLinkOpensTheApp() {
        let app = launch()
        go(app, to: "/a", heading: "Page A")
        openFromAnotherApp(page("/hop-maps"))
        waitUntilAnAppTookOver(app)
        app.activate()
        waitForPage(app, "Page A")
        expectTabCount(app, 1)
    }

    func testARedirectToAPlainPageLoadsIt() {
        let app = launch()
        go(app, to: "/a", heading: "Page A")
        openFromAnotherApp(page("/hop-b"))
        waitForPage(app, "Page B")
        XCTAssertEqual(app.state, .runningForeground)
        expectTabCount(app, 2)
    }

    /// A widget's link is the user's ask for Plain: the same chain stays in Plain (WebKit loads
    /// the Maps page; whatever it shows, Plain stays in front with its new tab).
    func testAWidgetsLinkIsNeverOfferedToAnApp() {
        let app = launch()
        go(app, to: "/a", heading: "Page A")
        var components = URLComponents(string: "\(Self.scheme)://open")!
        components.queryItems = [URLQueryItem(name: "url", value: page("/to-maps"))]
        XCUIDevice.shared.system.open(components.url!)
        let confirm = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"]
        if confirm.waitForExistence(timeout: 3) { confirm.tap() }
        Thread.sleep(forTimeInterval: 6)
        XCTAssertEqual(app.state, .runningForeground, "a link the user asked Plain for went to an app")
        expectTabCount(app, 2)
    }

    // MARK: The late answer

    func testALinkWithNoAnswerShowsItsTabUnloadedAndStopDropsIt() {
        let app = launch(["-PlainAppLinkAnswer", "never"])
        go(app, to: "/a", heading: "Page A")
        openFromAnotherApp(page("/b"))
        // Nothing for the first seconds; then the tab, with the link's address, loading nothing.
        let pill = app.buttons["addressPill"]
        let held = NSPredicate { _, _ in (pill.value as? String) == self.page("/b") }
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: held, object: nil)], timeout: 10), .completed)
        XCTAssertFalse(app.webViews.staticTexts["Page B"].exists)
        XCTAssertFalse(app.webViews.staticTexts["Page A"].exists)
        expectTabCount(app, 2)
    }

    // MARK: Custom schemes

    func testAnAppSchemeAsksACancelStopsScriptRetriesAndATapAsksAgain() {
        let app = launch()
        go(app, to: "/schemes", heading: "Schemes")
        app.webViews.links["Open in Spotify"].tap()
        let alert = app.alerts[question]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 3))
        // The page's script tries again with no touch: nothing.
        app.webViews.buttons["Script app later"].tap()
        expectNoQuestion(app, for: 5, "a script asked again after a Cancel")
        // A real tap asks again; with no such app, Open says so.
        app.webViews.links["Open in Spotify"].tap()
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Open"].tap()
        XCTAssertTrue(app.staticTexts["Couldn't open this link."].waitForExistence(timeout: 5))
    }

    func testShortcutsAlwaysAsksAndATappedMailLinkDoesNot() {
        let app = launch()
        go(app, to: "/schemes", heading: "Schemes")
        app.webViews.links["Run a shortcut"].tap()
        let alert = app.alerts[question]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 3))
        app.webViews.links["Send mail"].tap()
        expectNoQuestion(app, for: 3, "a tapped mail link asked")
    }

    func testAScriptsClickOnAMailLinkAsks() {
        let app = launch()
        go(app, to: "/schemes", heading: "Schemes")
        // The tap is on the button; the script's click on the link comes 2.5 s later.
        app.webViews.buttons["Script mail later"].tap()
        let alert = app.alerts[question]
        XCTAssertTrue(alert.waitForExistence(timeout: 8), "a script's click on a mail link opened it without asking")
        alert.buttons["Cancel"].tap()
    }
}
