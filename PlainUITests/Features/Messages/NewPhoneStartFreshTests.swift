import XCTest

/// A phone without the account key (docs/research/new-device-keys.md §3.2): Start Fresh on the
/// Messages list opens the Passport with the confirmation up, and nothing starts until it is
/// answered. The list is the made-up data's (`-PlainMessagesDesign setup-fresh`); the Passport
/// is scripted and not shown until the list opens it (`-PlainPassport setup-list`).
@MainActor
final class NewPhoneStartFreshTests: XCTestCase {
    /// The question names the device it is asked on (`MessagesWording.startFreshTitle`): an iPad
    /// is asked about itself.
    private static var title: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "Start fresh on this iPad?" : "Start fresh on this iPhone?"
    }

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

        attachScreens("newphone-list")
        tapHittable(app.buttons.matching(identifier: "messages.setup.startFresh"), in: app)

        // The question can be up before the Passport's button is read: a popover is modal, and
        // what is under it (the button too) leaves the accessibility tree while it is up.
        let title = app.staticTexts[Self.title].firstMatch
        let opened = waitUntil(timeout: 15) { title.exists || app.buttons["passportStartFresh"].firstMatch.exists }
        if !opened { attachScreens("newphone-not-opened") }
        XCTAssertTrue(opened, "the Passport did not open on its ask")
        XCTAssertTrue(title.waitFor(timeout: 5), "the Passport opened without the confirmation")
        let confirm = app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != %@", "Start Fresh", "passportStartFresh")).firstMatch
        XCTAssertTrue(confirm.exists, "the confirmation has no Start Fresh")
        // No other question beside it (the email-code alert); at the accessibility text sizes
        // Start Fresh's own question is an alert, titled as the confirmation.
        XCTAssertFalse(app.alerts.matching(NSPredicate(format: "NOT (label BEGINSWITH %@)", Self.title)).firstMatch.exists,
                       "a code alert came up beside the confirmation")

        // Asked from the list, it still comes from the Passport's Start Fresh button (on a wide
        // screen a popover pointing at it), and Cancel leaves the choice where it was.
        assertDialog(in: app, title: Self.title, confirm: "Start Fresh", comesFrom: app.buttons["passportStartFresh"].firstMatch, alertFrom: PassportDialogAnchorTests.startFreshAlertFrom)
        let after = app.buttons["passportStartFresh"].firstMatch
        if !after.isWhollyVisible(in: app.frameWindow.frame) {
            attachScreens("newphone-after-cancel")
            print("Start Fresh after Cancel: \(after.exists ? "\(after.frame)" : "not made") in \(app.frameWindow.frame), list \(passportVisibleRegion(app))")
        }
        XCTAssertTrue(after.isWhollyVisible(in: app.frameWindow.frame), "Start Fresh went away after Cancel")
        app.terminate()
    }

    // MARK: Pieces

    /// The first of `query`'s elements that is wholly on the screen (a hidden copy of Messages may
    /// hold the same names; `isHittable` said yes for one off the screen).
    private func tapHittable(_ query: XCUIElementQuery, in app: XCUIApplication) {
        if !query.firstMatch.waitFor(timeout: 10) {
            attachScreens("newphone-no-button")
            print("No Start Fresh on the list; the tree: \(app.debugDescription)")
            XCTFail("no Start Fresh on the list")
            return
        }
        // At the largest text sizes the setup's words push the button below the screen: the
        // view scrolls to it.
        let window = app.frameWindow.frame
        let pane = app.scrollViews["messages.emptyScroll"].firstMatch
        if pane.exists, !query.allElementsBoundByIndex.contains(where: { $0.isWhollyVisible(in: window) }) {
            let region = pane.frame.intersection(window)
            // The copy in this pane (a hidden copy of Messages may hold the same names).
            if let mine = query.allElementsBoundByIndex.first(where: { $0.frame.midX >= region.minX && $0.frame.midX <= region.maxX }) {
                XCTAssertTrue(scroll(app, until: mine, isWhollyVisibleIn: region), "Start Fresh can't be brought on the screen: \(mine.frame) in \(region)")
            }
        }
        var element: XCUIElement?
        for _ in 0..<20 {
            element = query.allElementsBoundByIndex.first { $0.isWhollyVisible(in: app.frameWindow.frame) && $0.isHittable }
            if element != nil { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        if element == nil {
            // Said in the log, for the failure that follows: where each copy was.
            print("Start Fresh on the list: none wholly in the window \(app.frameWindow.frame): \(query.allElementsBoundByIndex.map { "\($0.frame) hittable=\($0.isHittable)" })")
        }
        (element ?? query.firstMatch).tap()
    }

    /// Beside the page (a wide window: the side pane) launch opens the address field's search,
    /// and the first tap anywhere else only ends it: Cancel first, so the pane takes the taps.
    private func endLaunchSearch(_ app: XCUIApplication) {
        // Frames, not `isHittable`: on the iPad mini the search stayed up with its Cancel in
        // sight while `isHittable` said no, and the list's Start Fresh tap only ended the search.
        let cancel = app.buttons["search.cancel"].firstMatch
        guard cancel.waitFor(timeout: 5), cancel.isWhollyVisible(in: app.frameWindow.frame) else { return }
        cancel.tap()
        XCTAssertTrue(waitUntil(timeout: 10) { !cancel.exists || !cancel.isWhollyVisible(in: app.frameWindow.frame) },
                      "the launch search did not end")
    }
}
