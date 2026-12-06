import XCTest

/// The Privacy Report through the app: a tracker blocked on a page shows in Site Settings and its
/// sheet, and in Settings' last 30 days; a private tab's never does. The matching is tested in
/// ContentBlockingTests (TrackerIndexTests), the page side in WebEngineTests (BlockedLoadsTests).
@MainActor
final class PrivacyReportTests: XCTestCase {
    private var server: TestServer!

    private func launch() throws -> XCUIApplication {
        continueAfterFailure = false
        server = try startTestServer()
        try XCTSkipIf(host == nil, "no network address to open the test site at")
        let app = XCUIApplication.isolated()
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
        return app
    }

    /// The Mac's own network address: EasyList allows everything on `localhost` and `127.0.0.1`
    /// (`@@||localhost^$document`), where the report then rightly counts nothing, so the test
    /// site is opened at an address of the Mac's network instead. The server listens on every
    /// interface; the blocked tracker never leaves the simulator.
    private lazy var host: String? = {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0, entry.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST) == 0
            else { continue }
            return String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        return nil
    }()

    private func go(_ app: XCUIApplication, to path: String) {
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].tap()
            XCTAssertTrue(field.waitFor(timeout: 2))
        }
        let address = host.map { "http://\($0):\(server.port)\(path)" } ?? server.address(path)
        field.typeText(address + "\n")
    }

    private func openPageMenu(_ app: XCUIApplication) {
        let more = app.buttons["more"].firstMatch
        XCTAssertTrue(more.waitFor(timeout: 2))
        more.tap()
        XCTAssertTrue(app.buttons["menu.settings"].waitFor(timeout: 3))
    }

    /// Settings' Privacy Report row, scrolled to: below the fold on a short screen.
    private func settingsRow(_ app: XCUIApplication) -> XCUIElement {
        let row = app.buttons["settings.privacyReport"]
        XCTAssertTrue(app.otherElements["settingsSheet"].waitFor(timeout: 3))
        for _ in 0..<4 where !(row.exists && row.isHittable) {
            app.otherElements["settingsSheet"].swipeUp()
        }
        XCTAssertTrue(row.waitFor(timeout: 2))
        return row
    }

    private var siteSettings: NSPredicate { NSPredicate(format: "label BEGINSWITH 'Site Settings'") }

    /// Loads `/trackers`, reloading until a tracker is counted: the first launch on a simulator
    /// compiles the rule lists in the background, and a page counts only once every list is
    /// attached. Leaves Site Settings open on the item.
    private func loadUntilCounted(_ app: XCUIApplication) -> XCUIElement {
        go(app, to: "/trackers")
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            _ = app.webViews.staticTexts["Tracker blocked"].waitFor(timeout: 15)
            // The page's report arrives a moment after the load (batched).
            pause(1.5)
            openPageMenu(app)
            let site = app.buttons.matching(siteSettings).firstMatch
            XCTAssertTrue(site.waitFor(timeout: 2))
            site.tap()
            let item = app.buttons["menu.privacyReport"]
            if item.waitFor(timeout: 2) { return item }
            // Close Site Settings, then reload from the page sheet.
            app.tapOutsideOverlay()
            // Site Settings closes; nothing on screen marks the end.
            pause(2)
            let reload = app.buttons["menu.reload"]
            if !reload.exists { openPageMenu(app) }
            XCTAssertTrue(reload.waitFor(timeout: 2))
            reload.tap()
        }
        XCTFail("no tracker was ever counted")
        return app.buttons["menu.privacyReport"]
    }

    /// Screenshots kept in the result bundle, for the design review.
    private func shot(_ name: String, _ app: XCUIApplication) {
        // The app's own window: the screen reads black on the Duo's inner screen.
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testABlockedTrackerShowsOnThePageAndInTheLast30Days() throws {
        let app = try launch()
        let item = loadUntilCounted(app)
        XCTAssertTrue(item.label.hasPrefix("Privacy Report"), item.label)
        XCTAssertTrue(item.label.hasSuffix("1 tracker blocked"), item.label)
        shot("p1-site-settings", app)
        item.tap()
        let sheet = app.otherElements["privacyReportSheet"]
        XCTAssertTrue(sheet.waitFor(timeout: 3))
        XCTAssertTrue(app.staticTexts["googletagmanager.com"].waitFor(timeout: 2))
        let last30 = app.buttons["privacyReport.last30Days"]
        XCTAssertTrue(last30.waitFor(timeout: 2))
        // The screen settles before the shot.
        pause(0.8)
        shot("p2-page-report", app)
        last30.tap()
        // Below the totals: off screen at the largest text sizes on a small phone.
        let tracker = app.staticTexts["googletagmanager.com"]
        let site = app.staticTexts[host ?? ""]
        XCTAssertTrue(app.staticTexts["Trackers Blocked"].waitFor(timeout: 3))
        for _ in 0..<4 where !(tracker.exists && site.exists) { app.swipeUp() }
        XCTAssertTrue(tracker.waitFor(timeout: 2), "the tracker, in the last 30 days")
        XCTAssertTrue(site.exists, "the site it was blocked on")
        // The screen settles before the shot.
        pause(0.8)
        shot("p3-last-30-days", app)
        app.buttons["BackButton"].firstMatch.tap()
        XCTAssertTrue(last30.waitFor(timeout: 2))
        app.buttons["Done"].firstMatch.tap()

        // Settings > Privacy Report: the same 30 days.
        openPageMenu(app)
        app.buttons["menu.settings"].tap()
        _ = settingsRow(app)
        // The screen settles before the shot.
        pause(0.8)
        shot("p4-settings-row", app)
    }

    func testAPrivateTabsTrackersAreNeverStored() throws {
        let app = try launch()
        go(app, to: "/a")
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 10))
        app.buttons["more"].firstMatch.tap()
        XCTAssertTrue(app.buttons["more.newPrivateTab"].waitFor(timeout: 3))
        app.buttons["more.newPrivateTab"].tap()
        let item = loadUntilCounted(app)
        item.tap()
        XCTAssertTrue(app.otherElements["privacyReportSheet"].waitFor(timeout: 3))
        XCTAssertTrue(app.staticTexts["googletagmanager.com"].waitFor(timeout: 2))
        XCTAssertFalse(app.buttons["privacyReport.last30Days"].exists, "a private tab never shows the last 30 days")
        // The screen settles before the shot.
        pause(0.8)
        shot("p6-private-page-report", app)
        app.buttons["Done"].firstMatch.tap()

        openPageMenu(app)
        app.buttons["menu.settings"].tap()
        settingsRow(app).tap()
        XCTAssertTrue(app.descendants(matching: .any)["sheetEmptyState"].waitFor(timeout: 3), "nothing was stored")
        // The screen settles before the shot.
        pause(0.8)
        shot("p5-private-empty-report", app)
    }

    /// Sheet headers across sheets, for the captures: the Privacy Report, History, Reading List,
    /// Settings and a screen pushed in it (Back). At the accessibility sizes the title keeps clear
    /// of Done and Back (`SheetHeaderLayout`). Runs where captures are asked for (the matrix).
    func testCaptureSheetHeaders() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try launch()
        loadUntilCounted(app).tap()
        XCTAssertTrue(app.otherElements["privacyReportSheet"].waitFor(timeout: 3))
        // The screen settles before the shot.
        pause(0.8)
        shot("h1-privacy-report", app)
        app.buttons["Done"].firstMatch.tap()
        for (item, name) in [("menu.history", "h2-history"), ("menu.readingList", "h3-reading-list")] {
            openPageMenu(app)
            app.buttons[item].tap()
            XCTAssertTrue(app.buttons["Done"].firstMatch.waitFor(timeout: 3))
            // The screen settles before the shot.
            pause(0.8)
            shot(name, app)
            app.buttons["Done"].firstMatch.tap()
            // The sheet slides away before the next menu opens; nothing on screen marks the end.
            pause(0.6)
        }
        openPageMenu(app)
        app.buttons["menu.settings"].tap()
        XCTAssertTrue(app.otherElements["settingsSheet"].waitFor(timeout: 3))
        // The screen settles before the shot.
        pause(0.8)
        shot("h4-settings", app)
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Search Engine'")).firstMatch.tap()
        XCTAssertTrue(app.buttons["BackButton"].firstMatch.waitFor(timeout: 3))
        // The screen settles before the shot.
        pause(0.8)
        shot("h5-search-engine", app)
    }
}
