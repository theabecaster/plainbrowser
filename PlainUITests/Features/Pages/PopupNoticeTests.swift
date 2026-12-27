import XCTest

/// Pop-ups a page opens without a tap (docs/state-rules.md, "Toasts" and §4): one quiet notice,
/// "Pop-up blocked · Open", whose Open opens the pop-up as the page's child tab; Site Settings'
/// Pop-ups lets the site open them by itself, remembered. The engine side is in WebEngineTests
/// (PopupTests).
@MainActor
final class PopupNoticeTests: XCTestCase {
    private var server: TestServer!

    private func launch() throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil {
            server = try startTestServer()
        }
        let app = XCUIApplication.isolated()
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
        return app
    }

    private func openSiteSettings(_ app: XCUIApplication) {
        let more = app.buttons["more"]
        XCTAssertTrue(more.waitFor(timeout: 2))
        more.tap()
        XCTAssertTrue(app.buttons["menu.settings"].waitFor(timeout: 3))
        let site = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("Site Settings"))).firstMatch
        XCTAssertTrue(site.waitFor(timeout: 2))
        site.tap()
    }

    /// Scrolls Site Settings to `row`: at the largest text sizes its last rows are below the
    /// menu's fold, as the system draws it.
    private func reveal(_ row: XCUIElement, in app: XCUIApplication) -> Bool {
        for _ in 0..<4 {
            if row.waitFor(timeout: 1), row.isHittable { return true }
            // Any row of the menu on screen carries the scroll.
            let rows = ["menu.desktopSite", "menu.blocking", "menu.cookieBanners", "menu.zoomReset"].map { app.buttons[$0] }
            guard let handle = rows.first(where: { $0.exists && $0.isHittable }) else { return false }
            handle.swipeUp()
        }
        return row.exists && row.isHittable
    }

    /// The notice arrives once the page tried, never moves the page, and goes by itself; Open
    /// opens the pop-up as a tab whose Back returns to the page.
    func testAPopupHeldBackSaysSoAndOpenOpensIt() throws {
        let app = try launch()
        app.go(to: server.address("/popper"), heading: "Popper Page")
        let open = app.buttons["toastButton"]
        XCTAssertTrue(open.waitFor(timeout: 5), "the notice arrives")
        XCTAssertEqual(open.label, "Open")
        XCTAssertTrue(app.staticTexts["Pop-up blocked"].exists)
        XCTAssertFalse(app.webViews.staticTexts["Popped Page"].exists, "nothing opened by itself")
        // The toast fades in over a few frames; the shot is of it at rest
        pause(0.5)
        attachEveryScreen("p1-notice")

        open.tap()
        app.waitForPage("Popped Page")
        XCTAssertTrue(app.webViews.staticTexts["Has its opener"].waitFor(timeout: 3), "the page keeps its opener")
        attachEveryScreen("p2-opened")
        app.buttons["back"].tap()
        app.waitForPage("Popper Page")
    }

    /// Untouched, the notice leaves after a toast's time and does not come back on that page load.
    func testTheNoticeLeavesByItselfAndStaysGone() throws {
        let app = try launch()
        app.go(to: server.address("/popper"), heading: "Popper Page")
        let open = app.buttons["toastButton"]
        XCTAssertTrue(open.waitFor(timeout: 5))
        XCTAssertTrue(open.waitForAbsence(timeout: 7), "gone after a toast's time")
        XCTAssertFalse(open.waitFor(timeout: 2), "not again on this page load")
    }

    /// Site Settings shows Pop-ups once the page tried; allowing it lets the site open its pop-up
    /// by itself from the next page load, and the row reads Allowed, checked.
    func testSiteSettingsAllowsPopupsForTheSite() throws {
        let app = try launch()
        app.go(to: server.address("/popper"), heading: "Popper Page")
        XCTAssertTrue(app.buttons["toastButton"].waitFor(timeout: 5))

        openSiteSettings(app)
        let popups = app.buttons["menu.popups"]
        XCTAssertTrue(reveal(popups, in: app), "the site tried: Pop-ups is in Site Settings")
        XCTAssertTrue(popups.label.hasPrefix("Pop-ups"), popups.label)
        XCTAssertFalse(popups.isSelected, "blocked")
        attachEveryScreen("p3-site-settings")
        popups.tap()
        // The menu closes; nothing on screen marks the end
        pause(0.8)

        app.go(to: server.address("/popper"), heading: "Popper Page")
        app.waitForPage("Popped Page", timeout: 6)
        XCTAssertFalse(app.buttons["toastButton"].exists, "an allowed site's pop-up says nothing")
        app.buttons["back"].tap()
        app.waitForPage("Popper Page")

        openSiteSettings(app)
        XCTAssertTrue(reveal(app.buttons["menu.popups"], in: app))
        XCTAssertTrue(app.buttons["menu.popups"].isSelected, "allowed, remembered for the site")
        attachEveryScreen("p4-allowed")
        app.tapOutsideOverlay()
    }

    /// A site that never tried has no Pop-ups row.
    func testASiteThatNeverTriedHasNoPopupsRow() throws {
        let app = try launch()
        app.go(to: server.address("/a"), heading: "Page A")
        openSiteSettings(app)
        XCTAssertTrue(app.buttons["menu.blocking"].waitFor(timeout: 2))
        XCTAssertFalse(app.buttons["menu.popups"].exists)
        app.tapOutsideOverlay()
    }
}
