import PerfSignposts
import XCTest

/// Walks the shell through its states with pauses, attaching a screenshot of each, for design
/// review and screen recordings (docs/workflow.md, Verify). Not a test of behavior: it skips
/// itself unless `PLAIN_CAPTURE=1` reaches the runner. Run it alone:
/// `TEST_RUNNER_PLAIN_CAPTURE=1 xcodebuild ... -only-testing:PlainUITests/CaptureTests test-without-building`,
/// then export the attachments with `xcrun xcresulttool export attachments`.
@MainActor
final class CaptureTests: XCTestCase {
    /// The test server of the merged walks below (each starts its own in its prepare step).
    var server: TestServer!
    /// NewTab walk: PLAIN_CAPTURE_TAG, prefixed to its shots.
    var newTabTag = ""

    func testCaptureShellStates() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainSeedFavorites"]
        app.launch()

        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        pause(1.5)
        attachEveryScreen("1-launch")

        for path in ["/a", "/b"] {
            if !(field.exists && field.hasKeyboardFocus) { app.buttons["addressPill"].tap() }
            field.typeText(server.address(path) + "\n")
            XCTAssertTrue(app.webViews.staticTexts[path == "/a" ? "Page A" : "Page B"].waitFor(timeout: 10))
        }
        app.buttons["addressPill"].tap()
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 10))
        pause(2.5)
        attachEveryScreen("2-page")

        // URL bar focus: the pill grows into the search sheet.
        app.buttons["addressPill"].tap()
        pause(1)
        attachEveryScreen("3-focus")
        field.typeText("Plain")
        pause(1.5)
        attachEveryScreen("4-suggestions")
        // Clear the field (no rows left), then close the sheet (its Close, or a tap outside it).
        field.buttons.firstMatch.tap()
        pause(0.5)
        app.closeSearchSheet()
        pause(1)

        // Toolbar collapse.
        let webView = app.webViews.firstMatch
        webView.swipeUp(velocity: .slow)
        pause(1)
        attachEveryScreen("5-collapsed")
        webView.swipeDown(velocity: .slow)
        pause(1)

        // Page menu from the pill.
        app.buttons["addressPill"].press(forDuration: 0.8)
        pause(1)
        attachEveryScreen("6-menu")
        app.tapOutsideOverlay()
        pause(1)

        // Pull to refresh, slowly, holding past the threshold.
        let start = webView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        let end = webView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 1)
        pause(2)
        attachEveryScreen("7-after-refresh")
    }

    /// The sheets the shell presents: page menu, Settings, Search Engine, History, and the
    /// favorites strip's menu and editor.
    func testCaptureSheets() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainSeedFavorites"]
        app.launch()

        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        for (path, heading) in [("/a", "Page A"), ("/b", "Page B"), ("/long", "Long Read")] {
            if !(field.exists && field.hasKeyboardFocus) { app.buttons["addressPill"].tap() }
            field.typeText(server.address(path) + "\n")
            XCTAssertTrue(app.webViews.staticTexts[heading].waitFor(timeout: 10))
        }
        pause(2.5)

        app.buttons["more"].tap()
        pause(1)
        attachEveryScreen("s1-page-menu")
        app.buttons["menu.settings"].tap()
        pause(1.5)
        attachEveryScreen("s2-settings")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("Search Engine"))).firstMatch.tap()
        pause(1)
        attachEveryScreen("s3-search-engine")
        let back = app.otherElements["settingsSheet"].buttons["BackButton"]
        if back.exists { back.tap() } else { app.buttons["BackButton"].firstMatch.tap() }
        pause(0.8)
        app.buttons[L("Done")].tap()
        pause(1)

        app.buttons["more"].tap()
        pause(1)
        app.buttons[L("History")].tap()
        pause(1.5)
        attachEveryScreen("s4-history")
        // History is a sheet on a phone, the side pane on a wide screen (its X closes it).
        let paneClose = app.buttons["sidePane.close"].firstMatch
        (paneClose.exists ? paneClose : app.buttons[L("Done")]).tap()
        pause(1)

        app.buttons["addressPill"].tap()
        pause(1)
        app.buttons["favorite.0"].press(forDuration: 1)
        pause(1)
        attachEveryScreen("s5-favorites-menu")
        app.buttons[L("Edit Favorites")].tap()
        pause(1.5)
        attachEveryScreen("s6-favorites-editor")
        app.buttons[L("Done")].tap()
        pause(1.5)
        attachEveryScreen("s7-back-to-search")
    }

    /// The bar over a page with a fixed footer, expanded and collapsed: the footer sits above
    /// the resting bar, and the scroll edge effect keeps text under the bar readable.
    func testCaptureFixedFooter() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore"]
        app.launch()

        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.typeText(server.address("/footer") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Footer Page"].waitFor(timeout: 10))
        pause(2)
        attachEveryScreen("f1-footer-expanded")
        app.webViews.firstMatch.swipeUp(velocity: .slow)
        pause(2)
        attachEveryScreen("f2-footer-collapsed")
        // The page's end with the bar expanded: the last line clears the bar.
        for _ in 0..<10 { app.webViews.firstMatch.swipeUp(velocity: .fast) }
        pause(2)
        app.buttons["addressPill"].tap()
        pause(2)
        attachEveryScreen("f3-page-end")
    }

    /// The engine wiring: a page, its menu, the reader view and a permission prompt. Grant the
    /// app location first (`xcrun simctl privacy <udid> grant location <bundle id>`), so the
    /// site's prompt is Plain's, not the system's.
    func testCaptureEngine() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainSeedFavorites"]
        app.launch()

        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.typeText(server.address("/article") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["The Quiet Page"].waitFor(timeout: 10))
        pause(2)
        attachEveryScreen("e1-page")

        app.buttons["more"].tap()
        pause(1)
        attachEveryScreen("e2-page-menu")
        let reader = app.buttons[L("Show Reader")]
        if reader.waitFor(timeout: 2) {
            reader.tap()
            XCTAssertTrue(app.webViews["readerView"].waitFor(timeout: 5))
            pause(1.5)
            attachEveryScreen("e3-reader")
            app.buttons["back"].tap()
            pause(1)
        }

        // The permission prompt: WebKit asks only on secure pages and the simulator has no camera,
        // so a debug launch argument shows the camera prompt over a page.
        app.terminate()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainPreviewPermissionPrompt"]
        app.launch()
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.typeText(server.address("/b") + "\n")
        let allow = app.alerts.buttons[L("Allow")]
        if allow.waitFor(timeout: 8) {
            pause(1)
            attachEveryScreen("e4-permission")
            allow.tap()
        } else {
            attachEveryScreen("e4-no-prompt")
        }
        pause(1)
    }

    /// Tabs (M2): a few real pages, the gallery, a slow bar swipe and a slow swipe up (for the
    /// screen recording's mid-gesture frames), private tabs, the archive, the page menu with its
    /// zoom row, and the Downloads sheet. Real sites need the network; the download comes from the
    /// TestServer.
    func testCaptureTabs() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainSeedFavorites", "-PlainSeedArchive"]
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))

        let sites = ["en.wikipedia.org/wiki/Web_browser", "news.ycombinator.com", "www.apple.com/iphone/", "github.com/WebKit/WebKit"]
        for (index, site) in sites.enumerated() {
            if index > 0 {
                app.openTabsMenu()
                app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("New Tab"))).firstMatch.tap()
            }
            if !(field.exists && field.hasKeyboardFocus) { app.buttons["addressPill"].tap() }
            field.typeText(site + "\n")
            _ = app.webViews.firstMatch.waitFor(timeout: 10)
            pause(4)
        }
        attachEveryScreen("t1-page")

        // Gallery from the tabs button, then back with a card.
        app.openSwitcher()
        pause(1.5)
        attachEveryScreen("t2-gallery")
        let cards = app.scrollViews["tabGallery"].descendants(matching: .any).matching(identifier: "tabCard")
        app.scrollViews["tabGallery"].swipeRight(velocity: .fast)
        cards.matching(NSPredicate(format: "label BEGINSWITH %@", "Hacker News")).firstMatch.tap()
        pause(1.5)

        // A slow bar swipe toward the next tab, held mid-way, then let go.
        let pill = app.buttons["addressPill"]
        let start = pill.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: pill.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)),
                    withVelocity: .slow, thenHoldForDuration: 1.2)
        pause(1.5)
        // And back.
        pill.swipeRight(velocity: .fast)
        pause(1.5)

        // A slow swipe up from the bar into the gallery. A bar at the top (the Duo's inner screen)
        // has no swipe up (state rules, "Duo inner"): Tabs opens the gallery there.
        if !app.chromeOnTop {
            pill.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(
                forDuration: 0.05, thenDragTo: app.windowPoint(CGVector(dx: 0.5, dy: 0.45)),
                withVelocity: .slow, thenHoldForDuration: 0.8
            )
            pause(1.5)
        } else {
            app.openSwitcher()
            pause(1.2)
        }
        XCTAssertTrue(app.scrollViews["tabGallery"].waitFor(timeout: 3), "the gallery is open")
        attachEveryScreen("t3-gallery-swipe")

        // Private: the toggle, a private page, the private gallery.
        app.buttons["galleryPrivate"].tap()
        pause(1.2)
        attachEveryScreen("t4-private-empty")
        // An empty list has one New Tab: the empty state's button (state rules, principle 8).
        app.buttons["emptyNewTab"].tap()
        pause(1)
        field.typeText("en.wikipedia.org/wiki/Private_browsing\n")
        pause(4)
        attachEveryScreen("t5-private-page")
        app.openSwitcher()
        pause(1.5)
        attachEveryScreen("t6-private-gallery")
        app.buttons["galleryRegular"].tap()
        pause(1)

        // The regular list while a private tab is on screen has no Done (state rules §6).
        XCTAssertFalse(app.buttons["galleryDone"].exists, "no Done in a list without the tab on screen")

        // The archive from the gallery's menu.
        app.buttons["galleryMenu"].tap()
        pause(0.8)
        app.buttons[L("Archived Tabs")].tap()
        pause(1.5)
        attachEveryScreen("t7-archive")
        // The archive's own Done: the gallery under the sheet may have another.
        let archive = app.otherElements["archiveSheet"]
        XCTAssertTrue(archive.waitFor(timeout: 3))
        archive.buttons[L("Done")].firstMatch.tap()
        pause(1)
        // The regular list while a private tab is on screen has no Done (state rules §6): a
        // card leads back to a page.
        cards.firstMatch.tap()
        pause(1.5)

        // The page menu, then Site Settings with its zoom row, after one step in.
        app.buttons["more"].tap()
        pause(1)
        attachEveryScreen("t8-page-menu")
        app.openSiteSettings()
        app.buttons["menu.zoomIn"].tap()
        pause(1)
        attachEveryScreen("t8b-page-menu-zoomed")
        app.closeSiteSettings()
        app.closePageSheet()
        pause(1)

        // A download: the toast, then the Downloads sheet. While reading, the inner screen's bar
        // is a slim band: the first tap brings the bar back, the next one edits the address.
        app.buttons["addressPill"].tap()
        if !field.waitFor(timeout: 2) { app.buttons["addressPill"].tap() }
        XCTAssertTrue(field.waitFor(timeout: 3))
        field.typeText(server.address("/files") + "\n")
        XCTAssertTrue(app.webViews.links["Download notes"].waitFor(timeout: 10))
        app.webViews.links["Download notes"].tap()
        pause(1.5)
        attachEveryScreen("t9-download-toast")
        let show = app.buttons["toastButton"]
        if show.waitFor(timeout: 3) { show.tap() }
        pause(1.5)
        attachEveryScreen("t10-downloads")
        app.buttons[L("Done")].firstMatch.tap()
        pause(1)
    }

    /// One page tab into the switcher: a slow swipe up held mid-way (for the recording's frames),
    /// the lone card, then Show All Tabs and the bar's + (New Tab).
    func testCaptureOneTab() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainSeedFavorites"]
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 10))
        pause(2.5)
        attachEveryScreen("o1-page")

        // The swipe up held at three heights, so the recording shows the page part way into its
        // card (a continuous drag drops frames in the simulator's recorder). The first is short of
        // the commit (`SwitcherSwipe`: 0.3 of the way to the card, 0.12 of the page's height) and
        // goes back to the page; the others land in the switcher. The heights are travel from the
        // pill, not places on the screen: how high the pill sits differs per phone.
        let pill = app.buttons["addressPill"]
        let done = app.buttons["galleryDone"]
        if app.chromeOnTop {
            // A top bar has no swipe up (docs/state-rules.md): Tabs opens the switcher there.
            app.openSwitcher()
            XCTAssertTrue(done.waitFor(timeout: 3), "the switcher is open")
        } else {
            let height = app.windowFrame.height
            for (index, travel) in [0.07, 0.2, 0.3].enumerated() {
                let start = pill.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                start.press(
                    forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -travel * height)),
                    withVelocity: .slow, thenHoldForDuration: 1.2
                )
                pause(1.5)
                if index == 0 {
                    XCTAssertFalse(app.scrollViews["tabGallery"].exists, "a swipe short of the commit goes back to the page")
                    XCTAssertTrue(pill.isHittable, "the bar is back")
                } else {
                    XCTAssertTrue(done.waitFor(timeout: 3), "a swipe past the commit opens the switcher")
                }
                if index == 1 {
                    done.tap()
                    pause(1.5)
                }
            }
        }
        attachEveryScreen("o2-switcher")
        app.buttons["galleryDone"].tap()
        pause(1.5)

        app.openTabsMenu()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("Show All Tabs"))).firstMatch.tap()
        pause(1.5)
        app.buttons["galleryNewTab"].tap()
        pause(1.5)
        attachEveryScreen("o4-newtab-search")
    }

    /// The bar in each main state of docs/state-rules.md: first run, the start screen, one page,
    /// several tabs, loading and private; plus the More and tabs menus.
    func testCaptureStateRules() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.isolated()
        // An archive from the start, so the start screen and More show Archived Tabs.
        app.launchArguments += ["-PlainInMemoryStore", "-PlainSeedArchive"]
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        pause(1)
        attachEveryScreen("s1-first-run")
        app.closeSearchSheet()
        pause(1)
        attachEveryScreen("s2-start")
        app.buttons["more"].tap()
        pause(1)
        attachEveryScreen("s2b-start-more")
        app.closePageSheet()
        pause(0.8)

        app.buttons["addressPill"].tap()
        field.typeText(server.address("/a") + "\n")
        pause(2)
        attachEveryScreen("s3-one-page")
        // The start screen while typing: before (empty field) and after (a query with rows).
        app.openTabsMenu()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("New Tab"))).firstMatch.tap()
        pause(1.2)
        attachEveryScreen("s7a-start-typing-before")
        field.typeText("Plain Test")
        pause(1.5)
        attachEveryScreen("s7b-start-typing-after")
        app.closeSearchSheet()
        pause(1)
        // Back to the page: the empty tab goes away when left.
        app.buttons["addressPill"].swipeRight(velocity: .fast)
        pause(1.5)
        app.openTabsMenu()
        pause(1)
        attachEveryScreen("s3b-one-page-tabs-menu")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("New Tab"))).firstMatch.tap()
        field.typeText(server.address("/b") + "\n")
        pause(2)
        app.openTabsMenu()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("New Tab"))).firstMatch.tap()
        field.typeText(server.address("/c") + "\n")
        pause(2)
        attachEveryScreen("s4-several-tabs")
        app.buttons["more"].tap()
        pause(1)
        attachEveryScreen("s4b-several-tabs-more")
        app.closePageSheet()
        pause(0.8)

        app.buttons["addressPill"].tap()
        field.typeText(server.address("/slow") + "\n")
        pause(1.5)
        attachEveryScreen("s5-loading")
        pause(8)

        app.openTabsMenu()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("New Private Tab"))).firstMatch.tap()
        field.typeText(server.address("/b") + "\n")
        pause(2)
        attachEveryScreen("s6-private")

        // Something closed: the start screen offers it back, with the archive.
        app.openTabsMenu()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("New Tab"))).firstMatch.tap()
        pause(0.8)
        app.closeSearchSheet()
        pause(0.8)
        app.buttons["addressPill"].swipeRight(velocity: .fast)
        pause(1.5)
        app.openTabsMenu()
        app.reachInMenu(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("Close Tab"))).firstMatch).tap()
        pause(1)
        app.buttons["more"].tap()
        pause(1)
        attachEveryScreen("s8a-more-with-closed")
        app.closePageSheet()
        pause(0.8)
        app.openTabsMenu()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("New Tab"))).firstMatch.tap()
        pause(0.8)
        app.closeSearchSheet()
        pause(1.2)
        attachEveryScreen("s8b-start-with-closed")
    }

    /// The tab cards' close button: the regular gallery (three local tabs), then the private one.
    /// `PLAIN_CAPTURE_TAG` names the shots (iphone-light, duo-inner-dark, ...).
    func testCaptureCardClose() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let name = ProcessInfo.processInfo.environment["PLAIN_CAPTURE_TAG"] ?? "light"
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore"]
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        for (index, path) in ["/a", "/b", "/c"].enumerated() {
            if index > 0 {
                app.openTabsMenu()
                app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("New Tab"))).firstMatch.tap()
            }
            if !(field.exists && field.hasKeyboardFocus) { app.buttons["addressPill"].tap() }
            field.typeText(server.address(path) + "\n")
            pause(2.5)
        }
        app.openSwitcher()
        pause(1.5)
        attachEveryScreen("cc-gallery-\(name)")
        app.scrollViews["tabGallery"].swipeRight(velocity: .fast)
        pause(1)
        attachEveryScreen("cc-gallery-first-\(name)")
        app.scrollViews["tabGallery"].swipeLeft(velocity: .fast)
        pause(1)
        app.buttons["galleryPrivate"].tap()
        pause(1.2)
        app.buttons["emptyNewTab"].tap()
        pause(1)
        field.typeText(server.address("/a") + "\n")
        pause(2.5)
        app.openSwitcher()
        pause(1.5)
        attachEveryScreen("cc-private-\(name)")
    }

    /// The reader view on its own, for the matrix rows that stress it: an accessibility text size
    /// (`se-ax3`, `17-xxxl`) and the Duo's outer screen. The page, then the reader at the top and
    /// scrolled. `PLAIN_CAPTURE_TAG` names the shots.
    func testCaptureReader() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let name = ProcessInfo.processInfo.environment["PLAIN_CAPTURE_TAG"] ?? "reader"
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainInMemoryStore"]
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.typeText(server.address("/article") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["The Quiet Page"].waitFor(timeout: 10))
        pause(1.5)
        app.buttons["more"].tap()
        let reader = app.buttons[L("Show Reader")]
        XCTAssertTrue(reader.waitFor(timeout: 3), "the article offers the reader")
        reader.tap()
        let readerView = app.webViews["readerView"]
        XCTAssertTrue(readerView.waitFor(timeout: 5))
        pause(1.5)
        attachEveryScreen("rd1-reader-\(name)")
        readerView.swipeUp(velocity: .slow)
        pause(1)
        attachEveryScreen("rd2-reader-scrolled-\(name)")
    }

    /// The Paper surfaces: the intro, the start screen (keyboard up and down), the page sheet, the reader view,
    /// Settings and the gallery. Set the simulator's appearance first (`xcrun simctl ui <udid>
    /// appearance dark`); `PLAIN_CAPTURE_TAG` names the shots (light, dark).
    func testCapturePaper() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        do {
            let name = ProcessInfo.processInfo.environment["PLAIN_CAPTURE_TAG"] ?? "light"
            let intro = XCUIApplication.isolated()
            intro.launchArguments += ["-PlainShowIntro"]
            intro.launch()
            pause(3)
            attachEveryScreen("p0-intro-\(name)")
            intro.terminate()

            let app = XCUIApplication.isolated()
            app.launchArguments += ["-PlainInMemoryStore"]
            app.launch()
            let field = app.textFields["searchField"]
            XCTAssertTrue(field.waitFor(timeout: 5))
            pause(1.5)
            attachEveryScreen("p1-start-\(name)")

            field.typeText(server.address("/article") + "\n")
            XCTAssertTrue(app.webViews.staticTexts["The Quiet Page"].waitFor(timeout: 10))
            pause(1.5)
            app.buttons["more"].tap()
            let reader = app.buttons[L("Show Reader")]
            if reader.waitFor(timeout: 3) {
                pause(1)
                attachEveryScreen("p1a-page-sheet-\(name)")
                reader.tap()
                XCTAssertTrue(app.webViews["readerView"].waitFor(timeout: 5))
                pause(1.5)
                attachEveryScreen("p2-reader-\(name)")
                app.buttons["back"].tap()
                pause(1)
            }

            app.buttons["more"].tap()
            app.buttons["menu.settings"].tap()
            pause(1.5)
            attachEveryScreen("p3-settings-\(name)")
            app.buttons[L("Done")].firstMatch.tap()
            pause(1)

            // A new tab beside the page: its start screen with the keyboard down, then the gallery
            // (an empty tab leaves it, docs/state-rules.md). The tabs button sits under the keyboard.
            app.openTabsMenu()
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("New Tab"))).firstMatch.tap()
            pause(1)
            let start = app.otherElements["emptyTab"]
            if start.exists { start.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap() }
            pause(1)
            attachEveryScreen("p4-start-keyboard-down-\(name)")
            if app.tabsButton.waitFor(timeout: 2), app.tabsButton.isHittable {
                app.openSwitcher()
            } else {
                app.buttons["addressPill"].swipeUp(velocity: .fast)
            }
            pause(1.5)
            attachEveryScreen("p5-gallery-\(name)")
        }
    }

    /// The polish lane's states: the page menu and its Site Settings, Find on Page with the bar
    /// out of the way, a failed page's pill, the switcher with two cards, and the start screen
    /// with Tabs and More beside the pill.
    func testCapturePolish() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainSeedFavorites"]
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.typeText(server.address("/a") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 10))
        app.buttons["addressPill"].tap()
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 10))
        pause(2)

        app.buttons["more"].tap()
        pause(1)
        attachEveryScreen("p1-page-menu")
        let site = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("Site Settings"))).firstMatch
        if site.exists {
            site.tap()
            pause(1)
            attachEveryScreen("p2-site-settings")
        }
        // The first tap outside closes Site Settings' menu; the page sheet is still under it.
        app.closeSiteSettings()
        app.closePageSheet()

        app.buttons["more"].tap()
        pause(0.8)
        app.buttons[L("Find on Page")].tap()
        pause(1.5)
        app.typeText("Paragraph")
        pause(1)
        attachEveryScreen("p3-find")
        app.typeText("\n")
        pause(1.5)
        attachEveryScreen("p4-find-keyboard-down")
        let close = app.buttons.matching(NSPredicate(format: "label IN %@", [L("Done"), L("Close")])).firstMatch
        if close.exists { close.tap() }
        pause(1.5)
        attachEveryScreen("p5-find-closed")

        // A load that fails: the pill shows the address that was tried.
        app.buttons["addressPill"].tap()
        field.typeText("127.0.0.1:9/nothing-here\n")
        pause(4)
        attachEveryScreen("p6-failed")

        // Two cards in the switcher.
        app.openTabsMenu()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("New Tab"))).firstMatch.tap()
        pause(0.8)
        field.typeText(server.address("/b") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 10))
        pause(2)
        let pill = app.buttons["addressPill"]
        // The pill's pull with the bar at the bottom; a bar at the top (the Duo's inner screen)
        // has no swipe up (state rules, "Duo inner"): Tabs opens the switcher there.
        if !app.chromeOnTop {
            pill.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(
                forDuration: 0.05, thenDragTo: app.windowPoint(CGVector(dx: 0.5, dy: 0.45)),
                withVelocity: .slow, thenHoldForDuration: 1.5
            )
        } else {
            app.openSwitcher()
        }
        XCTAssertTrue(app.buttons["galleryNewTab"].waitFor(timeout: 3), "the switcher is open")
        pause(1.5)
        attachEveryScreen("p7-switcher")

        // A new tab with others open: Tabs and More beside the pill.
        app.buttons["galleryNewTab"].tap()
        pause(1)
        app.closeSearchSheet()
        pause(1.5)
        attachEveryScreen("p8-start-with-tabs")
    }

    /// Reading a long page with a fixed footer: expanded, the pill, hidden, and each way back
    /// (scroll up, a tap on the bottom edge, the page's end), for the scroll chrome's review.
    func testCaptureScrollChrome() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.introSeen()
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 20))
        field.typeText(server.address("/footer") + "\n")
        let webView = app.webViews.firstMatch
        XCTAssertTrue(webView.staticTexts["Footer Page"].waitFor(timeout: 10))
        pause(2)
        attachEveryScreen("scroll-1-expanded")

        func drag(_ from: CGFloat, _ to: CGFloat) {
            let start = webView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: from))
            let end = webView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: to))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        drag(0.6, 0.5)
        pause(1.5)
        attachEveryScreen("scroll-2-pill")
        webView.swipeUp(velocity: .slow)
        pause(2)
        attachEveryScreen("scroll-3-hidden")
        drag(0.4, 0.5)
        pause(1.5)
        attachEveryScreen("scroll-4-back-scroll-up")
        webView.swipeUp(velocity: .slow)
        pause(1.5)
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.995)).tap()
        pause(1.5)
        attachEveryScreen("scroll-5-back-edge-tap")
        webView.swipeUp(velocity: .slow)
        pause(1)
        let end = webView.staticTexts["End of page."]
        for _ in 0..<14 where !(end.exists && end.isHittable) { webView.swipeUp(velocity: .fast) }
        pause(2.5)
        attachEveryScreen("scroll-6-back-page-end")
    }

    /// The hidden bar coming back over a fixed footer, for a frame strip: the caller records the
    /// screen (`simctl io recordVideo`) while this runs. Each reveal follows a 2 s still, so the
    /// strip can find it: a tap on the bottom edge, then a move up.
    func testCaptureRevealOverFooter() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.introSeen()
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 20))
        field.typeText(server.address("/footer") + "\n")
        let webView = app.webViews.firstMatch
        XCTAssertTrue(webView.staticTexts["Footer Page"].waitFor(timeout: 10))
        pause(1.5)
        webView.swipeUp(velocity: .slow)
        pause(2)
        attachEveryScreen("reveal-0-hidden")
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.995)).tap()
        pause(2)
        attachEveryScreen("reveal-1-edge-tap")
        webView.swipeUp(velocity: .slow)
        pause(2)
        let start = webView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
        start.press(forDuration: 0.05, thenDragTo: webView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)),
                    withVelocity: .slow, thenHoldForDuration: 0.3)
        pause(2)
        attachEveryScreen("reveal-2-scroll-up")
    }

    /// The bar over pages with a fixed, a sticky, a dark page's and no header, on any screen (the
    /// Duo's inner top bar, or the bottom bar of phones and the outer screen, where the page runs
    /// under the status bar): at rest (no band of the header's color behind Plain's controls, the
    /// first line under them), read part way (the pill, then hidden), revealed mid-page, back at
    /// the top, and back from another page. Each step follows a 2 s still, so a screen recording
    /// made alongside (`simctl io recordVideo`) gives a frame strip of every collapse and reveal.
    /// On the unfolded Duo the shots are the inner screen (the largest); a recording of the inner
    /// display (`--display=<id>`) gives the frames between them. Pass the
    /// device's status corner with `TEST_RUNNER_PLAIN_STATUS_CORNER=828,24,100,45` there.
    func testCaptureBarOverHeaders() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.introSeen()
        if let corner = ProcessInfo.processInfo.environment["PLAIN_STATUS_CORNER"] {
            app.launchArguments += ["-PlainStatusCorner", corner]
        }
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 20))
        let webView = app.webViews.firstMatch
        func open(_ path: String, _ heading: String) {
            if !(field.exists && field.hasKeyboardFocus) {
                app.buttons["addressPill"].tap()
                XCTAssertTrue(field.waitFor(timeout: 2))
            }
            field.typeText(server.address(path) + "\n")
            XCTAssertTrue(webView.staticTexts[heading].waitFor(timeout: 10))
            pause(2)
        }
        func drag(_ from: CGFloat, _ to: CGFloat) {
            let start = webView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: from))
            let end = webView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: to))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        for (path, heading, name) in [
            ("/fixed-header", "Fixed Header Page", "fixed"), ("/sticky-header", "Sticky Header Page", "sticky"),
            ("/dark-header", "Dark Header Page", "dark"), ("/long", "Long Read", "none"),
        ] {
            open(path, heading)
            attachEveryScreen("\(name)-1-rest")
            drag(0.6, 0.45)
            pause(2)
            attachEveryScreen("\(name)-2-pill")
            webView.swipeUp(velocity: .slow)
            pause(2)
            attachEveryScreen("\(name)-3-hidden")
            drag(0.4, 0.55)
            pause(2)
            attachEveryScreen("\(name)-4-revealed")
            for _ in 0..<4 { webView.swipeDown(velocity: .fast) }
            pause(2)
            attachEveryScreen("\(name)-5-top")
        }
        // Back to a page with a fixed header from another page: restored at its top, as it was.
        open("/fixed-header", "Fixed Header Page")
        open("/b", "Page B")
        app.buttons["back"].tap()
        XCTAssertTrue(webView.staticTexts["Fixed Header Page"].waitFor(timeout: 10))
        pause(2)
        attachEveryScreen("fixed-6-back")
    }

    /// The page menu on a readerable page, a foreign page, and a readerable foreign page with a
    /// closed tab to reopen (its tallest common state), for the fit on the Duo's outer screen.
    func testCapturePageMenuStates() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestTranslator", "-PlainTranslateHintShown", "YES"]
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 20))
        func open(_ path: String, _ heading: String) {
            if !(field.exists && field.hasKeyboardFocus) {
                app.buttons["addressPill"].tap()
                XCTAssertTrue(field.waitFor(timeout: 2))
            }
            field.typeText(server.address(path) + "\n")
            XCTAssertTrue(app.webViews.staticTexts[heading].waitFor(timeout: 10))
            pause(2)
        }
        func menuShot(_ name: String) {
            app.buttons["more"].tap()
            XCTAssertTrue(app.buttons["menu.settings"].waitFor(timeout: 3))
            pause(1)
            attachEveryScreen(name)
            app.closePageSheet()
            pause(0.8)
        }
        open("/article", "The Quiet Page")
        menuShot("menu-1-readerable")
        open("/french", "Le marché du samedi")
        menuShot("menu-2-foreign")
        app.openTabsMenu()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("New Tab"))).firstMatch.tap()
        open("/b", "Page B")
        app.openTabsMenu()
        app.reachInMenu(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("Close Tab"))).firstMatch).tap()
        pause(1)
        open("/french-article", "La page tranquille")
        menuShot("menu-3-readerable-foreign-reopen")
    }

    /// History and Archived Tabs with search under the title: at rest, with rows scrolled under the
    /// field, and searching.
    func testCaptureHistorySearch() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainSeedArchive"]
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 20))
        let pages = [("/a", "Page A"), ("/b", "Page B"), ("/c", "Page C"), ("/article", "The Quiet Page"),
                     ("/long", "Long Read"), ("/footer", "Footer Page"), ("/french", "Le marché du samedi"),
                     ("/files", "Files"), ("/count", "Load 1"), ("/light-site", "Light Only"), ("/french-article", "La page tranquille")]
        for (path, heading) in pages {
            if !(field.exists && field.hasKeyboardFocus) { app.buttons["addressPill"].tap() }
            field.typeText(server.address(path) + "\n")
            _ = app.webViews.staticTexts[heading].waitFor(timeout: 10)
        }
        pause(1.5)
        app.buttons["more"].tap()
        XCTAssertTrue(app.buttons["menu.history"].waitFor(timeout: 3))
        app.buttons["menu.history"].tap()
        pause(1.5)
        attachEveryScreen("h1-history")
        let search = app.searchFields.firstMatch
        if search.waitFor(timeout: 2) {
            search.tap()
            search.typeText("Page")
            pause(1.5)
            attachEveryScreen("h2-history-searching")
            // Out of search: the field's own Clear, or the rows stay filtered to two and there is
            // nothing to scroll; then the keyboard down, off the rows.
            app.buttons[L("Clear")].firstMatch.tap()
            search.typeText("\n")
            XCTAssertTrue(app.keyboards.firstMatch.waitForAbsence(timeout: 3), "the keyboard is down")
            pause(1)
        }
        // Rows scrolled a little way (the sheet's field scrolls away under the title), then further.
        // The list is History's own, in its sheet or in the side pane: with the pane open the app's
        // first collection view is the tab strip, and a drag there lifts a tab and opens its menu.
        let pane = app.otherElements["sidePane"], sheet = app.otherElements["historySheet"]
        XCTAssertTrue(pane.exists || sheet.exists, "History is open, in its sheet or in the side pane")
        let inPane = pane.exists, history = inPane ? pane : sheet
        let list = history.collectionViews.firstMatch
        XCTAssertTrue(list.waitFor(timeout: 3), "History's list")
        // The newest row goes up with the list, unless the oldest already shows (a tall iPad).
        let newest = history.staticTexts["La page tranquille"].firstMatch, oldest = history.staticTexts["Plain Test A"].firstMatch
        let scrolls = !oldest.exists || oldest.frame.maxY > list.frame.maxY
        let top = newest.frame.minY
        app.scroll(list, from: 0.6, to: 0.45)
        attachEveryScreen("h3-history-scrolled")
        app.scroll(list)
        attachEveryScreen("h4-history-scrolled-more")
        let atEnd = oldest.exists && oldest.frame.maxY <= list.frame.maxY
        XCTAssertTrue(!scrolls || atEnd || !newest.exists || newest.frame.minY < top - 40, "History's rows scrolled")
        // The pane's X, or the sheet's Done: its header stays put over the scrolled rows.
        let close = inPane ? app.buttons["sidePane.close"].firstMatch : sheet.buttons[L("Done")].firstMatch
        XCTAssertTrue(close.exists, "History's way out")
        close.tap()
        XCTAssertTrue(history.waitForAbsence(timeout: 3), "History closed")
        pause(1)
        app.pickInTabsMenu("menu.archivedTabs")
        XCTAssertTrue(app.otherElements["archiveSheet"].waitFor(timeout: 3), "Archived Tabs opened")
        pause(1.5)
        attachEveryScreen("h5-archive")
    }

    /// The Archive in its sections (the seed fills Today, Yesterday, This Week and Earlier): at
    /// rest, scrolled to the footer, and searching.
    func testCaptureArchive() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainSeedArchive"]
        app.launch()
        openArchive(app, server)
        pause(1.5)
        attachEveryScreen("a1-archive")
        // The sheet's own list, not the tab strip beside it on a wide window, to its very end.
        let sheet = app.otherElements["archiveSheet"], list = sheet.collectionViews.firstMatch
        let search = sheet.searchFields.firstMatch
        // Where the search field rests at the top. Scrolled away it hides under the title bar, but
        // its frame still lies inside the list (y 88 under a list from 68 on the Air), so only
        // its resting place says the list is back at the top.
        let restY = search.exists ? search.frame.minY : list.frame.minY
        let footer = sheet.staticTexts.matching(NSPredicate(format: "label ENDSWITH %@", testLanguage == "es" ? "después de 30 días." : "deleted after 30 days.")).firstMatch
        XCTAssertTrue(app.scroll(list, until: footer), "the archive's footer is on screen")
        attachEveryScreen("a2-archive-footer")
        // Back to the top, no further: a drag down there would close the sheet.
        for _ in 0..<12 where !(search.exists && search.frame.minY >= restY - 1) { list.swipeDown(velocity: .fast) }
        pause(1)
        if search.waitFor(timeout: 2) {
            search.tap()
            search.typeText("apple")
            pause(1.5)
            attachEveryScreen("a3-archive-searching")
        }
    }

    /// The Archive opened over a full archive (1,000 tabs over 30 days): the read and the
    /// sections (`archive.load`) and the wall clock from the tap to the first row, five times.
    func testMeasureFullArchiveOpen() throws {
        try measureArchiveOpen(seed: "-PlainSeedFullArchive")
    }

    /// The same over the small seed (7 tabs): what opening costs without the archive's size.
    func testMeasureSmallArchiveOpen() throws {
        try measureArchiveOpen(seed: "-PlainSeedArchive")
    }

    private func measureArchiveOpen(seed: String) throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", seed]
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.typeText(server.address("/a") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 10))
        let load = XCTOSSignpostMetric(
            subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.archiveLoad)
        )
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        options.invocationOptions = [.manuallyStart, .manuallyStop]
        measure(metrics: [load, XCTClockMetric()], options: options) {
            app.openTabsMenu()
            let item = app.buttons["menu.archivedTabs"]
            XCTAssertTrue(item.waitFor(timeout: 3))
            startMeasuring()
            item.tap()
            XCTAssertTrue(app.buttons.matching(identifier: "archiveRow").firstMatch.waitFor(timeout: 5))
            stopMeasuring()
            attachEveryScreen("m-archive\(seed)")
            // The sheet's own pinned header holds Done, not a navigation bar.
            let archive = app.otherElements["archiveSheet"]
            archive.buttons[L("Done")].firstMatch.tap()
            XCTAssertTrue(archive.waitForNonExistence(timeout: 3))
        }
    }

    /// Hitches while flinging through a full archive's sections (1,000 rows), five times.
    func testMeasureFullArchiveScroll() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainSeedFullArchive"]
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.typeText(server.address("/a") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 10))
        app.pickInTabsMenu("menu.archivedTabs")
        // The sheet's list: the app's first collection view is the tab strip on a wide window.
        let list = app.otherElements["archiveSheet"].collectionViews.firstMatch
        XCTAssertTrue(list.waitFor(timeout: 5))
        XCTAssertTrue(app.buttons.matching(identifier: "archiveRow").firstMatch.waitFor(timeout: 5))
        let scroll = XCTMeasureOptions()
        scroll.iterationCount = 5
        scroll.invocationOptions = [.manuallyStop]
        measure(metrics: [XCTHitchMetric(application: app), XCTOSSignpostMetric.scrollingAndDecelerationMetric], options: scroll) {
            list.swipeUp(velocity: .fast)
            list.swipeUp(velocity: .fast)
            stopMeasuring()
            list.swipeDown(velocity: .fast)
            list.swipeDown(velocity: .fast)
        }
        for _ in 0 ..< 6 { list.swipeUp(velocity: .fast) }
        pause(1)
        attachEveryScreen("m-full-archive-scrolled")
        let newest = list.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Archived page 0'")).firstMatch
        XCTAssertTrue(list.exists && !newest.exists, "the archive scrolled")
    }

    /// Opens a page, then the Archive from the page sheet.
    private func openArchive(_ app: XCUIApplication, _ server: TestServer) {
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.typeText(server.address("/a") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 20))
        pause(1)
        app.pickInTabsMenu("menu.archivedTabs")
        XCTAssertTrue(app.otherElements["archiveSheet"].waitFor(timeout: 3))
    }

}

// MARK: - BarMenu (was BarMenuCaptureTests)

/// Captures for the bar buttons' long-press menus over body text: "+" and Tabs lift only their own
/// round slot on Paper, with no blurred rectangle and none of the glow under the bar. Not a test of
/// behavior: it skips unless `PLAIN_CAPTURE=1` reaches the runner.
extension CaptureTests {
    private func prepareBarMenu() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = false
        server = try startTestServer()
    }

    func testCaptureBarMenuLift() throws {
        try prepareBarMenu()
        let app = XCUIApplication.isolated()
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].firstMatch.tap()
            XCTAssertTrue(field.waitFor(timeout: 2))
        }
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 15))
        pause(1)
        for kind in ["newTab", "tabs"] {
            let button = app.buttons[kind].firstMatch
            guard button.waitFor(timeout: 3), button.isHittable else { continue }
            button.press(forDuration: app.barMenuHold())
            pause(1.2)
            attachMainScreen("barmenu-lift-\(kind)")
            app.tapOutsideOverlay()
            pause(1)
        }
    }
}

// MARK: - EmptyTab (was EmptyTabCaptureTests)

/// Empty tabs as tabs (docs/decisions.md, "An empty tab is a tab"), paced for a screen recording
/// and frame strips: a New Tab into the switcher and back, three New Tab cards, a private New Tab
/// card. `PLAIN_CAPTURE=1` only (`TEST_RUNNER_PLAIN_CAPTURE=1` from xcodebuild).
extension CaptureTests {
    private func prepareEmptyTab() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = false
        server = try startTestServer()
    }

    private func emptyTabLaunch() -> XCUIApplication {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        return app
    }

    private func emptyTabGo(_ app: XCUIApplication, to path: String, heading: String) {
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].tap()
            XCTAssertTrue(field.waitFor(timeout: 2))
        }
        field.typeText(server.address(path) + "\n")
        XCTAssertTrue(app.webViews.staticTexts[heading].firstMatch.waitFor(timeout: 10))
    }

    private func emptyTabCloseSheet(_ app: XCUIApplication) {
        let grabber = app.buttons["search.close"], cancel = app.buttons["search.cancel"]
        let ready = NSPredicate { _, _ in (grabber.exists && grabber.isHittable) || cancel.exists }
        _ = fastWait(for: [XCTNSPredicateExpectation(predicate: ready, object: nil)], timeout: 3)
        (grabber.exists && grabber.isHittable ? grabber : cancel).tap()
        Thread.sleep(forTimeInterval: 0.8)
    }

    private func emptyTabNewTabCard(_ app: XCUIApplication, private isPrivate: Bool = false) -> XCUIElement {
        app.scrollViews["tabGallery"].descendants(matching: .any).matching(identifier: "tabCard")
            .matching(NSPredicate(format: "label == %@", isPrivate ? L("New Tab") + ", " + L("Private") : L("New Tab"))).firstMatch
    }

    /// A New Tab (the switcher's "+", closed untouched onto its start screen), Tabs: the start
    /// screen shrinks into its card; a tap on the card grows it back.
    func testCaptureNewTabIntoTheSwitcherAndBack() throws {
        try prepareEmptyTab()
        let app = emptyTabLaunch()
        emptyTabGo(app, to: "/a", heading: "Page A")
        app.openSwitcher()
        XCTAssertTrue(app.scrollViews["tabGallery"].waitFor(timeout: 3))
        app.buttons["galleryNewTab"].tap()
        emptyTabCloseSheet(app)
        Thread.sleep(forTimeInterval: 1.5)
        app.openSwitcher()
        XCTAssertTrue(emptyTabNewTabCard(app).waitFor(timeout: 3))
        Thread.sleep(forTimeInterval: 1.5)
        emptyTabNewTabCard(app).tap()
        XCTAssertTrue(app.scrollViews["tabGallery"].waitForNonExistence(timeout: 3))
        Thread.sleep(forTimeInterval: 1.5)
    }

    /// ⌘⇧\ from a New Tab's open field: the field closes at once and the resting start screen
    /// zooms into its card. The last motion of the recording.
    func testCaptureShowAllTabsFromTheOpenField() throws {
        try prepareEmptyTab()
        let app = emptyTabLaunch()
        emptyTabGo(app, to: "/a", heading: "Page A")
        try app.typeKeyReachingPlain("t", modifierFlags: .command)
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 3))
        Thread.sleep(forTimeInterval: 2)
        try app.typeKeyReachingPlain("\\", modifierFlags: [.command, .shift])
        XCTAssertTrue(emptyTabNewTabCard(app).waitFor(timeout: 3))
        Thread.sleep(forTimeInterval: 2)
    }

    /// After a relaunch, the first tap on a New Tab card: its start screen grows out of the card.
    /// The last motion of the recording.
    func testCaptureFirstGrowAfterRelaunch() throws {
        try prepareEmptyTab()
        var app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainTestStore", "-PlainResetStore"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        emptyTabGo(app, to: "/a", heading: "Page A")
        app.openSwitcher()
        XCTAssertTrue(app.scrollViews["tabGallery"].waitFor(timeout: 3))
        app.buttons["galleryNewTab"].tap()
        app.textFields["searchField"].typeText("x")
        emptyTabCloseSheet(app)
        app.openSwitcher()
        let page = app.scrollViews["tabGallery"].descendants(matching: .any).matching(identifier: "tabCard")
            .matching(NSPredicate(format: "label BEGINSWITH 'Plain Test A'")).firstMatch
        XCTAssertTrue(page.waitFor(timeout: 3))
        // Mostly under the selected New Tab in the cascade: its uncovered edge.
        page.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.5)).tap()
        XCTAssertTrue(app.webViews.staticTexts["Page A"].firstMatch.waitFor(timeout: 5))
        XCUIApplication.leaveForAnotherApp()
        Thread.sleep(forTimeInterval: 2)
        app.terminate()

        app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainTestStore"]
        app.launch()
        XCTAssertTrue(app.webViews.staticTexts["Page A"].firstMatch.waitFor(timeout: 10))
        Thread.sleep(forTimeInterval: 2)
        app.openSwitcher()
        XCTAssertTrue(emptyTabNewTabCard(app).waitFor(timeout: 3))
        Thread.sleep(forTimeInterval: 2)
        emptyTabNewTabCard(app).tap()
        XCTAssertTrue(app.scrollViews["tabGallery"].waitForNonExistence(timeout: 3))
        Thread.sleep(forTimeInterval: 2)
    }

    /// Three New Tabs: three New Tab cards beside a page.
    func testCaptureThreeNewTabCards() throws {
        try prepareEmptyTab()
        let app = emptyTabLaunch()
        emptyTabGo(app, to: "/a", heading: "Page A")
        for _ in 0..<3 {
            app.openSwitcher()
            XCTAssertTrue(app.scrollViews["tabGallery"].waitFor(timeout: 3))
            app.buttons["galleryNewTab"].tap()
            emptyTabCloseSheet(app)
        }
        app.openSwitcher()
        XCTAssertTrue(emptyTabNewTabCard(app).waitFor(timeout: 3))
        Thread.sleep(forTimeInterval: 2)
    }

    /// New Private Tab over a page, closed untouched (it stays: another mode), Tabs: its private
    /// New Tab card on Night, then back into it.
    func testCapturePrivateNewTabCard() throws {
        try prepareEmptyTab()
        let app = emptyTabLaunch()
        emptyTabGo(app, to: "/a", heading: "Page A")
        app.tapNewTabOfOtherKind(toPrivate: true)
        emptyTabCloseSheet(app)
        Thread.sleep(forTimeInterval: 1.5)
        app.openSwitcher()
        XCTAssertTrue(emptyTabNewTabCard(app, private: true).waitFor(timeout: 3))
        Thread.sleep(forTimeInterval: 1.5)
        emptyTabNewTabCard(app, private: true).tap()
        XCTAssertTrue(app.scrollViews["tabGallery"].waitForNonExistence(timeout: 3))
        Thread.sleep(forTimeInterval: 1.5)
    }
}

// MARK: - Gesture (was GestureCaptureTests)

/// Captures for the gestures lane (docs/research/gestures.md): the history list on Back's long
/// press, the tabs menu with Close All, and a slow pull to refresh (record the screen alongside
/// for its color cycle: `simctl io <udid> recordVideo`). Not a test of behavior: it skips unless
/// `PLAIN_CAPTURE=1` reaches the runner; `scripts/matrix.sh` names it to get a sheet per screen.
extension CaptureTests {
    private func prepareGesture() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = false
        server = try startTestServer()
    }

    private func gestureLaunch() -> XCUIApplication {
        let app = XCUIApplication.isolated()
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        return app
    }

    private func gestureGo(_ app: XCUIApplication, _ path: String, heading: String) {
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].firstMatch.tap()
            XCTAssertTrue(field.waitFor(timeout: 2))
        }
        field.typeText(server.address(path) + "\n")
        XCTAssertTrue(app.webViews.staticTexts[heading].waitFor(timeout: 15))
    }

    func testCaptureGestureMenus() throws {
        try prepareGesture()
        let app = gestureLaunch()
        gestureGo(app, "/a", heading: "Page A")
        app.webViews.links["Go to B"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 10))
        // Back gets its list once the link's page has committed.
        let back = app.buttons["back"].firstMatch
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in back.exists && back.isEnabled }, object: nil)
        XCTAssertEqual(fastWait(for: [enabled], timeout: 6), .completed)
        pause(1)
        back.press(forDuration: app.barMenuHold(ordinary: 1.2))
        XCTAssertTrue(app.buttons["history.-1"].waitFor(timeout: 4))
        pause(0.6)
        attachMainScreen("gestures-history")
        app.buttons["history.-1"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 10))

        app.typeKey("t", modifierFlags: .command)
        app.textFields["searchField"].typeText(server.address("/c") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page C"].waitFor(timeout: 10))
        pause(0.5)
        app.openTabsMenu()
        XCTAssertTrue(app.buttons["menu.newTab"].firstMatch.waitFor(timeout: 3))
        pause(0.6)
        attachMainScreen("gestures-tabsmenu")
        app.reachInMenu(app.buttons["menu.closeAllTabs"].firstMatch).tap()
        XCTAssertTrue(app.buttons["confirm.closeAllTabs"].firstMatch.waitFor(timeout: 3))
        pause(0.6)
        attachMainScreen("gestures-closeall")
    }

    /// The edge swipe back to the opener, held halfway for 3 s: the opener's live page shows under
    /// the leaving one (with the pop's parallax and shadow), not paper. The hold is for frames
    /// taken from outside the test (`simctl io screenshot` in a loop, or a recording); the test's
    /// own shots are before and after.
    func testCaptureOpenerEdgeSwipe() throws {
        try prepareGesture()
        let app = gestureLaunch()
        gestureGo(app, "/opener", heading: "Opener Page")
        app.webViews.links["Open B in a new tab"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 10))
        pause(1)
        attachMainScreen("gestures-opener-before")
        let window = app.windows.firstMatch
        let edge = window.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: 1, dy: 0))
        edge.press(
            forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)),
            withVelocity: .slow, thenHoldForDuration: 3
        )
        pause(1.5)
        attachMainScreen("gestures-opener-after")
    }

    /// A slow pull, held past the threshold, then let go: the video shows the colors running
    /// faster toward the threshold, the fill and the spin. Then the same in a private tab.
    func testCapturePullSlowly() throws {
        try prepareGesture()
        let app = gestureLaunch()
        // The long page, whose reload answers slowly: the arrow spins to its 1.5 s limit, long
        // enough to see that it turns on its own center.
        gestureGo(app, "/long?reload=slow", heading: "Long Read")
        pause(1)
        let page = app.webViews.firstMatch
        let start = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        let end = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62))
        start.press(forDuration: 0.1, thenDragTo: end, withVelocity: XCUIGestureVelocity(160), thenHoldForDuration: 1.2)
        pause(2)
        attachMainScreen("gestures-pull-after")

        try app.typeKeyReachingPlain("n", modifierFlags: [.command, .shift])
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 6))
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 10))
        pause(1)
        start.press(forDuration: 0.1, thenDragTo: end, withVelocity: XCUIGestureVelocity(160), thenHoldForDuration: 1.2)
        pause(2)
    }
}

// MARK: - NewTab (was NewTabCaptureTests)

/// Screenshots of the quick ways to a new tab (docs/research/new-tab.md), for design review: the
/// bar with New Tab on a page, its long-press menu, a strip of frames right after the tap, the new
/// tab's field, the start screen with no "+", two tabs (the inner screen's strip without a "+" of
/// its own), and a stray "+" closed untouched going back to the page. Not a test of behavior: it
/// skips unless `PLAIN_CAPTURE=1` reaches the runner.
extension CaptureTests {
    func testCaptureNewTab() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        newTabTag = environment["PLAIN_CAPTURE_TAG"] ?? "shot"
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())

        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 10))
        // The start screen, field closed: no "+" (already a new tab).
        newTabCloseSheet(app)
        pause(1.2)
        newTabShot("nt-0-start-no-plus")
        app.buttons["addressPill"].tap()
        XCTAssertTrue(field.waitFor(timeout: 3))
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].firstMatch.waitFor(timeout: 15))
        pause(1.5)
        newTabShot("nt-1-page-bar")

        // The other kind's menu: the long press on "+" (the Duo), or the tabs menu (a phone,
        // whose bar has no "+").
        XCTAssertTrue(app.buttons["more"].firstMatch.waitFor(timeout: 2))
        let menuItem: XCUIElement
        if app.barHasNewTab {
            app.buttons["newTab"].firstMatch.press(forDuration: app.barMenuHold())
            menuItem = app.buttons["newTabMenu.private"].firstMatch
        } else {
            app.openTabsMenu()
            menuItem = app.buttons["menu.closeTab"].firstMatch
        }
        XCTAssertTrue(menuItem.waitFor(timeout: 3), "the menu opened")
        pause(0.8)
        newTabShot("nt-2-plus-menu")
        // Close the menu without choosing: a tap on the page, away from the menu and from the
        // Dynamic Island. On a phone on its side the island sits at the window's left edge, and
        // the simulator's island takes a tap there: the old point (0.04, 0.55) never reached
        // Plain, the menu stayed open, and the next tap on More landed on its Close Tab row
        // (17-land and max-land in b121's matrix; a real phone passes the tap to the app).
        app.tapOutsideOverlay()
        XCTAssertTrue(menuItem.waitForNonExistence(timeout: 3), "the tap on the page closed the menu")
        pause(0.8)

        // The tap, and the frames right after it, as fast as the runner takes them.
        app.tapNewTab()
        for frame in 1...6 { newTabShot("nt-3-after-tap-\(frame)") }
        pause(1)
        newTabShot("nt-4-new-tab-field")

        field.typeText(server.address("/a") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page A"].firstMatch.waitFor(timeout: 10))
        pause(1.5)
        newTabShot("nt-5-two-tabs")

        // A stray "+": the field closed untouched leaves the new tab, with frames of the way.
        app.tapNewTab()
        pause(1)
        newTabCloseSheet(app)
        for frame in 1...4 { newTabShot("nt-6-cancel-\(frame)") }
        pause(1.5)
        newTabShot("nt-7-new-tab")
    }

    /// Closes the search sheet by hand, as a person would on any screen: its grabber, or Cancel
    /// where the field sits in the top bar (the Duo's inner screen). Waits for one of them to be
    /// tappable, then for the field to let go of the keyboard.
    private func newTabCloseSheet(_ app: XCUIApplication) {
        let grabber = app.buttons["search.close"]
        let cancel = app.buttons["search.cancel"]
        // Cancel under a top bar can report no hit point to XCUITest although it takes a tap
        // (NewTabTests.closeSheet): its existence is the signal.
        let ready = NSPredicate { _, _ in (grabber.exists && grabber.isHittable) || cancel.exists }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: ready, object: nil)], timeout: 3), .completed)
        (grabber.exists && grabber.isHittable ? grabber : cancel).tap()
        let field = app.textFields["searchField"]
        let closed = NSPredicate { _, _ in !(field.exists && field.hasKeyboardFocus) }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: closed, object: nil)], timeout: 3), .completed)
    }

    /// Every screen that shows something (the Duo's inner screen when it is open), named by size.
    private func newTabShot(_ name: String) {
        attachEveryScreen("\(newTabTag)-\(name)")
    }
}

// MARK: - OtherDevices (was OtherDevicesCaptureTests)

/// Captures of "On Other Devices" (iCloud sync): the tabs menu with its section, a device's
/// submenu, and the switcher's More menu. The devices come from `-PlainFakeOtherDevices`. Not a
/// test of behavior: it skips unless `PLAIN_CAPTURE=1` reaches the runner.
extension CaptureTests {
    private func prepareOtherDevices() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = false
        server = try startTestServer()
    }

    func testCaptureOtherDevices() throws {
        try prepareOtherDevices()
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainFakeOtherDevices", "-PlainUITestNoMenuDrag"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].firstMatch.tap()
            XCTAssertTrue(field.waitFor(timeout: 2))
        }
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 15))
        pause(1)
        let tabs = app.tabsButton
        if app.hasPhoneBar() || tabs.isHittable {
            app.openTabsMenu()
            pause(1.2)
            attachMainScreen("otherdevices-tabsmenu")
            let pad = app.buttons["otherDevice.0"]
            if pad.waitFor(timeout: 3) {
                pad.tap()
                pause(1.2)
                attachMainScreen("otherdevices-device")
            }
            app.tapOutsideOverlay()
            pause(1)
        }
        // The switcher's More menu.
        for _ in 0..<2 where !app.scrollViews["tabGallery"].exists {
            if app.hasPhoneBar(timeout: 0) || (tabs.exists && tabs.isHittable) { app.openSwitcher() }
            _ = app.scrollViews["tabGallery"].waitFor(timeout: 3)
        }
        let more = app.buttons["galleryMenu"].firstMatch
        if more.waitFor(timeout: 3) {
            more.tap()
            pause(1.2)
            attachMainScreen("otherdevices-switchermore")
            app.tapOutsideOverlay()
        }
    }
}

// MARK: - PrivateBar (was PrivateBarCaptureTests)

/// Screenshots of the phone bar in a private tab for design review (design review 2026-12-01):
/// the pill's Reload on Night, "Private" with a short, a long and a not-secure host, the same
/// beside the Page Appearance glyph in dark Plain, and Forward beside Back. A regular page
/// first, for comparison. Not a test of behavior: it skips unless `PLAIN_CAPTURE=1` reaches the
/// runner; the matrix rows give the screen, the orientation and the system appearance.
extension CaptureTests {
    private static let apple = "https://developer.apple.com/design/human-interface-guidelines/tab-bars"
    private static let mozilla = "https://developer.mozilla.org/en-US/docs/Web/HTML"

    func testCapturePrivateBar() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainOpen", Self.apple]
        app.launch()
        if environment["PLAIN_MATRIX_ORIENTATION"] == "landscape" { XCUIDevice.shared.orientation = .landscapeLeft }
        XCTAssertTrue(app.buttons["addressPill"].waitFor(timeout: 15))
        pause(5)
        attachMainScreen("pv-1-regular")

        // Private: a short host, a long one, a page that is not secure with a long host.
        let more = app.buttons["more"].firstMatch
        app.pickInTabsMenu("menu.newPrivateTab")
        privateBarType(app, Self.apple)
        pause(5)
        attachMainScreen("pv-2-private")
        privateBarGo(app, Self.mozilla)
        pause(5)
        attachMainScreen("pv-3-private-long")
        privateBarGo(app, "http://www.a-rather-long-host-name-for-plain.127.0.0.1.nip.io:\(server.port)/a")
        _ = app.webViews.staticTexts["Page A"].waitFor(timeout: 10)
        pause(1.5)
        attachMainScreen("pv-4-private-not-secure")

        // Forward beside Back: a local page, its link, then Back.
        privateBarGo(app, "http://" + server.address("/a"))
        let link = app.webViews.links["Go to B"]
        if link.waitFor(timeout: 10) {
            link.tap()
            _ = app.webViews.staticTexts["Page B"].waitFor(timeout: 10)
            pause(1)
            app.buttons["back"].firstMatch.tap()
            pause(2)
            attachMainScreen("pv-5-private-forward")
        }

        // Dark Plain and dark pages: the moon at the pill's leading end, Reload at its trailing
        // one, "Private" between: the narrowest pill.
        more.tap()
        let settings = app.buttons["menu.settings"]
        if settings.waitFor(timeout: 3) {
            settings.tap()
            let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("Appearance"))).firstMatch
            if row.waitFor(timeout: 3) {
                let enabled = NSPredicate(format: "isEnabled == true")
                _ = fastWait(for: [XCTNSPredicateExpectation(predicate: enabled, object: row)], timeout: 3)
                row.tap()
                if app.buttons[L("Dark")].waitFor(timeout: 2) { app.buttons[L("Dark")].tap() }
                pause(0.6)
                // On a short screen (a phone on its side) the row may be below the fold.
                let pageAppearance = app.buttons["settings.pageAppearance"]
                XCTAssertTrue(app.scroll(app.otherElements["settingsSheet"], until: pageAppearance), "Settings reaches Page Appearance")
                pageAppearance.tap()
                if app.buttons[L("Dark")].waitFor(timeout: 2) { app.buttons[L("Dark")].tap() }
                pause(0.6)
            }
            app.buttons[L("Done")].tap()
        }
        privateBarGo(app, Self.apple)
        pause(5)
        attachMainScreen("pv-6-private-dark")
        privateBarGo(app, Self.mozilla)
        pause(5)
        attachMainScreen("pv-7-private-dark-long")
    }

    /// Types into the open field.
    private func privateBarType(_ app: XCUIApplication, _ address: String) {
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        pause(0.8)
        field.typeText(address + "\n")
    }

    /// A new address in the tab on screen.
    private func privateBarGo(_ app: XCUIApplication, _ address: String) {
        let field = app.textFields["searchField"]
        for _ in 0..<3 where !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            _ = field.waitFor(timeout: 2)
            pause(0.6)
        }
        field.typeText(address + "\n")
    }
}

// MARK: - Strip (was StripCaptureTests)

/// The tab strip and the gallery over it on a wide screen (the Duo's inner screen, an iPad): long
/// titles on a strip narrower than its lane (tabs grow to show them), the tab plates' edges, the
/// "+N" counts at the edges of an overflowing strip, and the gallery's bar over a dense grid.
/// Also counts the strip's reloads over a few taps: requested and applied (a reload with nothing
/// new is skipped), from the strip's Debug value. Capture only: it skips unless
/// `PLAIN_CAPTURE=1`, and where there is no strip (a window narrower than a wide screen's).
extension CaptureTests {
    private func prepareStrip() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        executionTimeAllowance = 400
        server = try startTestServer()
    }

    private func stripLaunch(_ paths: [String]) -> XCUIApplication {
        let app = XCUIApplication.isolated()
        let pages = paths.map { "http://" + server.address($0) }.joined(separator: ",")
        app.launchArguments += ["-PlainInMemoryStore", "-PlainOpen", pages, "-PlainTabLayout", "above"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen(timeout: 10))
        return app
    }

    private func stripStrip(_ app: XCUIApplication) -> XCUIElement { app.otherElements["tabStrip"] }

    private func stripStripTabs(_ app: XCUIApplication) -> XCUIElementQuery {
        stripStrip(app).descendants(matching: .any).matching(identifier: "stripTab")
    }

    /// Waits until the strip lists `count` tabs (pages open one at a time).
    private func stripWaitForTabs(_ app: XCUIApplication, count: Int, timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while stripStripTabs(app).count < count, Date() < deadline { pause(0.5) }
    }

    private func stripNote(_ name: String, _ text: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        print("[strip-capture] \(name): \(text)")
    }

    func testCaptureStrip() throws {
        try prepareStrip()
        // Three long titles: the strip is narrower than its lane, its tabs as wide as the titles
        // need (up to the widest a tab may be).
        var app = stripLaunch((1...3).map { "/titled\($0)" })
        try XCTSkipUnless(stripStrip(app).waitFor(timeout: 8), "no tab strip in this window")
        stripWaitForTabs(app, count: 3, timeout: 20)
        pause(2)
        attachEveryScreen("strip-1-titles")

        // Reloads over three taps, each on another tab.
        let before = stripStrip(app).value as? String ?? ""
        for index in [1, 2, 0] {
            let tabs = stripStripTabs(app).allElementsBoundByIndex.sorted { $0.frame.minX < $1.frame.minX }
            guard tabs.count > index else { break }
            tabs[index].tap()
            pause(1.2)
        }
        let after = stripStrip(app).value as? String ?? ""
        stripNote("strip-reloads", "before taps: \(before); after three taps: \(after)")
        app.terminate()

        // Fourteen tabs: more than fit, "+N" at the trailing edge, then at both.
        app = stripLaunch((1...14).map { "/tab\($0)" })
        XCTAssertTrue(stripStrip(app).waitFor(timeout: 8))
        stripWaitForTabs(app, count: 14, timeout: 60)
        pause(2)
        attachEveryScreen("strip-2-overflow-start")
        stripStrip(app).swipeRight(velocity: 600)
        pause(2)
        attachEveryScreen("strip-3-overflow-middle")

        // The gallery over a dense grid: its bar on a paper ground.
        app.openSwitcher()
        XCTAssertTrue(app.scrollViews["tabGallery"].waitFor(timeout: 5))
        pause(2)
        attachEveryScreen("strip-4-gallery")
        app.terminate()
    }
}

// MARK: - StripOnBand (was StripOnBandTests)

/// Tabs on the bar (docs/research/tab-model-2026-11-30.md, section 1) on a wide screen (the Duo's
/// inner screen, an iPad; Tab Layout Above): stills of one, two, four and fourteen tabs, and the
/// moments a 30 fps recording is cut from (`simctl io recordVideo` alongside): a tab added with
/// the bar's "+", tabs closed by × in a row, and the collapse while reading. Each moment prints
/// `[sob] <step> <unix time>` so the recording's frames can be found. `PLAIN_CAPTURE=1` only;
/// `PLAIN_SOB_PRIVATE=1` opens the pages in private tabs.
/// `testStripPerf` (`PLAIN_PERF=1` only, for an A/B on one host): tab switches from the row.
extension CaptureTests {
    private func prepareStripOnBand() throws {
        continueAfterFailure = true
        executionTimeAllowance = 500
        server = try startTestServer()
    }

    private var stripOnBandEnvironment: [String: String] { ProcessInfo.processInfo.environment }

    private func stripOnBandLaunch(_ paths: [String]) throws -> XCUIApplication {
        // The orientation and the resizable window's arguments come from the matrix row
        // (`PLAIN_MATRIX_ORIENTATION`, `PLAIN_MATRIX_ARGS`, applied by the isolated app).
        let app = XCUIApplication.isolated()
        let pages = paths.map { "http://" + server.address($0) }.joined(separator: ",")
        let open = stripOnBandEnvironment["PLAIN_SOB_PRIVATE"] == "1" ? "-PlainOpenPrivate" : "-PlainOpen"
        app.launchArguments += ["-PlainIntroSeen", "YES", "-PlainInMemoryStore", open, pages, "-PlainTabLayout", "above"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen(timeout: 10))
        // The row is the top bar's: a phone's bar at the bottom has none, and no "+" either. Where
        // the bar is on top the row must show, with one tab too (D7 A).
        try XCTSkipUnless(app.chromeOnTop, "no top bar in this window, so no tab row")
        XCTAssertTrue(stripOnBandStrip(app).waitFor(timeout: 8), "the tab row shows under the top bar")
        return app
    }

    private func stripOnBandStrip(_ app: XCUIApplication) -> XCUIElement { app.otherElements["tabStrip"] }

    private func stripOnBandStripTabs(_ app: XCUIApplication) -> [XCUIElement] {
        stripOnBandStrip(app).descendants(matching: .any).matching(identifier: "stripTab").allElementsBoundByIndex
            .filter(\.exists).sorted { $0.frame.minX < $1.frame.minX }
    }

    private func stripOnBandWaitForTabs(_ app: XCUIApplication, count: Int, timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        // The query's count, not the elements: tabs load and retitle meanwhile, and an element
        // resolved by index can be gone by the time it is read.
        let query = stripOnBandStrip(app).descendants(matching: .any).matching(identifier: "stripTab")
        while query.count < count, Date() < deadline { pause(0.5) }
    }

    private func stripOnBandMark(_ step: String) {
        print("[sob] \(step) \(String(format: "%.2f", Date().timeIntervalSince1970))")
    }

    /// Taps the close button at the trailing end of the tab on screen.
    private func stripOnBandCloseFocused(_ app: XCUIApplication) {
        guard let tab = stripOnBandStripTabs(app).first(where: { ($0.value as? String) == L("Selected") }) else { return }
        tab.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(CGVector(dx: -20, dy: 0)).tap()
    }

    func testCaptureTabsOnBand() throws {
        try prepareStripOnBand()
        try XCTSkipUnless(stripOnBandEnvironment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        // One tab: the row shows with it (D7 A).
        var app = try stripOnBandLaunch(["/titled1"])
        pause(2)
        attachEveryScreen("sob-1-one-tab")
        // A tab added with the bar's "+": it grows in at its place, the other narrows.
        stripOnBandMark("add-start")
        app.buttons["newTab"].firstMatch.tap()
        let field = app.textFields["searchField"]
        if field.waitFor(timeout: 4) {
            field.typeText(server.address("/titled2") + "\n")
        }
        stripOnBandWaitForTabs(app, count: 2, timeout: 10)
        pause(2)
        stripOnBandMark("add-end")
        attachEveryScreen("sob-2-two-tabs")
        app.terminate()

        // Four tabs, then × three times in a row on the tab on screen: the widths hold, the next
        // tab slides under the finger, then the row shares out again.
        app = try stripOnBandLaunch(["/titled1", "/titled2", "/titled3", "/a"])
        stripOnBandWaitForTabs(app, count: 4, timeout: 30)
        let tabs = stripOnBandStripTabs(app)
        if tabs.count == 4 { tabs[0].tap() }
        pause(2)
        attachEveryScreen("sob-3-four-tabs")
        stripOnBandMark("close-start")
        for _ in 0..<2 {
            stripOnBandCloseFocused(app)
            pause(0.6)
        }
        pause(2.5)
        stripOnBandMark("close-end")
        attachEveryScreen("sob-4-after-closes")
        app.terminate()

        // Fourteen tabs: the narrowest, then the row scrolls with "+N" at its edges.
        app = try stripOnBandLaunch((1...14).map { "/tab\($0)" })
        // Only the tabs in view are elements: wait for a full row, then for the rest to load.
        stripOnBandWaitForTabs(app, count: 6, timeout: 30)
        pause(6)
        pause(2)
        attachEveryScreen("sob-5-overflow-start")
        stripOnBandStrip(app).swipeRight(velocity: 600)
        pause(2)
        attachEveryScreen("sob-6-overflow-middle")
        app.terminate()

        // The collapse while reading: down, up mid-page, back to the top.
        // A page with a colored top (a green sticky header), as the owner's report of the pill's ends.
        app = try stripOnBandLaunch(["/a", "/sticky-header"])
        XCTAssertTrue(app.webViews.staticTexts["Sticky Header Page"].waitFor(timeout: 20))
        pause(1.5)
        let page = app.webViews.firstMatch
        stripOnBandMark("collapse-start")
        let start = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
        start.press(forDuration: 0.05, thenDragTo: page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)),
                    withVelocity: .slow, thenHoldForDuration: 0.3)
        pause(1.2)
        attachEveryScreen("sob-7-collapsed")
        let up = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
        up.press(forDuration: 0.05, thenDragTo: page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)),
                 withVelocity: .slow, thenHoldForDuration: 0.3)
        pause(1.2)
        for _ in 0..<4 { page.swipeDown(velocity: .fast) }
        pause(1.5)
        stripOnBandMark("collapse-end")
        attachEveryScreen("sob-8-back-at-top")
        app.terminate()
    }

    /// Tab switches from the row (the `tab.select` signpost and hitches), the row's own work
    /// included: the plate fading from the tab left to the tab chosen.
    func testStripPerf() throws {
        try prepareStripOnBand()
        try XCTSkipUnless(stripOnBandEnvironment["PLAIN_PERF"] == "1", "perf runs on request only")
        let app = try stripOnBandLaunch((1...6).map { "/tab\($0)" })
        stripOnBandWaitForTabs(app, count: 6, timeout: 30)
        pause(2)
        let select = XCTOSSignpostMetric(
            subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.tabSelect)
        )
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        measure(metrics: [XCTHitchMetric(application: app), select], options: options) {
            for index in [1, 3, 0, 4, 2, 5] {
                let tabs = stripOnBandStripTabs(app)
                guard tabs.count > index else { continue }
                tabs[index].tap()
                pause(0.5)
            }
        }
    }
}
