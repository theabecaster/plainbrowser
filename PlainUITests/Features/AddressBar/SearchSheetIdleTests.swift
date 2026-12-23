import XCTest

/// The search sheet left open costs nothing: with nothing changing, the app goes idle at once,
/// on every screen (the Duo's inner screen, regular width, included). XCUITest waits for the app
/// to idle before each action (up to 60 s, then "App animations complete notification not
/// received"), so an action's whole time bounds that wait. Measured 0.4 to 1.4 s per action on a
/// test Mac (2026-11-28); the budget leaves room for a loaded Mac and still catches the 60 s wait.
@MainActor
final class SearchSheetIdleTests: XCTestCase {
    /// How long one action may take, its wait for idle included.
    private let idleBudget: TimeInterval = 15

    private func timed(_ what: String, _ action: () -> Void) -> TimeInterval {
        let start = Date()
        action()
        let elapsed = Date().timeIntervalSince(start)
        print("idle step \(what): \(String(format: "%.2f", elapsed)) s")
        return elapsed
    }

    func testTheOpenSheetLetsTheAppIdle() throws {
        continueAfterFailure = false
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.introSeen()
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 20))
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 15))
        // The page comes to rest before the timed taps.
        pause(1)
        let width = app.windows.firstMatch.frame.width
        print("idle window width: \(width)")

        let pill = app.buttons["addressPill"]
        XCTAssertTrue(pill.waitFor(timeout: 3))
        // Closed: the tap waits for the page at rest.
        let closed = timed("tap the pill (sheet closed)") { pill.tap() }
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5))
        // Open and still for a moment: each keystroke waits for the app to idle first.
        pause(1.5)
        let open1 = timed("type with the sheet open") { field.typeText("p") }
        // Still again before the second timed keystroke.
        pause(1.5)
        let open2 = timed("type again with the sheet open") { field.typeText("l") }
        XCTAssertLessThan(closed, idleBudget, "the app idles with the sheet closed")
        XCTAssertLessThan(open1, idleBudget, "the app idles with the search sheet open")
        XCTAssertLessThan(open2, idleBudget, "the app idles with the search sheet open")
    }

    /// Submitting an address lets the app idle: the action after it waits for nothing. On an
    /// iPad (and the Duo) the wait after typing an address and Return stuck at 60 s on loaded
    /// test Macs (Wide plan, 2026-12-10). A timed first address, then five rounds of a timed tap
    /// on the pill and a timed address and Return; each tap is the first action after the submit
    /// before it, so it pays any stuck wait, and one more timed tap follows the last submit.
    func testSubmittingAnAddressLetsTheAppIdle() throws {
        continueAfterFailure = false
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.introSeen()
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 20))
        let first = timed("the first address and Return") { field.typeText(server.address("/a") + "\n") }
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 15))
        XCTAssertLessThan(first, idleBudget, "the app idled after the first address")
        let pill = app.buttons["addressPill"]
        for (round, page) in ["b", "a", "b", "a", "b"].enumerated() {
            XCTAssertTrue(pill.waitFor(timeout: 5))
            let tap = timed("round \(round + 1): tap the pill after a submit") { pill.tap() }
            XCTAssertTrue(field.waitFor(timeout: 5))
            let submit = timed("round \(round + 1): type an address and Return") {
                field.typeText(server.address("/\(page)") + "\n")
            }
            XCTAssertTrue(app.webViews.staticTexts["Page \(page.uppercased())"].waitFor(timeout: 15))
            XCTAssertLessThan(tap, idleBudget, "round \(round + 1): the app idled after the submit")
            XCTAssertLessThan(submit, idleBudget, "round \(round + 1): the app idled after the tap")
        }
        XCTAssertTrue(pill.waitFor(timeout: 5))
        let last = timed("after the last submit: tap the pill") { pill.tap() }
        XCTAssertTrue(field.waitFor(timeout: 5), "the last pill tap opened the search field")
        XCTAssertTrue(waitUntil(timeout: 5) { field.hasKeyboardFocus }, "the search field took keyboard focus")
        XCTAssertLessThan(last, idleBudget, "the app idled after the last submit")
    }

    /// Several pages opened as Plain starts let it idle: the first tap after they load waits for
    /// nothing. It stuck at 60 s on some launches (2026-12-23), so several launches are timed.
    func testPagesOpenedAtLaunchLetTheAppIdle() throws {
        continueAfterFailure = false
        executionTimeAllowance = 300
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let pages = ["/a", "/b", "/long"].map { "http://" + server.address($0) }.joined(separator: ",")
        for round in 1...4 {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainInMemoryStore", "-PlainOpen", pages]
            app.launch()
            XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 20), "launch \(round): the last page shows")
            // The page and the bar come to rest before the timed tap.
            pause(3)
            let tap = timed("launch \(round): the first tap") { app.buttons["more"].firstMatch.tap() }
            XCTAssertLessThan(tap, idleBudget, "launch \(round): the app idled after its pages opened")
        }
    }
}
