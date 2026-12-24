import XCTest

/// Save Package on a page (docs/research/tracking-codes.md §7.4): a shop's order page with a UPS
/// code offers it among the page's chips; saving names it ("UPS package" suggested), then the
/// chip reads Package Saved and Packages is a place. A private tab never offers it.
@MainActor
final class PagePackageTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        continueAfterFailure = false
        server = try startTestServer()
    }

    func testAnOrderPageOffersSavePackage() throws {
        let app = launch()
        app.go(to: server.address("/order"), heading: "Your order")
        // The code is read with the page's language check, at load.
        pause(1.5)
        openMore(app)
        let save = app.buttons["menu.savePackage"].firstMatch
        XCTAssertTrue(save.waitFor(timeout: 3), "Save Package is offered")
        save.tap()
        let field = app.textFields["package.nameField"]
        XCTAssertTrue(field.waitFor(timeout: 5), "the naming card")
        XCTAssertEqual(field.value as? String, "UPS package")
        field.typeText("Shoes")
        app.buttons["package.nameSave"].tap()
        XCTAssertTrue(field.waitForAbsence(timeout: 5))
        pause(0.5)
        openMore(app)
        let saved = app.buttons["menu.savePackage"].firstMatch
        XCTAssertTrue(saved.waitFor(timeout: 3))
        XCTAssertTrue(saved.label.hasPrefix("Package Saved"), saved.label)
        XCTAssertTrue(app.buttons["menu.packages"].exists, "Packages is a place now")
    }

    /// Under a top bar (the Duo's inner screen, an iPad) the naming card is a popover from More. It
    /// pointed at the system toolbar's More, which is not on screen there, and UIKit ended the app
    /// (page-menu-max-land, 2026-12-21).
    func testUnderATopBarTheNamingCardHangsFromMore() throws {
        try skipUnlessAWideWindowIsPossible()
        let app = launch()
        try XCTSkipUnless(app.chromeOnTop, "needs a top bar (the Duo's inner screen, an iPad)")
        app.go(to: server.address("/order"), heading: "Your order")
        pause(1.5)
        openMore(app)
        let save = app.buttons["menu.savePackage"].firstMatch
        XCTAssertTrue(save.waitFor(timeout: 3), "Save Package is offered")
        save.tap()
        let card = app.descendants(matching: .any)["package.nameCard"].firstMatch
        XCTAssertTrue(waitUntil(timeout: 5) { app.state != .runningForeground || card.exists })
        XCTAssertEqual(app.state, .runningForeground, "the app is still running")
        XCTAssertTrue(card.waitForStableFrame(), "the naming card")
        attachShowingScreen("package-card-top-bar")
        let more = app.buttons["more"].firstMatch.frame, frame = card.frame
        XCTAssertTrue((frame.minX...frame.maxX).contains(more.midX), "under More: \(frame), More \(more)")
        XCTAssertGreaterThanOrEqual(frame.minY, more.midY, "below More: \(frame), More \(more)")
        XCTAssertLessThanOrEqual(frame.minY, more.maxY + 30, "next to More: \(frame), More \(more)")
        app.textFields["package.nameField"].typeText("Shoes")
        app.buttons["package.nameSave"].tap()
        XCTAssertTrue(card.waitForAbsence(timeout: 5), "the card goes")
        pause(0.5)
        openMore(app)
        let saved = app.buttons["menu.savePackage"].firstMatch
        XCTAssertTrue(saved.waitFor(timeout: 3))
        XCTAssertTrue(saved.label.hasPrefix("Package Saved"), saved.label)
    }

    func testAPrivateTabNeverOffersIt() throws {
        let app = launch()
        // The tabs menu is on a page's bar (the launch search hides it): a page first.
        app.go(to: server.address("/a"), heading: "Page A")
        app.pickInTabsMenu("menu.newPrivateTab")
        app.go(to: server.address("/order"), heading: "Your order")
        pause(1.5)
        openMore(app)
        XCTAssertFalse(app.buttons["menu.savePackage"].exists)
    }

    private func launch() -> XCUIApplication {
        let app = XCUIApplication.isolated()
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
        return app
    }

    private func openMore(_ app: XCUIApplication) {
        let more = app.buttons["more"]
        XCTAssertTrue(more.waitFor(timeout: 3))
        more.tap()
        XCTAssertTrue(app.buttons["menu.settings"].waitFor(timeout: 3))
    }
}
