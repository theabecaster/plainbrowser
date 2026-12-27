import XCTest

/// A command from outside (a widget, Shortcuts, Siri, a link) while something covers the window:
/// what covers the page closes and the command happens, whatever the cover's form is. Until
/// 2026-12-24 a sheet closed and the search field or the switcher stayed away (the sheet still
/// counted as presented), and a command under a full screen was lost (the browser's view is out of
/// its window there).
@MainActor
final class CommandOverCoverTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        continueAfterFailure = false
        server = try TestServer()
        try server.start()
    }

    override func tearDown() async throws {
        XCUIDevice.shared.orientation = .portrait
        server?.stop()
    }

    func testALinkOverSettings() throws { try commandOverSettings(.open, sideways: false) }
    func testALinkOverSettingsOnItsSide() throws { try commandOverSettings(.open, sideways: true) }
    func testSearchOverSettings() throws { try commandOverSettings(.search, sideways: false) }
    func testShowTabsOverSettings() throws { try commandOverSettings(.tabs, sideways: false) }
    func testSearchOverSettingsOnItsSide() throws { try commandOverSettings(.search, sideways: true) }
    func testPrivateTabOverSettingsOnItsSide() throws { try commandOverSettings(.privateTab, sideways: true) }
    func testShowTabsOverSettingsOnItsSide() throws { try commandOverSettings(.tabs, sideways: true) }
    func testMessagesOverSettingsOnItsSide() throws { try commandOverSettings(.messages, sideways: true) }

    /// Over an update intro, which has a window of its own.
    func testALinkOverAnUpdateIntro() throws {
        let app = XCUIApplication.isolated()
        app.launchArguments += [
            "-PlainInMemoryStore", "-PlainIntroSeen", "YES", "-PlainShowUpdateIntro", "-PlainSplash",
            "-PlainUpdateIntroFixture", "packages",
        ]
        app.launch()
        XCTAssertTrue(app.staticTexts["updateIntroNewInPlain"].waitFor(timeout: 15), "the update intro")
        send(.open)
        check(.open, app)
        XCTAssertFalse(app.staticTexts["updateIntroNewInPlain"].exists, "the intro went")
    }

    /// A full screen of the browser's own (the debug proofs' list): it closes, and the command goes.
    func testALinkUnderAFullScreen() throws { try commandUnderAFullScreen(.open) }
    func testSearchUnderAFullScreen() throws { try commandUnderAFullScreen(.search) }
    func testMessagesUnderAFullScreen() throws { try commandUnderAFullScreen(.messages) }

    /// A comment typed and not sent waits in its site's comments.
    func testShowTabsKeepsATypedComment() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestComments", "loaded", "-PlainTestCommentsHost", "nytimes.com", "-PlainTestCommentsOpen"]
        app.launch()
        let address = app.textFields["searchField"]
        XCTAssertTrue(address.waitFor(timeout: 20))
        address.typeText(server.address("/long") + "\n")
        let field = app.descendants(matching: .any)["siteComments.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 30), "the comments")
        field.tap()
        field.typeText("Not sent yet")
        send(.tabs)
        check(.tabs, app)
        let card = app.scrollViews["tabGallery"].descendants(matching: .any).matching(identifier: "tabCard").firstMatch
        XCTAssertTrue(card.waitFor(timeout: 5), "its card")
        card.tap()
        app.buttons["more"].firstMatch.tap()
        let comments = app.buttons["menu.siteComments"].firstMatch
        XCTAssertTrue(comments.waitFor(timeout: 5))
        comments.tap()
        XCTAssertTrue(field.waitFor(timeout: 10), "the comments again")
        XCTAssertEqual(field.value as? String, "Not sent yet")
    }

    // MARK: Steps

    private func commandUnderAFullScreen(_ command: Command) throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainProofs", "hub"]
        app.launch()
        let cover = app.navigationBars["Messages proofs"].firstMatch
        XCTAssertTrue(cover.waitFor(timeout: 20), "the full screen")
        send(command)
        check(command, app)
        XCTAssertFalse(cover.exists, "the full screen closed")
    }

    private enum Command: String { case open, search, privateTab, tabs, messages }

    private func commandOverSettings(_ command: Command, sideways: Bool) throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainNoLaunchSearch"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        app.go(to: server.address("/a"), heading: "Page A")
        app.buttons["more"].firstMatch.tap()
        let settings = app.buttons["menu.settings"].firstMatch
        XCTAssertTrue(settings.waitFor(timeout: 5))
        settings.tap()
        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitFor(timeout: 5), "Settings")
        if sideways {
            XCUIDevice.shared.orientation = .landscapeLeft
            pause(1.5)
        }
        attachEveryScreen("\(command.rawValue)-1-covered")
        send(command)
        check(command, app)
        XCTAssertFalse(app.staticTexts["Archive Tabs"].exists, "Settings closed")
        attachEveryScreen("\(command.rawValue)-2-after")
    }

    private func send(_ command: Command) {
        var components = URLComponents()
        components.scheme = Self.scheme
        switch command {
        case .open:
            components.host = "open"
            components.queryItems = [URLQueryItem(name: "url", value: "http://" + server.address("/b"))]
        case .search: components.host = "search"
        case .privateTab: components.host = "private-tab"
        case .tabs: components.host = "tabs"
        case .messages: components.host = "messages"
        }
        XCUIDevice.shared.system.open(components.url!)
        let confirm = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"]
        if confirm.waitFor(timeout: 3) { confirm.tap() }
    }

    private func check(_ command: Command, _ app: XCUIApplication) {
        switch command {
        case .open:
            XCTAssertTrue(app.webViews.staticTexts["Page B"].firstMatch.waitFor(timeout: 10), "the link's page")
        case .search:
            let field = app.textFields["searchField"].firstMatch
            XCTAssertTrue(waitUntil(timeout: 10) { field.exists && field.hasKeyboardFocus }, "the field, with the keyboard")
        case .privateTab:
            let pill = app.descendants(matching: .any)["addressPill"].firstMatch
            XCTAssertTrue(waitUntil(timeout: 10) { pill.exists && pill.label == "Private Address" }, "a private tab")
        case .tabs:
            XCTAssertTrue(app.scrollViews["tabGallery"].firstMatch.waitFor(timeout: 10), "the switcher")
        case .messages:
            XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 15), "Messages")
        }
    }

    private static let scheme: String = {
        guard let scheme = Bundle(for: CommandOverCoverTests.self).object(forInfoDictionaryKey: "PlainLinkScheme") as? String,
              scheme.hasPrefix("plainbrowser") else { preconditionFailure("PlainUITests/Info.plist has no PlainLinkScheme") }
        return scheme
    }()
}
