import PerfSignposts
import XCTest

/// Tabs on the bar (docs/research/tab-model-2026-11-30.md, section 1) on a wide screen (the Duo's
/// inner screen, an iPad; Tab Layout Above): stills of one, two, four and fourteen tabs, and the
/// moments a 30 fps recording is cut from (`simctl io recordVideo` alongside): a tab added with
/// the bar's "+", tabs closed by × in a row, and the collapse while reading. Each moment prints
/// `[sob] <step> <unix time>` so the recording's frames can be found. `PLAIN_CAPTURE=1` only;
/// `PLAIN_SOB_PRIVATE=1` opens the pages in private tabs.
/// `testStripPerf` (`PLAIN_PERF=1` only, for an A/B on one host): tab switches from the row.
@MainActor
final class StripOnBandTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        continueAfterFailure = true
        executionTimeAllowance = 500
        server = try TestServer()
        try server.start()
        addTeardownBlock { [server] in server?.stop() }
    }

    private var environment: [String: String] { ProcessInfo.processInfo.environment }

    private func launch(_ paths: [String]) throws -> XCUIApplication {
        // The orientation and the resizable window's arguments come from the matrix row
        // (`PLAIN_MATRIX_ORIENTATION`, `PLAIN_MATRIX_ARGS`, applied by the isolated app).
        let app = XCUIApplication.isolated()
        let pages = paths.map { "http://" + server.address($0) }.joined(separator: ",")
        let open = environment["PLAIN_SOB_PRIVATE"] == "1" ? "-PlainOpenPrivate" : "-PlainOpen"
        app.launchArguments += ["-PlainIntroSeen", "YES", "-PlainInMemoryStore", open, pages, "-PlainTabLayout", "above"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen(timeout: 10))
        // One tab: before D7 A there was no row (the "before" captures), so only a list of two or
        // more tells a window without a top bar.
        let shows = strip(app).waitForExistence(timeout: 8)
        try XCTSkipUnless(shows || paths.count == 1, "no tab row in this window")
        return app
    }

    private func strip(_ app: XCUIApplication) -> XCUIElement { app.otherElements["tabStrip"] }

    private func stripTabs(_ app: XCUIApplication) -> [XCUIElement] {
        strip(app).descendants(matching: .any).matching(identifier: "stripTab").allElementsBoundByIndex
            .filter(\.exists).sorted { $0.frame.minX < $1.frame.minX }
    }

    private func waitForTabs(_ app: XCUIApplication, count: Int, timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        // The query's count, not the elements: tabs load and retitle meanwhile, and an element
        // resolved by index can be gone by the time it is read.
        let query = strip(app).descendants(matching: .any).matching(identifier: "stripTab")
        while query.count < count, Date() < deadline { pause(0.5) }
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func mark(_ step: String) {
        print("[sob] \(step) \(String(format: "%.2f", Date().timeIntervalSince1970))")
    }

    private func shot(_ name: String) {
        let screens = XCUIScreen.screens
        for screen in screens {
            let image = screen.screenshot()
            let size = image.image.size
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = screens.count > 1 ? "\(name)-\(Int(size.width))x\(Int(size.height))" : name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    /// Taps the close button at the trailing end of the tab on screen.
    private func closeFocused(_ app: XCUIApplication) {
        guard let tab = stripTabs(app).first(where: { ($0.value as? String) == "Selected" }) else { return }
        tab.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(CGVector(dx: -20, dy: 0)).tap()
    }

    func testCaptureTabsOnBand() throws {
        try XCTSkipUnless(environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        // One tab: the row shows with it (D7 A).
        var app = try launch(["/titled1"])
        pause(2)
        shot("sob-1-one-tab")
        // A tab added with the bar's "+": it grows in at its place, the other narrows.
        mark("add-start")
        app.buttons["newTab"].firstMatch.tap()
        let field = app.textFields["searchField"]
        if field.waitForExistence(timeout: 4) {
            field.typeText(server.address("/titled2") + "\n")
        }
        waitForTabs(app, count: 2, timeout: 10)
        pause(2)
        mark("add-end")
        shot("sob-2-two-tabs")
        app.terminate()

        // Four tabs, then × three times in a row on the tab on screen: the widths hold, the next
        // tab slides under the finger, then the row shares out again.
        app = try launch(["/titled1", "/titled2", "/titled3", "/a"])
        waitForTabs(app, count: 4, timeout: 30)
        let tabs = stripTabs(app)
        if tabs.count == 4 { tabs[0].tap() }
        pause(2)
        shot("sob-3-four-tabs")
        mark("close-start")
        for _ in 0..<2 {
            closeFocused(app)
            pause(0.6)
        }
        pause(2.5)
        mark("close-end")
        shot("sob-4-after-closes")
        app.terminate()

        // Fourteen tabs: the narrowest, then the row scrolls with "+N" at its edges.
        app = try launch((1...14).map { "/tab\($0)" })
        // Only the tabs in view are elements: wait for a full row, then for the rest to load.
        waitForTabs(app, count: 6, timeout: 30)
        pause(6)
        pause(2)
        shot("sob-5-overflow-start")
        strip(app).swipeRight(velocity: 600)
        pause(2)
        shot("sob-6-overflow-middle")
        app.terminate()

        // The collapse while reading: down, up mid-page, back to the top.
        // A page with a colored top (a green sticky header), as the owner's report of the pill's ends.
        app = try launch(["/a", "/sticky-header"])
        XCTAssertTrue(app.webViews.staticTexts["Sticky Header Page"].waitForExistence(timeout: 20))
        pause(1.5)
        let page = app.webViews.firstMatch
        mark("collapse-start")
        let start = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
        start.press(forDuration: 0.05, thenDragTo: page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)),
                    withVelocity: .slow, thenHoldForDuration: 0.3)
        pause(1.2)
        shot("sob-7-collapsed")
        let up = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
        up.press(forDuration: 0.05, thenDragTo: page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)),
                 withVelocity: .slow, thenHoldForDuration: 0.3)
        pause(1.2)
        for _ in 0..<4 { page.swipeDown(velocity: .fast) }
        pause(1.5)
        mark("collapse-end")
        shot("sob-8-back-at-top")
        app.terminate()
    }

    /// Tab switches from the row (the `tab.select` signpost and hitches), the row's own work
    /// included: the plate fading from the tab left to the tab chosen.
    func testStripPerf() throws {
        try XCTSkipUnless(environment["PLAIN_PERF"] == "1", "perf runs on request only")
        let app = try launch((1...6).map { "/tab\($0)" })
        waitForTabs(app, count: 6, timeout: 30)
        pause(2)
        let select = XCTOSSignpostMetric(
            subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.tabSelect)
        )
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        measure(metrics: [XCTHitchMetric(application: app), select], options: options) {
            for index in [1, 3, 0, 4, 2, 5] {
                let tabs = stripTabs(app)
                guard tabs.count > index else { continue }
                tabs[index].tap()
                pause(0.5)
            }
        }
    }
}
