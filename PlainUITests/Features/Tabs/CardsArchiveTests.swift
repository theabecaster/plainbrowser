import XCTest

/// The switcher's cards for tabs never shown since launch (F10 of
/// docs/research/tab-model-2026-11-30.md: the site on paper, never a dark slab) and the
/// "N tabs archived · Show" notice after an archive pass (D5). Pages come from the local
/// TestServer; relaunches use the test store.
@MainActor
final class CardsArchiveTests: XCTestCase {
    private var server: TestServer!
    /// Eight days: past every archive interval up to a week (the default is a day). The tabs' clock runs this far ahead.
    private static let weekAway = ["-PlainAwayOffset", "691200"]

    private func launch(_ arguments: [String]) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil {
            server = try TestServer()
            try server.start()
            addTeardownBlock { [server] in server?.stop() }
        }
        let app = XCUIApplication.isolated()
        app.launchArguments += arguments
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        return app
    }

    private func go(_ app: XCUIApplication, to path: String, heading: String) {
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].tap()
            XCTAssertTrue(field.waitFor(timeout: 2))
        }
        field.typeText(server.address(path) + "\n")
        XCTAssertTrue(app.webViews.staticTexts[heading].waitFor(timeout: 10), "page \"\(heading)\" did not show")
    }

    /// Picks `item` from the tabs button's menu (a long press).
    private func tabsMenu(_ app: XCUIApplication, pick item: String) {
        let tabs = app.buttons["tabs"]
        XCTAssertTrue(tabs.waitFor(timeout: 2))
        tabs.press(forDuration: 1.0)
        let inMenu = NSPredicate(
            format: "label BEGINSWITH %@ AND NOT (identifier IN %@)", item, ["tabStrip.newTab", "sideTabs.newTab"]
        )
        let action = app.buttons.matching(inMenu).firstMatch
        XCTAssertTrue(action.waitFor(timeout: 3), "\"\(item)\" is not in the tabs menu")
        action.tap()
    }

    /// Page A's "Go to B" link, opened in the background: a tab that is never shown.
    private func openBInBackground(_ app: XCUIApplication) {
        let link = app.webViews.links["Go to B"]
        XCTAssertTrue(link.waitFor(timeout: 5))
        let item = app.buttons["linkMenu.openInBackground"]
        // The synthesized long press misses now and then (IframeLinkMenuTests): one more try.
        for _ in 0..<2 {
            link.press(forDuration: 1.2)
            if item.waitFor(timeout: 6) { break }
        }
        XCTAssertTrue(item.exists, "the link menu offers Open in Background")
        item.tap()
        // Its page loads behind (the title the card shows).
        Thread.sleep(forTimeInterval: 2)
    }

    private func openGallery(_ app: XCUIApplication) -> XCUIElement {
        let tabs = app.buttons["tabs"]
        XCTAssertTrue(tabs.waitFor(timeout: 3))
        let gallery = app.scrollViews["tabGallery"]
        // On a wide screen the bar may rest collapsed into its band after a launch: the first tap
        // brings it back, the second reaches Tabs.
        for _ in 0..<2 {
            tabs.tap()
            if gallery.waitFor(timeout: 3) { break }
        }
        XCTAssertTrue(gallery.exists, "the switcher opened")
        return gallery
    }

    private func card(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "tabCard")
            .matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
    }

    /// The mean brightness (0...1) of `element`'s picture on screen (below its title row), and
    /// the spread between its darkest and brightest samples: drawn words on paper spread wide,
    /// blank paper or a slab does not.
    /// The screen the app shows on: the largest one. On the Duo unfolded, `XCUIScreen.main` is
    /// the outer screen, dark while the inner one shows the app, so a shot of it reads black.
    private var appScreen: XCUIScreen {
        XCUIScreen.screens.max { a, b in
            let x = a.screenshot().image.size, y = b.screenshot().image.size
            return x.width * x.height < y.width * y.height
        } ?? XCUIScreen.main
    }

    private func brightness(of element: XCUIElement, in app: XCUIApplication) -> (mean: CGFloat, spread: CGFloat) {
        // The element's own picture: upright and from the screen it is on, wherever that is (the
        // Duo's inner screen is a second display, held sideways in landscape).
        let image = element.screenshot().image
        guard let cg = image.cgImage else { return (0, 0) }
        let scale = CGFloat(cg.width) / image.size.width
        // Only the part of the card on screen: in a phone's cascade the later card runs off the
        // trailing edge, and the picture's part past it is not the card.
        let card = element.frame
        let shown = card.intersection(app.windows.firstMatch.frame)
        guard !shown.isNull, card.width > 0, card.height > 0 else { return (0, 0) }
        let fit = CGSize(width: image.size.width / card.width, height: image.size.height / card.height)
        let frame = CGRect(
            x: (shown.minX - card.minX) * fit.width, y: (shown.minY - card.minY) * fit.height,
            width: shown.width * fit.width, height: shown.height * fit.height
        )
        // The picture under the title row, clear of the card's edges.
        let lower = CGRect(x: frame.minX, y: frame.minY + frame.height * 0.12, width: frame.width * 0.8, height: frame.height * 0.6)
        let pixels = CGRect(x: lower.minX * scale, y: lower.minY * scale, width: lower.width * scale, height: lower.height * scale)
        guard pixels.width >= 1, pixels.height >= 1, let crop = cg.cropping(to: pixels.integral) else { return (0, 0) }
        let side = 64
        var rgba = [UInt8](repeating: 0, count: side * side * 4)
        let context = CGContext(
            data: &rgba, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        context?.draw(crop, in: CGRect(x: 0, y: 0, width: side, height: side))
        var sum = 0, darkest = 765, brightest = 0
        for i in stride(from: 0, to: rgba.count, by: 4) {
            let value = Int(rgba[i]) + Int(rgba[i + 1]) + Int(rgba[i + 2])
            sum += value
            darkest = min(darkest, value)
            brightest = max(brightest, value)
        }
        return (CGFloat(sum) / CGFloat(side * side * 765), CGFloat(brightest - darkest) / 765)
    }

    private func keep(_ name: String) {
        let attachment = XCTAttachment(screenshot: appScreen.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// A tab never shown since launch draws its site on paper in the light appearance, where the
    /// switcher used to show a dark slab: its card is bright, and names the page.
    func testRelaunchedTabsNeverShownDrawTheirSiteOnPaper() throws {
        // The link's menu without WebKit's drag lift under it, which XCUITest waits 60 s on at
        // each step (`TestIsolation.disablesMenuDrag`, as PrivateModeTests): two such waits ran
        // the test past its 2 minutes. It drags nothing.
        var app = try launch(["-PlainTestStore", "-PlainResetStore", "-PlainUITestNoMenuDrag"])
        go(app, to: "/a", heading: "Page A")
        openBInBackground(app)
        XCUIApplication.leaveForAnotherApp()
        Thread.sleep(forTimeInterval: 2)
        app.terminate()

        app = try launch(["-PlainTestStore"])
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 10))
        _ = openGallery(app)
        let unseen = card(app, "Plain Test B")
        XCTAssertTrue(unseen.waitFor(timeout: 3), "the background tab came back as a card with its title")
        // Pictures decode off the main thread: give the card a moment to settle.
        Thread.sleep(forTimeInterval: 1)
        keep("relaunch-unseen-card")
        let picture = brightness(of: unseen, in: app)
        XCTAssertGreaterThan(picture.mean, 0.6, "the never-shown tab's card is paper in the light appearance, not a dark slab: \(picture)")
        XCTAssertGreaterThan(picture.spread, 0.3, "the paper carries the site's icon and words, not blank: \(picture)")
    }

    /// An archive pass at launch moves the idle tabs and the switcher says so once: "2 tabs
    /// archived · Show". Show opens Archived Tabs; the next open of the switcher says nothing.
    func testArchivePassSaysSoOnceAndShowOpensArchivedTabs() throws {
        var app = try launch(["-PlainTestStore", "-PlainResetStore"])
        go(app, to: "/a", heading: "Page A")
        tabsMenu(app, pick: "New Tab")
        go(app, to: "/b", heading: "Page B")
        tabsMenu(app, pick: "New Tab")
        go(app, to: "/c", heading: "Page C")
        XCUIApplication.leaveForAnotherApp()
        Thread.sleep(forTimeInterval: 2)
        app.terminate()

        // A week later: a fresh search over Page C, and A and B archived.
        app = try launch(["-PlainTestStore"] + Self.weekAway)
        // The search closes by its grabber or Cancel, as EmptyTabCardTests' `closeSheet`. On the
        // top bar (the Duo's inner screen, an iPad) the open field covers Tabs, its card doesn't
        // close on a swipe down, and the simulator's typed Escape never reaches a focused field.
        let grabber = app.buttons["search.close"], cancel = app.buttons["search.cancel"]
        let ready = NSPredicate { _, _ in (grabber.exists && grabber.isHittable) || cancel.exists }
        if fastWait(for: [XCTNSPredicateExpectation(predicate: ready, object: nil)], timeout: 3) == .completed {
            (grabber.exists && grabber.isHittable ? grabber : cancel).tap()
        }
        let field = app.textFields["searchField"]
        XCTAssertTrue(fastWait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in !(field.exists && field.hasKeyboardFocus) }, object: nil)], timeout: 3) == .completed,
                      "the fresh search closed")
        XCTAssertTrue(app.webViews.staticTexts["Page C"].waitFor(timeout: 10))
        // The pass runs once the settings are in.
        Thread.sleep(forTimeInterval: 2)
        _ = openGallery(app)
        let notice = app.otherElements["archiveNotice"]
        XCTAssertTrue(notice.waitFor(timeout: 3), "the switcher says the pass archived tabs")
        XCTAssertTrue(app.staticTexts["2 tabs archived"].exists, "it counts the two idle tabs")
        keep("archive-notice")
        let show = app.buttons["archiveNotice.show"]
        XCTAssertTrue(show.isHittable)
        show.tap()
        let sheet = app.otherElements["archiveSheet"]
        XCTAssertTrue(sheet.waitFor(timeout: 4), "Show opens Archived Tabs")
        // The sheet shows before its rows: they load from the database in the view's task.
        let rows = sheet.buttons.matching(identifier: "archiveRow")
        let two = XCTNSPredicateExpectation(predicate: NSPredicate(format: "count == 2"), object: rows)
        XCTAssertEqual(fastWait(for: [two], timeout: 4), .completed, "two archived rows, found \(rows.count)")
        keep("archive-from-notice")
        sheet.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 4))

        // Leave the switcher and open it again: said once.
        let galleryDone = app.buttons["galleryDone"]
        if galleryDone.waitFor(timeout: 2) { galleryDone.tap() }
        XCTAssertTrue(app.scrollViews["tabGallery"].waitForNonExistence(timeout: 4))
        _ = openGallery(app)
        Thread.sleep(forTimeInterval: 1)
        keep("archive-second-open")
        // A faded view can stay in the accessibility tree: what counts is that none shows.
        let text = app.staticTexts["archiveNotice.text"]
        XCTAssertFalse(text.exists && text.isHittable, "the notice shows once per pass")
    }

    /// Captures for the design review (PLAIN_CAPTURE=1; PLAIN_CAPTURE_TAG names the appearance):
    /// a never-shown regular card beside a page's, and a never-shown private one.
    func testCaptureNeverShownCards() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let tag = ProcessInfo.processInfo.environment["PLAIN_CAPTURE_TAG"] ?? "light"
        let app = try launch(["-PlainInMemoryStore"])
        go(app, to: "/a", heading: "Page A")
        openBInBackground(app)
        _ = openGallery(app)
        Thread.sleep(forTimeInterval: 1.5)
        keep("cards-\(tag)-regular")
    }

    func testCaptureNeverShownPrivateCards() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let tag = ProcessInfo.processInfo.environment["PLAIN_CAPTURE_TAG"] ?? "light"
        let app = try launch(["-PlainInMemoryStore"])
        go(app, to: "/b", heading: "Page B")
        tabsMenu(app, pick: "New Private Tab")
        go(app, to: "/a", heading: "Page A")
        openBInBackground(app)
        _ = openGallery(app)
        Thread.sleep(forTimeInterval: 1.5)
        keep("cards-\(tag)-private")
    }
}
