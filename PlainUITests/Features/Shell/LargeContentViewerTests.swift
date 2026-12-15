import XCTest

/// The large content viewer on the chrome's glyphs at the accessibility text sizes
/// (docs/decisions.md, "Large Content Viewer"). A hold shows the glyph and its name large; lifting
/// on the glyph acts as a tap, as on iOS's own bars. On Back, Tabs and Reload the hold still opens
/// their menus, and nothing acts by mistake. The unit tests check every glyph's title and image.
/// XCUITest cannot read the screen during a hold, so the viewer itself is not asserted here: the
/// proof run captures it from outside (docs/decisions.md, "Large Content Viewer").
@MainActor
final class LargeContentViewerTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ arguments: [String] = []) throws -> XCUIApplication {
        continueAfterFailure = false
        server = try startTestServer()
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] + arguments
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
        return app
    }

    /// Where the hold starts, for the screen captures the proof run takes beside the test.
    private func mark(_ name: String) {
        print("LCV MARK \(name) \(Date().timeIntervalSince1970)")
    }

    private func dismissMenu(_ app: XCUIApplication) {
        app.tapInWindow(CGVector(dx: 0.5, dy: 0.15))
        pause(0.8)
    }

    func testTheBarShowsItsGlyphsLargeAndItsMenusStillOpen() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        app.webViews.links["Go to B"].tap()
        app.waitForPage("Page B")
        pause(1)

        // More without a menu: lifting on it after the hold opens it, as a tap would. On the phone
        // bar More's hold is the tabs menu (below), so there a tap opens it.
        let phoneBar = app.hasPhoneBar()
        let more = app.buttons["more"].firstMatch
        XCTAssertTrue(more.waitFor(timeout: 3))
        if phoneBar {
            more.tap()
        } else {
            mark("more")
            more.press(forDuration: 2.0)
        }
        let share = app.buttons["menu.share"]
        XCTAssertTrue(share.waitFor(timeout: 3), "More opens")
        // The sheet settles first: a tap above it while it still rises lands on its header (the
        // address, which opens the field) on the smallest phones at this text size.
        XCTAssertTrue(share.waitForStableFrame(), "the page sheet settled")
        attachMainScreen("more-after-hold")
        dismissMenu(app)

        // Messages: dragging off after the hold lets go without acting.
        let messages = app.buttons["bar.messages"].firstMatch
        if messages.exists {
            mark("messages")
            let start = messages.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let away = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
            start.press(forDuration: 2.0, thenDragTo: away, withVelocity: .slow, thenHoldForDuration: 0.3)
            pause(1)
            XCTAssertTrue(app.webViews.staticTexts["Page B"].exists, "dragging off Messages does nothing")
            XCTAssertTrue(app.buttons["back"].firstMatch.isHittable, "nothing covers the page")
        }

        // Reload: the hold opens its menu. On Page B: with Forward in the bar too the pill has no
        // room for Reload at this size, and on the smallest phones it has none even here.
        let reload = app.buttons["pill.reload"].firstMatch
        if reload.waitFor(timeout: 3) {
            mark("reload")
            reload.press(forDuration: 2.5)
            let noCache = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Reload Without Cache'")).firstMatch
            XCTAssertTrue(noCache.waitFor(timeout: 3), "Reload's menu opens")
            attachMainScreen("reload-menu")
            dismissMenu(app)
            XCTAssertTrue(app.webViews.staticTexts["Page B"].exists, "still on Page B")
        }

        // Back: the hold opens its history menu and does not go back by itself.
        let back = app.buttons["back"].firstMatch
        mark("back")
        back.press(forDuration: 2.5)
        let pageA = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Plain Test A'")).firstMatch
        XCTAssertTrue(pageA.waitFor(timeout: 3), "Back's history menu opens")
        attachMainScreen("back-menu")
        XCTAssertTrue(app.webViews.staticTexts["Page B"].exists, "the hold did not go back")
        pageA.tap()
        app.waitForPage("Page A")

        // Tabs: the hold opens its menu.
        mark("tabs")
        app.openTabsMenu(holdFor: 2.5)
        let newPrivate = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'New Private Tab'")).firstMatch
        XCTAssertTrue(newPrivate.waitFor(timeout: 3), "the tabs menu opens")
        attachMainScreen("tabs-menu")
        dismissMenu(app)

        mark("end")
    }

    /// The viewer on the bar's buttons that have no menu, each with its own interaction: Back in a
    /// tab opened from a link (it goes back to its opener and has no history list) and Messages.
    /// XCUITest cannot read the screen during a hold, so the proof run captures it from outside at
    /// each mark. Sliding off after the hold acts on nothing.
    func testCaptureTheViewerOnBackWithoutHistoryAndMessages() throws {
        let app = try launch()
        app.submit(server.address("/opener"))
        app.waitForPage("Opener Page")
        app.webViews.links["Open B in a new tab"].tap()
        app.waitForPage("Page B")
        pause(1)
        let away = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))

        let back = app.buttons["back"].firstMatch
        XCTAssertTrue(back.waitFor(timeout: 3) && back.isEnabled, "Back goes to the opener")
        mark("back-no-history")
        back.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 2.0, thenDragTo: away, withVelocity: .slow, thenHoldForDuration: 0.3)
        pause(1)
        XCTAssertTrue(app.webViews.staticTexts["Page B"].exists, "sliding off Back did not go back")

        let messages = app.buttons["bar.messages"].firstMatch
        XCTAssertTrue(messages.waitFor(timeout: 3))
        mark("messages")
        messages.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 2.0, thenDragTo: away, withVelocity: .slow, thenHoldForDuration: 0.3)
        pause(1)
        XCTAssertTrue(app.webViews.staticTexts["Page B"].exists, "sliding off Messages does nothing")
        mark("end")
    }

    /// A hold of an ordinary length (a second) on a bar button with a menu opens the menu at the
    /// largest text size, as at every other size: the viewer never takes it (fix-page-sheet-landscape,
    /// 2026-12-11; another lane found the tabs menu out of reach by touch there). Back's history
    /// menu and Tabs' menu, on the bars that show them.
    func testAOneSecondHoldOpensTheBarButtonsMenus() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        app.webViews.links["Go to B"].tap()
        app.waitForPage("Page B")
        pause(1)

        let back = app.buttons["back"].firstMatch
        XCTAssertTrue(back.waitFor(timeout: 3))
        mark("back-1s")
        back.press(forDuration: 1.0)
        let pageA = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Plain Test A'")).firstMatch
        XCTAssertTrue(pageA.waitFor(timeout: 3), "a second's hold opens Back's history menu")
        dismissMenu(app)
        XCTAssertTrue(app.webViews.staticTexts["Page B"].exists, "the hold did not go back")

        // The tabs menu's owner: Tabs, or More on the phone bar (its hold is the tabs menu there).
        let tabs = app.hasPhoneBar() ? app.buttons["more"].firstMatch : app.tabsButton
        XCTAssertTrue(tabs.waitFor(timeout: 3), "the tabs menu's button is on the bar")
        mark("tabs-1s")
        tabs.press(forDuration: 1.0)
        let newPrivate = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'New Private Tab'")).firstMatch
        XCTAssertTrue(newPrivate.waitFor(timeout: 3), "a second's hold opens the tabs menu")
        dismissMenu(app)
        mark("end-1s")
    }

    /// A card's close button has no viewer of its own: a hold there is the card's, whose menu
    /// names Close Tab at the text size (docs/decisions.md, "Large Content Viewer"). The hold opens
    /// that menu and closes nothing.
    func testAHoldOnACardsCloseOpensTheCardsMenu() throws {
        // The card's menu without the drag lift under it, which XCUITest waits 60 s on at each
        // step (`TestIsolation.disablesMenuDrag`, as CardsArchiveTests).
        let app = try launch(["-PlainUITestNoMenuDrag"])
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        app.openSwitcher()
        let gallery = app.scrollViews["tabGallery"]
        let card = gallery.descendants(matching: .any).matching(identifier: "tabCard").firstMatch
        XCTAssertTrue(card.waitFor(timeout: 3))
        pause(1.2)
        // The close button: the card's top trailing 44 pt (`TabCardView`).
        let close = card.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: card.frame.width - 22, dy: 22))
        mark("card-close")
        close.press(forDuration: 2.5)
        let closeItem = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Close Tab'")).firstMatch
        XCTAssertTrue(closeItem.waitFor(timeout: 3), "the card's menu opens")
        attachMainScreen("card-menu")
        dismissMenu(app)
        XCTAssertTrue(card.waitFor(timeout: 3), "the hold closed nothing")
        mark("card-end")
    }
}
