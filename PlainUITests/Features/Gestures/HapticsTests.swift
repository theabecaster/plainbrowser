import XCTest

/// The haptics, end to end (docs/research/haptics.md §6.2): each gesture or action plays exactly
/// the kinds listed, once, with no double fire, read from the app's `-PlainHapticLog`. The
/// simulator has no Taptic Engine, so this checks what plays and when in order, not the feel; the
/// owner's Duo checklist covers that (docs/research/haptics-checklist.md).
@MainActor
final class HapticsTests: XCTestCase {
    private var server: TestServer!

    private func launch() throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil {
            server = try startTestServer()
        }
        let app = XCUIApplication.introSeen()
        app.launchArguments += [XCUIApplication.hapticLogArgument, "-PlainTranslateHintShown", "YES"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "plainHapticLog").firstMatch.waitFor(timeout: 5),
                      "the app shows no haptic log")
        return app
    }

    private func go(_ app: XCUIApplication, to path: String, heading: String) {
        app.go(to: server.address(path), heading: heading)
        // The bar at rest before a gesture starts on it.
        pause(0.6)
    }

    private func newTab(_ app: XCUIApplication) {
        app.openTabsMenu()
        let item = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'New Tab'")).firstMatch
        XCTAssertTrue(item.waitFor(timeout: 3))
        item.tap()
    }

    /// Two tabs, Page A then Page B (on screen).
    private func twoTabs(_ app: XCUIApplication) {
        go(app, to: "/a", heading: "Page A")
        newTab(app)
        go(app, to: "/b", heading: "Page B")
    }

    /// Drags from `start` by `offset`, at `speed` pt/s, holding `hold` seconds before lifting
    /// (0: a flick that lifts while moving).
    private func drag(from start: XCUICoordinate, by offset: CGVector, speed: CGFloat, hold: TimeInterval) {
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(offset), withVelocity: XCUIGestureVelocity(speed), thenHoldForDuration: hold)
    }

    private func pillPoint(_ app: XCUIApplication, x: CGFloat = 0.5) -> XCUICoordinate {
        let pill = app.buttons["addressPill"]
        XCTAssertTrue(pill.waitFor(timeout: 2))
        return pill.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.5))
    }

    // MARK: The search field's options

    /// Each option is felt once per tap, with its circle: a light tap on, a tick off.
    func testTheFieldsOptionsAreFeltOnceEachWay() throws {
        continueAfterFailure = false
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            XCUIApplication.hapticLogArgument, "-PlainInMemoryStore", "-PlainTestDictation", "-PlainTestDictationSilent", "-PlainTestSummaries",
        ]
        app.launch()
        for id in ["field.browse", "field.mic"] {
            let option = app.buttons[id].firstMatch
            XCTAssertTrue(option.waitFor(timeout: 15))
            pause(1)
            app.expectHaptics(["tap"]) { option.tap() }
            app.expectHaptics(["selection"]) { option.tap() }
        }
    }

    // MARK: Bar swipe

    /// A slow swipe arms once at half the width and lands silently; a flick that never armed
    /// ticks once as it commits.
    func testBarSwipeArmsOnceAndAFlickTicksOnce() throws {
        let app = try launch()
        twoTabs(app)
        let width = app.windowFrame.width
        app.expectHaptics(["threshold"]) {
            drag(from: pillPoint(app, x: 0.1), by: CGVector(dx: width * 0.7, dy: 0), speed: 400, hold: 0.3)
        }
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 5))
        app.buttons["addressPill"].firstMatch.waitForStableFrame()
        app.expectHaptics(["selection"]) {
            // Well short of half the width, lifted while moving: the projection carries it over.
            drag(from: pillPoint(app, x: 0.7), by: CGVector(dx: -min(140, width * 0.3), dy: 0), speed: 1200, hold: 0)
        }
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 5))
    }

    /// Past the last tab the New Tab card arms once, and the new tab opens silently.
    func testNewTabCardArmsOnceAndOpensSilently() throws {
        let app = try launch()
        go(app, to: "/a", heading: "Page A")
        let width = app.windowFrame.width
        app.expectHaptics(["threshold"]) {
            drag(from: pillPoint(app, x: 0.9), by: CGVector(dx: -width * 0.75, dy: 0), speed: 400, hold: 0.4)
        }
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5), "the new tab's search field")
    }

    // MARK: Swipe up into the gallery

    func testSwipeUpArmsOnceAndOpensTheGallerySilently() throws {
        let app = try launch()
        twoTabs(app)
        // A top bar has no swipe up (docs/state-rules.md, "A top bar has no swipe up": the Duo's
        // inner screen and iPad-size windows); Tabs is the way to the switcher there.
        let pill = app.buttons["addressPill"].firstMatch
        XCTAssertTrue(pill.waitFor(timeout: 2))
        try XCTSkipIf(pill.frame.midY < app.windowFrame.midY, "the bar is on top here, and up from a top bar opens no switcher (docs/state-rules.md)")
        let height = app.windowFrame.height
        app.expectHaptics(["threshold"]) {
            drag(from: pillPoint(app), by: CGVector(dx: 0, dy: -height * 0.3), speed: 400, hold: 0.4)
        }
        XCTAssertTrue(app.scrollViews["tabGallery"].waitFor(timeout: 3), "the gallery opened")
    }

    // MARK: Gallery cards

    /// A card lifted past its close line arms, and the release closes it with the soft close.
    func testCardPastTheLineArmsThenClosesSoftly() throws {
        let app = try launch()
        twoTabs(app)
        app.openSwitcher()
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitFor(timeout: 3))
        let card = gallery.descendants(matching: .any).matching(identifier: "tabCard")
            .matching(NSPredicate(format: "label BEGINSWITH 'Plain Test B'")).firstMatch
        XCTAssertTrue(card.waitFor(timeout: 2))
        card.waitForStableFrame()
        let lift = card.frame.height * 0.7
        app.expectHaptics(["threshold", "close"]) {
            drag(from: card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)), by: CGVector(dx: 0, dy: -lift), speed: 400, hold: 0.4)
        }
        let one = NSPredicate(format: "value == '1 tab'")
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: one, object: gallery)], timeout: 4), .completed)
    }

    /// A short held drag that never reaches the line plays nothing, and the card stays.
    func testShortCardDragIsSilent() throws {
        let app = try launch()
        twoTabs(app)
        app.openSwitcher()
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitFor(timeout: 3))
        let card = gallery.descendants(matching: .any).matching(identifier: "tabCard").firstMatch
        XCTAssertTrue(card.waitFor(timeout: 2))
        card.waitForStableFrame()
        app.expectHaptics([]) {
            drag(from: card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)), by: CGVector(dx: 0, dy: -60), speed: 300, hold: 0.4)
        }
    }

    /// Reopen from the gallery's toast plays a light tap as the card comes back.
    func testGalleryReopenTaps() throws {
        let app = try launch()
        twoTabs(app)
        app.openSwitcher()
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitFor(timeout: 3))
        let card = gallery.descendants(matching: .any).matching(identifier: "tabCard")
            .matching(NSPredicate(format: "label BEGINSWITH 'Plain Test B'")).firstMatch
        XCTAssertTrue(card.waitFor(timeout: 2))
        card.waitForStableFrame()
        // The flick's own haptic is testCardPastTheLineArmsThenClosesSoftly's.
        card.swipeUp(velocity: .fast)
        let reopen = app.buttons["reopenTab"]
        XCTAssertTrue(reopen.waitFor(timeout: 2))
        reopen.waitForStableFrame()
        app.expectHaptics(["tap"]) { reopen.tap() }
        let two = NSPredicate(format: "value == '2 tabs'")
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: two, object: gallery)], timeout: 4), .completed)
    }

    /// Close All: the dialog is silent, the destructive choice plays one soft close for the batch.
    func testGalleryCloseAllClosesOnceAfterItsDialog() throws {
        let app = try launch()
        twoTabs(app)
        app.openSwitcher()
        XCTAssertTrue(app.scrollViews["tabGallery"].waitFor(timeout: 3))
        app.buttons["galleryMenu"].waitForStableFrame()
        app.buttons["galleryMenu"].tap()
        let closeAll = app.buttons["gallery.closeAll"]
        XCTAssertTrue(closeAll.waitFor(timeout: 3))
        let confirm = app.buttons["Close All 2 Tabs"]
        app.expectHaptics([]) {
            closeAll.tap()
            XCTAssertTrue(confirm.waitFor(timeout: 3))
        }
        app.expectHaptics(["close"]) { confirm.tap() }
    }

    /// Reopen on the bar's toast, after Close Tab from the tabs menu: a light tap.
    func testBarToastReopenTaps() throws {
        let app = try launch()
        twoTabs(app)
        app.openTabsMenu()
        let close = app.buttons["menu.closeTab"]
        XCTAssertTrue(close.waitFor(timeout: 3))
        close.tap()
        let reopen = app.buttons["toastButton"]
        XCTAssertTrue(reopen.waitFor(timeout: 3), "the Reopen toast")
        app.expectHaptics(["tap"]) { reopen.tap() }
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 5), "Page B came back")
    }

    // MARK: Page sheet

    /// Site Settings > Desktop Site: a tick, then the reload.
    func testSiteToggleTicks() throws {
        let app = try launch()
        go(app, to: "/a", heading: "Page A")
        app.buttons["more"].tap()
        let site = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Site Settings'")).firstMatch
        XCTAssertTrue(site.waitFor(timeout: 3))
        site.tap()
        let desktop = app.buttons["menu.desktopSite"]
        XCTAssertTrue(desktop.waitFor(timeout: 2))
        app.expectHaptics(["selection"]) { desktop.tap() }
    }

    /// A refused page plays nothing when it fails (the page says so); Reload that fails again
    /// plays the warning once.
    func testTryAgainThatFailsAgainWarns() throws {
        let app = try launch()
        let closed = try TestServer()
        try closed.start()
        let port = closed.port
        closed.stop()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        app.expectHaptics([], settle: 1.5) {
            field.typeText("http://127.0.0.1:\(port)/nothing\n")
            XCTAssertTrue(app.staticTexts["The site refused the connection."].waitFor(timeout: 5))
        }
        let tryAgain = app.buttons["pageState.button"]
        XCTAssertTrue(tryAgain.exists)
        app.expectHaptics(["failed"]) { tryAgain.tap() }
        XCTAssertTrue(app.staticTexts["The site refused the connection."].waitFor(timeout: 5))
    }

    /// A tick per zoom step, a light tap at 100% (the detent). Zoom is the first row of the page
    /// sheet's Site Settings, which stays open between steps.
    func testZoomTicksPerStepAndTapsAtActualSize() throws {
        let app = try launch()
        go(app, to: "/a", heading: "Page A")
        app.openSiteSettings()
        let zoomIn = app.buttons["menu.zoomIn"]
        XCTAssertTrue(zoomIn.waitFor(timeout: 3))
        app.expectHaptics(["selection", "selection", "tap"]) {
            zoomIn.tap()
            app.buttons["menu.zoomIn"].tap()
            app.buttons["menu.zoomReset"].tap()
        }
        app.expectHaptics(["selection", "tap"]) {
            app.buttons["menu.zoomOut"].tap()
            app.buttons["menu.zoomIn"].tap()
        }
    }

    func testCopyLinkSucceedsOnce() throws {
        let app = try launch()
        go(app, to: "/a", heading: "Page A")
        app.buttons["more"].tap()
        let copy = app.buttons["menu.copyLink"]
        XCTAssertTrue(copy.waitFor(timeout: 3))
        app.expectHaptics(["success"]) { copy.tap() }
    }

    // MARK: Refusals and outcomes

    /// Return in an empty field bumps once (the rate limit itself is HapticTests').
    func testReturnInAnEmptyFieldBumps() throws {
        let app = try launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        app.expectHaptics(["nothingThere"]) { field.typeText("\n") }
    }

    /// A small download is done before its start's tap is due: one success, with its toast.
    func testSmallDownloadSucceedsOnceWithItsToast() throws {
        let app = try launch()
        go(app, to: "/files", heading: "Files")
        let link = app.webViews.links["Download notes"]
        XCTAssertTrue(link.waitFor(timeout: 5))
        app.expectHaptics(["success"]) { link.tap() }
        XCTAssertTrue(app.buttons["toastButton"].waitFor(timeout: 3), "the downloaded toast")
    }

    /// Scrolling a page, with the chrome collapsing and coming back, plays nothing.
    func testScrollingIsSilent() throws {
        let app = try launch()
        go(app, to: "/article", heading: "The Quiet Page")
        let page = app.webViews.firstMatch
        app.expectHaptics([], settle: 1.5) {
            page.swipeUp(velocity: .fast)
            page.swipeUp(velocity: .slow)
            // Back a little, never to the top (a pull there is pull to refresh).
            drag(from: page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)), by: CGVector(dx: 0, dy: 120), speed: 600, hold: 0)
        }
    }
}
