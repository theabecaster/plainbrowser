import XCTest

/// The App Store screenshots' raw captures: real screens of Plain on Plain's own pages
/// (plainbrowser.com) and the Messages store world (`-PlainMessagesDesign store`), one launch
/// each. Not a test of behavior: it skips itself unless `PLAIN_STORE_SHOTS=1` reaches the runner.
/// `scripts/store-shots.sh` runs it on each required simulator, then frames the attachments
/// (`scripts/store-frame.swift`, copy in `scripts/store-shots.json`).
@MainActor
final class StoreShotsTests: XCTestCase {
    private static let site = "https://plainbrowser.com/"

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_STORE_SHOTS"] == "1", "store shots run on request only")
        continueAfterFailure = true
    }

    private func launch(_ arguments: [String], introSeen: Bool = true) -> XCUIApplication {
        let app = introSeen ? XCUIApplication.introSeen() : XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainSoundtrack", "silent", "-PlainIntroHaptics", "fake"] + arguments
        app.launch()
        return app
    }

    /// Waits for the page's web view, then for the page to settle (fonts, the dawn's art).
    private func settle(_ app: XCUIApplication, _ seconds: TimeInterval = 6) {
        _ = app.webViews.firstMatch.waitForExistence(timeout: 20)
        pause(seconds)
    }

    /// Set by the script for the iPad and the Duo's inner screen.
    private var isWide: Bool { ProcessInfo.processInfo.environment["PLAIN_STORE_WIDE"] == "1" }

    /// 1. Plain's home page in Plain, on a phone: the page gets the screen. Scrolled to its notes,
    /// past the hero's download row, which names another platform (App Review 2.3.10). Wide
    /// screens skip it: there the notes sit beside empty paper.
    func testStore1Browse() throws {
        try XCTSkipIf(isWide, "the phone's shot only")
        let app = launch(["-PlainOpen", Self.site])
        settle(app)
        // An exact drag (held, so no fling): the notes' first card under the status bar, then a
        // little back down, which brings the bar back as a reader would.
        let web = app.webViews.firstMatch
        let start = web.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -590)), withVelocity: .slow, thenHoldForDuration: 0.5)
        pause(1)
        let again = web.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
        again.press(forDuration: 0.05, thenDragTo: again.withOffset(CGVector(dx: 0, dy: 40)), withVelocity: .slow, thenHoldForDuration: 0.5)
        pause(2)
        attachEveryScreen("store-1-browse")
    }

    /// 2. The intro's blocking step: the same sample page with blocking on.
    func testStore2Blocking() {
        let app = launch(["-PlainShowIntro", "-PlainIntroStart", "blocking", "-PlainAlternateIcons", "on"], introSeen: false)
        _ = app.otherElements.firstMatch.waitForExistence(timeout: 10)
        pause(5)
        attachEveryScreen("store-2-blocking")
    }

    /// 3. Reader on Plain's privacy policy: on a wide screen beside the page (the side pane), on a
    /// phone from the page sheet.
    func testStore3Reader() {
        let wide = isWide
        let app = launch(["-PlainOpen", Self.site + "privacy"] + (wide ? ["-PlainSidePane", "reader"] : []))
        settle(app)
        if wide {
            pause(4)
        } else {
            app.buttons["more"].firstMatch.tap()
            let reader = app.buttons.matching(NSPredicate(format: "label == 'Show Reader' OR label == 'Reader'")).firstMatch
            if reader.waitForExistence(timeout: 4) { reader.tap() }
            _ = app.webViews["readerView"].waitForExistence(timeout: 6)
            pause(2.5)
        }
        attachEveryScreen("store-3-reader")
    }

    /// Wide screens show Messages in the side pane, beside a page (an empty tab would raise the
    /// keyboard).
    private var besidePage: [String] { isWide ? ["-PlainOpen", Self.site + "privacy"] : [] }

    /// 4. A group chat in Messages.
    func testStore4Chat() {
        let app = launch(besidePage + ["-PlainMessagesDesign", "store", "-PlainMessagesOpen", "conversation:0"])
        _ = app.descendants(matching: .any)["chat.conversation"].firstMatch.waitForExistence(timeout: 30)
        pause(3)
        attachEveryScreen("store-4-chat")
    }

    /// 5. The Messages list.
    func testStore5Messages() {
        let app = launch(besidePage + ["-PlainMessagesDesign", "store", "-PlainMessagesOpen", "list"])
        _ = app.descendants(matching: .any)["messages.list"].firstMatch.waitForExistence(timeout: 30)
        pause(3)
        attachEveryScreen("store-5-messages")
    }

    /// 6. The tab switcher over a few of Plain's pages, on a phone (a wide grid shows the tabs not
    /// yet opened as blank cards).
    func testStore6Tabs() throws {
        try XCTSkipIf(isWide, "the phone's shot only")
        let pages = ["", "privacy", "support", "terms"].map { Self.site + $0 }
        let app = launch(["-PlainOpen", pages.joined(separator: ",")])
        settle(app, 10)
        let tabs = app.buttons["tabs"].firstMatch
        if tabs.waitForExistence(timeout: 5) { tabs.tap() }
        pause(2.5)
        attachEveryScreen("store-6-tabs")
    }

    /// 7. A new private tab.
    func testStore7Private() {
        let app = launch(["-PlainPrivate"])
        _ = app.textFields["searchField"].waitForExistence(timeout: 10)
        pause(4)
        attachEveryScreen("store-7-private")
    }

    /// 8. Two pages side by side (wide screens: the Duo open, iPad).
    func testStore8Split() throws {
        let app = launch(["-PlainOpen", [Self.site + "privacy", Self.site + "terms"].joined(separator: ","), "-PlainSplit"])
        settle(app, 8)
        try XCTSkipUnless(app.windows.firstMatch.frame.width >= 700, "a split needs a wide window")
        attachEveryScreen("store-8-split")
    }
}
