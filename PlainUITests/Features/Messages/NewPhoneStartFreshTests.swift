import XCTest

/// A phone without the account key (docs/research/new-device-keys.md §3.2): Start Fresh on the
/// Messages list opens the Passport with the confirmation up, and nothing starts until it is
/// answered. The list is the made-up data's (`-PlainMessagesDesign setup-fresh`); the Passport
/// is scripted and not shown until the list opens it (`-PlainPassport setup-list`).
@MainActor
final class NewPhoneStartFreshTests: XCTestCase {
    private static let title = "Start fresh on this iPhone?"

    override func setUp() {
        continueAfterFailure = false
    }

    func testStartFreshOnTheListOpensThePassportWithTheConfirmation() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "setup-fresh", "-PlainMessagesOpen", "list", "-PlainPassport", "setup-list"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30), "no Messages list")
        endLaunchSearch(app)
        // Not shown at launch: the list opens it.
        XCTAssertFalse(app.buttons["passportStartFresh"].firstMatch.exists, "the Passport was up before the tap")

        tapHittable(app.buttons.matching(identifier: "messages.setup.startFresh"))

        XCTAssertTrue(app.buttons["passportStartFresh"].firstMatch.waitFor(timeout: 10), "the Passport did not open on its ask")
        let title = app.staticTexts[Self.title].firstMatch
        XCTAssertTrue(title.waitFor(timeout: 5), "the Passport opened without the confirmation")
        let confirm = app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != %@", "Start Fresh", "passportStartFresh")).firstMatch
        XCTAssertTrue(confirm.exists, "the confirmation has no Start Fresh")
        // No other question beside it (the email-code alert); at the accessibility text sizes
        // Start Fresh's own question is Plain's question sheet, never an alert.
        XCTAssertFalse(app.alerts.matching(NSPredicate(format: "NOT (label BEGINSWITH %@)", Self.title)).firstMatch.exists,
                       "a code alert came up beside the confirmation")

        // Asked from the list, it still comes from the Passport's Start Fresh button (on a wide
        // screen a popover pointing at it), and Cancel leaves the choice where it was.
        assertDialog(in: app, title: Self.title, confirm: "Start Fresh", comesFrom: app.buttons["passportStartFresh"].firstMatch,
                     message: PassportDialogAnchorTests.startFreshWarning, alertAtLargeText: true)
        XCTAssertTrue(app.buttons["passportStartFresh"].firstMatch.isHittable, "Start Fresh went away after Cancel")
        app.terminate()
    }

    // MARK: Pieces

    /// The first of `query`'s elements that is on screen (a hidden copy of Messages may hold the same names).
    private func tapHittable(_ query: XCUIElementQuery) {
        XCTAssertTrue(query.firstMatch.waitFor(timeout: 10), "no Start Fresh on the list")
        var element: XCUIElement?
        for _ in 0..<20 {
            element = query.allElementsBoundByIndex.first { $0.isHittable }
            if element != nil { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        (element ?? query.firstMatch).tap()
    }

    /// Beside the page (a wide window: the side pane) launch opens the address field's search,
    /// and the first tap anywhere else only ends it: Cancel first, so the pane takes the taps.
    /// By frames, not `isHittable`: on the Duo's inner screen `isHittable` said no with Cancel in
    /// sight, the search stayed up and the list's Start Fresh tap only ended it (matrix-t3; the
    /// same fix as ship-gaps 0a03814c3, which moves it to `XCUIApplication.endLaunchSearch()`).
    private func endLaunchSearch(_ app: XCUIApplication) {
        let cancel = app.buttons["search.cancel"].firstMatch
        let window = app.windows.firstMatch
        func inSight() -> Bool { cancel.exists && window.frame.contains(cancel.frame) }
        guard cancel.waitFor(timeout: 5), inSight() else { return }
        cancel.tap()
        XCTAssertTrue(waitUntil(timeout: 10) { !inSight() }, "the launch search did not end")
    }
}
