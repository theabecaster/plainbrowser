import XCTest

/// A phone without the account key (docs/research/new-device-keys.md §3.2): Start Fresh on the
/// Messages list opens the Passport with the confirmation up, and nothing starts until it is
/// answered. The list is the made-up data's (`-PlainMessagesDesign setup-fresh`); the Passport
/// is scripted and not shown until the list opens it (`-PlainPassport setup-list`).
@MainActor
final class NewPhoneStartFreshTests: XCTestCase {
    /// "Start fresh on this iPhone?" or "…iPad?" (`MessagesWording.startFreshTitle`).
    private static let title = "Start fresh on this"

    override func setUp() {
        continueAfterFailure = false
    }

    func testStartFreshOnTheListOpensThePassportWithTheConfirmation() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "setup-fresh", "-PlainMessagesOpen", "list", "-PlainPassport", "setup-list"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30), "no Messages list")
        app.endLaunchSearch()
        // Not shown at launch: the list opens it.
        XCTAssertFalse(app.buttons["passportStartFresh"].firstMatch.exists, "the Passport was up before the tap")

        tapHittable(app.buttons.matching(identifier: "messages.setup.startFresh"))

        XCTAssertTrue(app.buttons["passportStartFresh"].firstMatch.waitFor(timeout: 10), "the Passport did not open on its ask")
        let title = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", Self.title)).firstMatch
        XCTAssertTrue(title.waitFor(timeout: 5), "the Passport opened without the confirmation")
        let confirm = app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != %@", "Start Fresh", "passportStartFresh")).firstMatch
        XCTAssertTrue(confirm.exists, "the confirmation has no Start Fresh")
        // The question comes once its button is whole in the window, not cut at the bottom
        // edge (iPhone SE at the largest text, 2026-12-10), read before anything else scrolls.
        // Where the question is a popover the button can be tapped too, not under the Passport's
        // header; Plain's question sheet at the accessibility sizes covers it.
        let button = app.buttons["passportStartFresh"].firstMatch
        XCTAssertTrue(app.windows.firstMatch.frame.contains(button.frame), "asked from a button cut by the window: \(button.frame)")
        if !app.descendants(matching: .any)["plainQuestion"].firstMatch.exists {
            XCTAssertTrue(button.isHittable, "asked from a button under the header: \(button.frame)")
        }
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

}
