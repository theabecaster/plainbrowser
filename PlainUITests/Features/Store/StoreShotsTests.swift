import XCTest

/// The App Store screenshots' raw captures: real screens of Plain on made-up sites
/// (`scripts/store-site`, `*.example`, served through `-PlainDemoProxy`) and the Messages store
/// world (`-PlainMessagesDesign store`), one launch each. Not a test of behavior: it skips itself unless `PLAIN_STORE_SHOTS=1` reaches the runner.
/// `scripts/store-shots.sh` runs it on each required simulator, then frames the attachments
/// (`scripts/store-frame.swift`, copy in `scripts/store-shots.json`).
@MainActor
final class StoreShotsTests: XCTestCase {
    /// The made-up sites: a long read, a recipe, a front page.
    private static let article = "https://longwalk.example/"
    private static let recipe = "https://slowkitchen.example/"
    private static let news = "https://dailylantern.example/"

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_STORE_SHOTS"] == "1", "store shots run on request only")
        continueAfterFailure = true
    }

    private func launch(_ arguments: [String], introSeen: Bool = true) -> XCUIApplication {
        let app = introSeen ? XCUIApplication.introSeen() : XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainSoundtrack", "silent", "-PlainIntroHaptics", "fake"] + arguments
        if let port = ProcessInfo.processInfo.environment["PLAIN_STORE_PROXY"] { app.launchArguments += ["-PlainDemoProxy", port] }
        app.launch()
        return app
    }

    /// Waits for the page's web view, then for the page to settle (fonts, the dawn's art).
    private func settle(_ app: XCUIApplication, _ seconds: TimeInterval = 6) {
        _ = app.webViews.firstMatch.waitFor(timeout: 20)
        pause(seconds)
    }

    /// Set by the script for the iPad and the Duo's inner screen.
    private var isWide: Bool { ProcessInfo.processInfo.environment["PLAIN_STORE_WIDE"] == "1" }

    /// 1. A long read in Plain: the page gets the screen.
    func testStore1Browse() {
        let app = launch(["-PlainOpen", Self.article])
        settle(app)
        attachEveryScreen("store-1-browse")
    }

    /// 2. The intro's blocking step: the same sample page with blocking on.
    func testStore2Blocking() {
        let app = launch(["-PlainShowIntro", "-PlainIntroStart", "blocking", "-PlainAlternateIcons", "on"], introSeen: false)
        _ = app.otherElements.firstMatch.waitFor(timeout: 10)
        pause(5)
        attachEveryScreen("store-2-blocking")
    }

    /// 3. Reader on the long read: on a wide screen beside the page (the side pane), on a
    /// phone from the page sheet.
    func testStore3Reader() throws {
        let wide = isWide
        let app = launch(["-PlainOpen", Self.article] + (wide ? ["-PlainSidePane", "reader", "-PlainSidePaneWidth", "half"] : []))
        settle(app)
        let article: XCUIElement
        if wide {
            article = app.webViews["sidePane.readerView"]
        } else {
            app.buttons["more"].firstMatch.tap()
            let reader = app.buttons.matching(NSPredicate(format: "label == 'Show Reader' OR label == 'Reader'")).firstMatch
            if reader.waitFor(timeout: 4) { reader.tap() }
            article = app.webViews["readerView"]
        }
        // No picture of a Reader still looking: the article's own words are on screen first. The
        // view is there, still clear, before its page has loaded.
        _ = try XCTUnwrap(article.waitFor(timeout: 30) ? article : nil, "Reader opened no article")
        let words = article.staticTexts.matching(NSPredicate(format: "label CONTAINS 'The path starts where the road gives up'")).firstMatch
        _ = try XCTUnwrap(words.waitFor(timeout: 20) ? words : nil, "the article's words never came to Reader")
        if wide {
            let looking = app.staticTexts["sidePane.reader.message"]
            _ = try XCTUnwrap(waitUntil(timeout: 10) { !looking.exists } ? true : nil, "the pane still says \(looking.label)")
        }
        pause(2.5) // the fade in, and the page's art
        attachEveryScreen("store-3-reader")
    }

    /// Wide screens show Messages in the side pane, beside a page (an empty tab would raise the
    /// keyboard).
    private var besidePage: [String] {
        isWide ? ["-PlainOpen", Self.article, "-PlainSidePane", "messages", "-PlainSidePaneWidth", "half"] : []
    }

    /// 4. A group chat in Messages.
    func testStore4Chat() {
        let app = launch(besidePage + ["-PlainMessagesDesign", "store", "-PlainMessagesOpen", "conversation:0"])
        _ = app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 30)
        if isWide { settle(app) }
        pause(3)
        attachEveryScreen("store-4-chat")
    }

    /// 5. The Messages list.
    func testStore5Messages() {
        let app = launch(besidePage + ["-PlainMessagesDesign", "store", "-PlainMessagesOpen", "list"])
        _ = app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30)
        if isWide { settle(app) }
        pause(3)
        attachEveryScreen("store-5-messages")
    }

    /// 6. The tab switcher over the made-up sites (the recipe in front), on a phone (a wide grid shows the tabs not
    /// yet opened as blank cards).
    func testStore6Tabs() throws {
        try XCTSkipIf(isWide, "the phone's shot only")
        let pages = [Self.news, Self.article, Self.recipe]
        let app = launch(["-PlainOpen", pages.joined(separator: ",")])
        settle(app, 10)
        if app.hasPhoneBar(timeout: 5) || app.tabsButton.exists { app.openSwitcher() }
        pause(2.5)
        attachEveryScreen("store-6-tabs")
    }

    /// 7. A new private tab.
    func testStore7Private() {
        let app = launch(["-PlainPrivate"])
        _ = app.textFields["searchField"].waitFor(timeout: 10)
        pause(4)
        attachEveryScreen("store-7-private")
    }

    /// 8. Two pages side by side (wide screens: the Duo open, iPad).
    func testStore8Split() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["PLAIN_STORE_SIZE"] == "iphone", "a split needs a wide window")
        let app = launch(["-PlainOpen", [Self.article, Self.recipe].joined(separator: ","), "-PlainSplit"])
        settle(app, 8)
        try XCTSkipUnless(app.windows.firstMatch.frame.width >= 700, "a split needs a wide window")
        attachEveryScreen("store-8-split")
    }

    /// 9. Add Friends: by username, by code or nearby, with requests waiting and people nearby
    /// (the Passport's scripted scene). Not on the iPad, where it is a small sheet in the middle
    /// of an empty screen.
    func testStore9Friends() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["PLAIN_STORE_SIZE"] == "ipad", "a phone's and the Duo's shot")
        let app = launch(["-PlainPassport", "add-live"])
        pause(5)
        attachEveryScreen("store-9-friends")
    }
}
