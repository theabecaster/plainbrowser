import XCTest

/// The swipe back in a sheet through a fold: on the closed Duo it starts at the glass edge, beside
/// the card; unfolded, the card is centered and it starts at the card's own edge (docs/decisions.md,
/// "The swipe back from the glass edge in a sheet").
///
/// The Duo folds only with Device Hub: see `AddressFieldFoldTests` for the steps the job presses.
@MainActor
final class SwipeBackFoldTests: XCTestCase {
    func testSettingsGoesBackClosedUnfoldedAndClosedAgain() throws {
        try XCTSkipUnless(
            isDuoDevice && ProcessInfo.processInfo.environment["PLAIN_DUO_STEPS"] == "1", "the Duo, folded by the job through Device Hub"
        )
        continueAfterFailure = false
        let server = try startTestServer()
        defer { server.stop() }
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainInMemoryStore"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen(timeout: 15))
        app.go(to: server.address("/a"), heading: "Page A", timeout: 30)
        let window = app.windows.firstMatch
        func fold(_ step: Int, _ steps: String, _ there: (CGSize) -> Bool) {
            print("DUOSTEP \(step) \(steps)")
            XCTAssertTrue(waitUntil(timeout: 60) { there(window.frame.size) }, "step \(step): \(steps)")
            pause(3)
        }
        let engine = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Search Engine'")).firstMatch
        let duck = app.buttons["DuckDuckGo"]
        func push() {
            XCTAssertTrue(engine.waitFor(timeout: 5))
            engine.tap()
            XCTAssertTrue(duck.waitFor(timeout: 3))
            pause(1)
        }
        func swipe(from x: CGFloat, width: CGFloat) {
            let origin = window.coordinate(withNormalizedOffset: .zero)
            let y = window.frame.height * 0.6
            origin.withOffset(CGVector(dx: x, dy: y)).press(
                forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: x + width * 0.85, dy: y)),
                withVelocity: .default, thenHoldForDuration: 0.05
            )
            pause(1)
        }
        func openSettings() {
            app.buttons["more"].firstMatch.tap()
            let settings = app.buttons["menu.settings"]
            XCTAssertTrue(settings.waitFor(timeout: 3))
            settings.tap()
        }

        openSettings()
        push()
        fold(1, "O") { $0.width > 900 }
        attachEveryScreen("swipe-fold-unfolded")
        XCTAssertTrue(duck.exists, "the page is still there, unfolded")
        let card = app.descendants(matching: .any)["settingsSheet"].firstMatch.frame
        // The strip beside the card counts only at the screen's edge: beside a centered card nothing goes back.
        XCTAssertGreaterThan(card.minX - window.frame.minX, 16, "unfolded, the card is centered")
        swipe(from: card.minX - 8, width: card.width)
        XCTAssertTrue(duck.isHittable, "a swipe that starts outside the centered card does nothing")
        swipe(from: card.minX + 1, width: card.width)
        XCTAssertTrue(duck.waitForAbsence(timeout: 3) && engine.exists, "unfolded, the swipe from the card's edge goes back")
        push()
        fold(2, "C") { $0.width < 600 }
        attachEveryScreen("swipe-fold-closed")
        XCTAssertTrue(duck.exists, "the page is still there, folded shut")
        swipe(from: 1, width: window.frame.width)
        XCTAssertTrue(duck.waitForAbsence(timeout: 3) && engine.exists, "folded shut, the swipe from the glass edge goes back")

        // Closed while unfolded: the next sheet, folded shut, has its swipe back too.
        push()
        fold(3, "O") { $0.width > 900 }
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.03, dy: 0.6)).tap()
        XCTAssertTrue(duck.waitForAbsence(timeout: 4) && engine.waitForAbsence(timeout: 2), "a tap beside the card closes Settings")
        fold(4, "C") { $0.width < 600 }
        openSettings()
        push()
        swipe(from: 1, width: window.frame.width)
        XCTAssertTrue(duck.waitForAbsence(timeout: 3) && engine.exists, "in the next sheet the swipe from the glass edge goes back")
        app.terminate()
    }
}
