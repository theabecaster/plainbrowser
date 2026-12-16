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
        // The question comes once its button is whole in sight: in the window, not cut at the
        // bottom edge (iPhone SE at the largest text, 2026-12-10), and below the Passport's
        // header, never under it. By frames: a popover leaves nothing behind it tappable.
        let button = app.buttons["passportStartFresh"].firstMatch
        XCTAssertTrue(app.windows.firstMatch.frame.contains(button.frame), "asked from a button cut by the window: \(button.frame)")
        // The Passport's pinned header (`SheetHeader`): its title and Done on one row of at least
        // a tap target's height, 6 pt of paper under it. Its title must be found.
        let window = app.windows.firstMatch.frame
        let titles = app.staticTexts.matching(NSPredicate(format: "label == %@", "Passport")).allElementsBoundByIndex
            .map(\.frame).filter { window.intersects($0) && $0.maxY <= button.frame.maxY }
        XCTAssertEqual(titles.count, 1, "the Passport's header title: \(titles)")
        if let headerTitle = titles.first {
            let done = app.buttons.matching(NSPredicate(format: "label == %@", "Done")).allElementsBoundByIndex
                .map(\.frame).filter { abs($0.midY - headerTitle.midY) < 12 }.map(\.maxY).max() ?? 0
            let headerBottom = max(headerTitle.midY + 22, headerTitle.maxY, done) + 6
            XCTAssertGreaterThanOrEqual(button.frame.minY, headerBottom - 0.5,
                                        "asked from a button under the header: \(button.frame), header ends at \(headerBottom)")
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
