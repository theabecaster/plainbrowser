import XCTest

/// A press on the bar while the page settles is never lost (b86 and b88 full sets, iPhone Duo:
/// "New Private Tab" is not in the tabs menu). The press began 0.13 s after the page showed; the
/// menu's lift started and dissolved, because the bar's items were set again under the finger as
/// the page finished. Each round loads a page and presses at once, as a person who long-presses Tabs
/// the moment a page appears.
@MainActor
final class BarWhilePageSettlesTests: XCTestCase {
    private var server: TestServer!
    private let rounds = 12

    private func launch() throws -> XCUIApplication {
        continueAfterFailure = true
        server = try startTestServer()
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainUITestNoMenuDrag"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        return app
    }

    /// A long press on Tabs the moment the page shows opens the tabs menu, every time.
    func testTheTabsMenuOpensWhileThePageSettles() throws {
        let app = try launch()
        var missed: [Int] = []
        for round in 0..<rounds {
            let (path, heading) = round.isMultiple(of: 2) ? ("/a", "Page A") : ("/b", "Page B")
            app.go(to: server.address(path), heading: heading)
            app.openTabsMenu()
            if app.buttons["menu.newTab"].waitFor(timeout: 3) {
                app.tapOutsideOverlay()
                _ = app.buttons["menu.newTab"].waitForNonExistence(timeout: 3)
            } else {
                missed.append(round)
            }
        }
        XCTAssertEqual(missed, [], "the tabs menu did not open in rounds \(missed) of \(rounds)")
    }

    /// A tap on Tabs the moment the page shows opens the switcher, every time.
    func testTheSwitcherOpensWhileThePageSettles() throws {
        let app = try launch()
        // The phone bar has no Tabs button (its grabber is a swipe, not a tap).
        try XCTSkipIf(app.hasPhoneBar(), "the phone bar has no Tabs button to tap")
        var missed: [Int] = []
        for round in 0..<rounds {
            let (path, heading) = round.isMultiple(of: 2) ? ("/a", "Page A") : ("/b", "Page B")
            app.go(to: server.address(path), heading: heading)
            app.tabsButton.tap()
            let gallery = app.scrollViews["tabGallery"]
            if gallery.waitFor(timeout: 3) {
                app.buttons["galleryDone"].tap()
                _ = gallery.waitForNonExistence(timeout: 3)
            } else {
                missed.append(round)
            }
        }
        XCTAssertEqual(missed, [], "the switcher did not open in rounds \(missed) of \(rounds)")
    }
}
