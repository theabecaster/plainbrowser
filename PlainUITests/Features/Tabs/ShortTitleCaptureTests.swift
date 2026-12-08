import XCTest

/// Short tab titles (docs/decisions.md, "Short tab titles"): four pages with real sites' long title
/// shapes, in the switcher's cards and, where the window is wide enough for one, the sidebar's
/// titled rows. The rows show the rules' short forms (UI tests never run the model). Capture only:
/// it skips unless `PLAIN_CAPTURE=1`.
@MainActor
final class ShortTitleCaptureTests: XCTestCase {
    func testCaptureShortTitles() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        executionTimeAllowance = 300
        let server = try startTestServer()
        defer { server.stop() }
        let pages = (1...4).map { "http://" + server.address("/longtitle\($0)") }.joined(separator: ",")
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainOpen", pages, "-PlainTabLayout", "left", "-PlainSidebar", "expanded"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen(timeout: 10))
        // Every page loaded and titled.
        let deadline = Date().addingTimeInterval(20)
        while !app.staticTexts["Long title 4"].exists, Date() < deadline { pause(0.5) }
        pause(2)
        attachEveryScreen("st1-sidebar")

        // A window with the sidebar's All Tabs (an iPad) has no Tabs button: its rows are the capture.
        let tabs = app.buttons["tabs"].firstMatch
        try XCTSkipUnless(tabs.waitFor(timeout: 3), "no Tabs button in this window")
        tabs.tap()
        XCTAssertTrue(app.scrollViews["tabGallery"].waitFor(timeout: 5), "the switcher is open")
        pause(2)
        attachEveryScreen("st2-gallery")
        // VoiceOver still reads the full title (the focused card: the last page opened).
        let card = app.scrollViews["tabGallery"].descendants(matching: .any).matching(identifier: "tabCard")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Easy Banana Bread Recipe (Moist and Delicious!)")).firstMatch
        XCTAssertTrue(card.exists, "the card's label is the full title")
    }

    /// The tab strip (Tab Layout Above, wide windows: the Duo's inner screen, iPad): the same short
    /// titles in its tabs. Skips where the window has no strip (a phone).
    func testCaptureShortTitlesInTheStrip() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        executionTimeAllowance = 300
        let server = try startTestServer()
        defer { server.stop() }
        let pages = (1...4).map { "http://" + server.address("/longtitle\($0)") }.joined(separator: ",")
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainOpen", pages, "-PlainTabLayout", "above"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen(timeout: 10))
        let strip = app.descendants(matching: .any).matching(identifier: "stripTab").firstMatch
        try XCTSkipUnless(strip.waitFor(timeout: 10), "no tab strip in this window")
        let deadline = Date().addingTimeInterval(20)
        while !app.staticTexts["Long title 4"].exists, Date() < deadline { pause(0.5) }
        pause(2)
        attachEveryScreen("st3-strip")
        // VoiceOver still reads each tab's full title.
        let full = app.descendants(matching: .any).matching(identifier: "stripTab")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Easy Banana Bread Recipe (Moist and Delicious!)")).firstMatch
        XCTAssertTrue(full.exists, "the strip tab's label is the full title")
    }
}
