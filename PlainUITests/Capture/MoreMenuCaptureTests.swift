import PerfSignposts
import XCTest

/// The More menu (the page sheet) in every state that changes it, for the device matrix's contact
/// sheets (docs/device-matrix.md) and the More menu audit (2026-12-09). Each shot is
/// `mm<nn>-<state>`; for each one the log gets a line per control in the sheet, in the order
/// VoiceOver meets them (`MM|<state>|…`), and one line saying whether the sheet scrolls
/// (`MM|<state>|fit|…`). Not a test of behavior: it skips itself unless `PLAIN_CAPTURE=1`
/// reaches the runner, as the other capture tests do.
@MainActor
final class MoreMenuCaptureTests: XCTestCase {
    private var server: TestServer!

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        server = try startTestServer()
    }

    /// The start screen, an ordinary page, an article (Reader and Summarize), the reader open, a
    /// foreign article (Translate).
    func testCaptureMoreMenu1Pages() throws {
        let app = launch(["-PlainSeedArchive", "-PlainTestSummaries", "-PlainTestTranslator"])
        app.closeSearchSheet()
        pause(1)
        capture(app, "mm01-start")

        app.go(to: server.address("/long"), heading: "Long Read")
        pause(1.5)
        capture(app, "mm02-page")
        // Site Settings open, after one zoom step where Zoom is in it.
        openSheet(app)
        let site = app.buttons["menu.siteSettings"].firstMatch
        if site.waitFor(timeout: 2) {
            site.tap()
            pause(1)
            if app.buttons["menu.zoomIn"].exists { app.buttons["menu.zoomIn"].tap() }
            pause(1)
            attachEveryScreen("mm02b-site-settings")
            // At the window's edge: on a Pro Max on its side the menu stands over the top's middle.
            if app.chromeOnTop { app.tapOutsideOverlay() } else { app.tapInWindow(CGVector(dx: 0.02, dy: 0.1)) }
            pause(0.8)
        }
        closeSheet(app)

        app.go(to: server.address("/article"), heading: "The Quiet Page")
        // Reader's check and Summarize's model answer after the load.
        pause(2.5)
        capture(app, "mm03-article")

        openSheet(app)
        let reader = app.buttons["menu.reader"].firstMatch
        if reader.waitFor(timeout: 2) {
            reader.tap()
            _ = app.webViews["readerView"].waitFor(timeout: 5)
            pause(1.5)
            capture(app, "mm04-reader")
            openSheet(app)
            if app.buttons["menu.reader"].firstMatch.waitFor(timeout: 2) { app.buttons["menu.reader"].firstMatch.tap() }
            pause(1)
        } else {
            closeSheet(app)
        }

        app.go(to: server.address("/french-article"), heading: "La page tranquille")
        pause(2.5)
        capture(app, "mm05-foreign")
    }

    /// Loading, a failed load, a page Plain's blocking stopped, a PDF, with a download in the
    /// list, with a closed tab to reopen, and a private tab.
    func testCaptureMoreMenu2States() throws {
        let app = launch(["-PlainSeedArchive"])
        app.go(to: server.address("/a"), heading: "Page A")
        app.submit(server.address("/slow"))
        pause(1.2)
        capture(app, "mm06-loading")
        pause(7)

        app.submit("127.0.0.1:9/nothing-here")
        pause(4)
        capture(app, "mm07-failed")

        // A fresh simulator compiles the lists at first launch: until the pages list is in, the
        // page still opens, so try again until it is blocked (BlockedPageCaptureTests).
        let message = app.staticTexts[L("Plain's ad and tracker blocking stopped this page.")]
        for _ in 0..<8 where !message.exists {
            app.submit(server.address("/_meetups/r.php?click_id=1"))
            if message.waitFor(timeout: 6) { break }
            pause(3)
        }
        pause(1)
        capture(app, "mm08-blocked")

        app.submit(server.address("/dl/report.pdf"))
        pause(3)
        capture(app, "mm09-pdf")

        app.go(to: server.address("/downloads"), heading: "Downloads")
        let link = app.webViews.links["Attachment"]
        if link.waitFor(timeout: 5) {
            _ = waitUntil(timeout: 5) { link.isHittable }
            link.tap()
            pause(3)
        }
        capture(app, "mm10-downloads")

        // A second tab, closed: Reopen Closed Tab applies.
        tabsMenu(app, "menu.newTab")
        app.go(to: server.address("/b"), heading: "Page B")
        tabsMenu(app, "menu.closeTab")
        pause(1.5)
        capture(app, "mm11-closed-tab")

        tabsMenu(app, "menu.newPrivateTab")
        pause(1)
        app.go(to: server.address("/c"), heading: "Page C")
        pause(1)
        capture(app, "mm12-private")
    }

    /// Signed in to Messages with conversations, on a site with Site Comments, an article: the
    /// tallest everyday sheet (Send in Plain, Site Comments, Reader and Summarize, the archive).
    func testCaptureMoreMenu3SignedIn() throws {
        let app = launch(["-PlainMessagesFixtures", "-PlainTestComments", "loaded", "-PlainSeedArchive", "-PlainTestSummaries"])
        app.go(to: server.address("/article"), heading: "The Quiet Page")
        pause(3)
        capture(app, "mm13-signed-in")
    }

    /// Listen to Page on an article: idle (its row, above Site Settings), then playing (the same
    /// row as its controls, "Playing" under it), then the controls' menu open over the sheet.
    func testCaptureMoreMenu6Listen() throws {
        let app = launch(["-PlainTestSummaries"])
        app.go(to: server.address("/article"), heading: "The Quiet Page")
        pause(2.5)
        capture(app, "mm18-listen-idle")
        openSheet(app)
        let row = app.buttons["menu.listen"].firstMatch
        guard row.waitFor(timeout: 3) else { return XCTFail("an article has Listen to Page") }
        // Listen's row heads the page rows, above Site Settings.
        let site = app.buttons["menu.siteSettings"].firstMatch
        if site.exists { XCTAssertLessThan(row.frame.minY, site.frame.minY, "Listen above Site Settings") }
        row.tap()
        let glyph = app.buttons["pill.listen"]
        XCTAssertTrue(glyph.waitFor(timeout: 3), "it reads")
        pause(1.5)
        capture(app, "mm19-listen-playing")
        openSheet(app)
        let controls = app.buttons["menu.listenControls"].firstMatch
        XCTAssertTrue(controls.waitFor(timeout: 3), "the row is the controls while the page is read")
        controls.tap()
        XCTAssertTrue(app.buttons[L("Pause")].firstMatch.waitFor(timeout: 3), "the controls' menu is open")
        pause(1)
        attachEveryScreen("mm19b-listen-controls")
        app.tapOutsideOverlay()
        pause(0.8)
        closeSheet(app)
    }

    /// Right to left (Arabic layout direction, English words): the sheet mirrors, chevrons turn.
    func testCaptureMoreMenu5RightToLeft() throws {
        let app = launch(["-AppleTextDirection", "YES", "-NSForceRightToLeftWritingDirection", "YES", "-PlainTestSummaries"])
        app.go(to: server.address("/article"), heading: "The Quiet Page")
        pause(2.5)
        capture(app, "mm16-rtl")
    }

    /// The Duo's inner screen and other wide windows: a split, and the side pane open.
    func testCaptureMoreMenu4Wide() throws {
        try skipUnlessAWideWindowIsPossible()
        let pages = [server.address("/article"), server.address("/b")].joined(separator: ",")
        let app = launch(["-PlainOpen", pages, "-PlainSplit"])
        pause(3)
        try XCTSkipUnless(app.chromeOnTop, "a wide window only")
        capture(app, "mm14-split")
        app.terminate()

        let side = launch(["-PlainOpen", server.address("/article"), "-PlainSidePane", "history"])
        pause(6)
        capture(side, "mm15-side-pane")
    }

    /// The tabs menu at the row's text size (the matrix's se-ax3 row: the largest), held as long as
    /// a person would: New Private Tab is in it. Logs every item (`MM|mm17-tabs-menu|…`).
    func testCaptureTabsMenuHeld() throws {
        let app = launch([])
        app.go(to: server.address("/a"), heading: "Page A")
        pause(1)
        app.openTabsMenu(holdFor: 2.5)
        pause(1)
        attachEveryScreen("mm17-tabs-menu")
        for (index, item) in app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'menu.'")).allElementsBoundByIndex.enumerated() {
            let f = item.frame
            print("MM|mm17-tabs-menu|\(index)|\(item.identifier)|\(item.label)|\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width)),\(Int(f.height))|hittable=\(item.isHittable)")
        }
        let item = app.buttons["menu.newPrivateTab"].firstMatch
        XCTAssertTrue(item.waitFor(timeout: 3), "New Private Tab is in the tabs menu at every text size")
        if !item.isHittable { app.swipeDown() }
        item.tap()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 3), "the private tab's field")
        app.closeSearchSheet()
        let pill = app.buttons["addressPill"].firstMatch
        XCTAssertTrue(pill.waitFor(timeout: 3))
        XCTAssertTrue(pill.label.hasPrefix(L("Private Address")), "a private tab opened: \(pill.label)")
    }

    /// More's open, ten times on an ordinary page: `pageSheet.show` (the tap to the sheet at rest)
    /// and the clock, for the before/after numbers of the redesign. Run alone, on one simulator,
    /// for the base and the branch in turn.
    func testMeasureMoreMenuOpen() throws {
        let app = launch(["-PlainSeedArchive"])
        app.go(to: server.address("/long"), heading: "Long Read")
        pause(1.5)
        let show = XCTOSSignpostMetric(
            subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.pageSheetShow)
        )
        let options = XCTMeasureOptions()
        options.iterationCount = 10
        options.invocationOptions = [.manuallyStart, .manuallyStop]
        measure(metrics: [show, XCTClockMetric()], options: options) {
            let more = app.buttons["more"].firstMatch
            startMeasuring()
            more.tap()
            _ = app.buttons["menu.settings"].waitFor(timeout: 3)
            stopMeasuring()
            closeSheet(app)
        }
    }

    // MARK: Helpers

    private func launch(_ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication.isolated()
        app.launchArguments += arguments
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 8) || app.buttons["addressPill"].waitFor(timeout: 4))
        return app
    }

    /// Picks `identifier` in the tabs menu, or closes the menu when it isn't there (a capture
    /// walk goes on).
    private func tabsMenu(_ app: XCUIApplication, _ identifier: String) {
        // At the accessibility sizes the large content viewer shows first, then the menu.
        app.openTabsMenu(holdFor: 2.5)
        let item = app.buttons[identifier].firstMatch
        if item.waitFor(timeout: 3) { item.tap() } else { app.tapOutsideOverlay() }
        pause(0.8)
    }

    private func openSheet(_ app: XCUIApplication) {
        let more = app.buttons["more"].firstMatch
        if more.waitFor(timeout: 2), more.isHittable {
            more.tap()
        } else {
            // The skinny bar has no More: a long press on the pill opens the same sheet.
            app.buttons["addressPill"].firstMatch.press(forDuration: 0.8)
        }
        _ = app.otherElements["pageSheet"].waitFor(timeout: 3)
        pause(1)
    }

    private func closeSheet(_ app: XCUIApplication) {
        guard app.otherElements["pageSheet"].exists else { return }
        app.tapOutsideOverlay()
        _ = app.otherElements["pageSheet"].waitForAbsence(timeout: 3)
        pause(0.6)
    }

    /// Opens More, takes the shot, logs the sheet's controls and whether it scrolls, closes it.
    private func capture(_ app: XCUIApplication, _ name: String) {
        openSheet(app)
        attachEveryScreen(name)
        let sheet = app.otherElements["pageSheet"]
        if sheet.exists {
            let frame = sheet.frame
            let window = app.windowFrame
            // What shows of the sheet: its frame, cut by the window.
            let visible = frame.intersection(window)
            let controls = sheet.descendants(matching: .button).allElementsBoundByIndex
            var lowest: CGFloat = 0
            for (index, control) in controls.enumerated() {
                let f = control.frame
                lowest = max(lowest, f.maxY)
                print("MM|\(name)|\(index)|\(control.identifier)|\(control.label)|\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width)),\(Int(f.height))")
            }
            let scrolls = lowest > visible.maxY + 1
            print("MM|\(name)|fit|controls=\(controls.count)|sheet=\(Int(frame.minX)),\(Int(frame.minY)),\(Int(frame.width)),\(Int(frame.height))|window=\(Int(window.width))x\(Int(window.height))|lowest=\(Int(lowest))|scrolls=\(scrolls)")
        } else {
            print("MM|\(name)|fit|no sheet")
        }
        closeSheet(app)
    }
}
