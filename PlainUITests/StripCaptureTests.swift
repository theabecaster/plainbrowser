import XCTest

/// The tab strip and the gallery over it on a wide screen (the Duo's inner screen, an iPad): long
/// titles on a strip narrower than its lane (tabs grow to show them), the tab plates' edges, the
/// "+N" counts at the edges of an overflowing strip, and the gallery's bar over a dense grid.
/// Also counts the strip's reloads over a few taps: requested and applied (a reload with nothing
/// new is skipped), from the strip's Debug value. Capture only: it skips unless
/// `PLAIN_CAPTURE=1`, and where there is no strip (a window narrower than a wide screen's).
@MainActor
final class StripCaptureTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        executionTimeAllowance = 400
        server = try TestServer()
        try server.start()
        addTeardownBlock { [server] in server?.stop() }
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func launch(_ paths: [String]) -> XCUIApplication {
        let app = XCUIApplication.isolated()
        let pages = paths.map { "http://" + server.address($0) }.joined(separator: ",")
        app.launchArguments += ["-PlainInMemoryStore", "-PlainOpen", pages, "-PlainTabLayout", "above"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen(timeout: 10))
        return app
    }

    private func strip(_ app: XCUIApplication) -> XCUIElement { app.otherElements["tabStrip"] }

    private func stripTabs(_ app: XCUIApplication) -> XCUIElementQuery {
        strip(app).descendants(matching: .any).matching(identifier: "stripTab")
    }

    /// Waits until the strip lists `count` tabs (pages open one at a time).
    private func waitForTabs(_ app: XCUIApplication, count: Int, timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while stripTabs(app).count < count, Date() < deadline { pause(0.5) }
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

    private func note(_ name: String, _ text: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        print("[strip-capture] \(name): \(text)")
    }

    func testCaptureStrip() throws {
        // Three long titles: the strip is narrower than its lane, its tabs as wide as the titles
        // need (up to the widest a tab may be).
        var app = launch((1...3).map { "/titled\($0)" })
        try XCTSkipUnless(strip(app).waitForExistence(timeout: 8), "no tab strip in this window")
        waitForTabs(app, count: 3, timeout: 20)
        pause(2)
        shot("strip-1-titles")

        // Reloads over three taps, each on another tab.
        let before = strip(app).value as? String ?? ""
        for index in [1, 2, 0] {
            let tabs = stripTabs(app).allElementsBoundByIndex.sorted { $0.frame.minX < $1.frame.minX }
            guard tabs.count > index else { break }
            tabs[index].tap()
            pause(1.2)
        }
        let after = strip(app).value as? String ?? ""
        note("strip-reloads", "before taps: \(before); after three taps: \(after)")
        app.terminate()

        // Fourteen tabs: more than fit, "+N" at the trailing edge, then at both.
        app = launch((1...14).map { "/tab\($0)" })
        XCTAssertTrue(strip(app).waitForExistence(timeout: 8))
        waitForTabs(app, count: 14, timeout: 60)
        pause(2)
        shot("strip-2-overflow-start")
        strip(app).swipeRight(velocity: 600)
        pause(2)
        shot("strip-3-overflow-middle")

        // The gallery over a dense grid: its bar on a paper ground.
        app.buttons["tabs"].tap()
        XCTAssertTrue(app.scrollViews["tabGallery"].waitForExistence(timeout: 5))
        pause(2)
        shot("strip-4-gallery")
        app.terminate()
    }
}
