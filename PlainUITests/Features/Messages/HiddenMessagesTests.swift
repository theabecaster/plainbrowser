#if DEBUG
import XCTest

/// Hidden messages (docs/state-rules.md, "Messages: hidden messages") on the made-up data
/// (`-PlainMessagesDesign hidden`: Ivy's conversation hides its media and has two texts marked
/// hidden). The simulator has no passcode, so `-PlainPrivateLock faceID` makes the device-owner
/// ask act as on a device with Face ID, and `-PlainPrivateLockAnswer` answers the asks in turn.
@MainActor
final class HiddenMessagesTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    private func launch(answer: String) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainMessagesDesign", "hidden", "-PlainMessagesOpen", "conversation:0",
            "-PlainPrivateLock", "faceID", "-PlainPrivateLockAnswer", answer,
        ]
        app.launch()
        let cancel = app.buttons["search.cancel"].firstMatch
        if cancel.waitFor(timeout: 3), cancel.isHittable { cancel.tap() }
        XCTAssertTrue(app.descendants(matching: .any)["chat.messages"].firstMatch.waitFor(timeout: 30), "the conversation opens")
        XCTAssertTrue(covers(app).firstMatch.waitFor(timeout: 10), "the conversation shows covers")
        pause(1)
        return app
    }

    private func covers(_ app: XCUIApplication) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(identifier: "chat.cover")
    }

    /// The covers whose frame is in the message area (a cell scrolled out has no hit point).
    private func visibleCovers(_ app: XCUIApplication) -> [XCUIElement] {
        let area = app.windows.firstMatch.frame.insetBy(dx: 0, dy: 110)
        return covers(app).allElementsBoundByIndex.filter { $0.exists && !$0.frame.isEmpty && area.intersects($0.frame) }
    }

    private func waitForCoverCount(_ app: XCUIApplication, _ count: Int, timeout: TimeInterval = 4) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if visibleCovers(app).count == count { return true }
            pause(0.2)
        }
        return visibleCovers(app).count == count
    }

    /// The visit's first show asks and shows that one; the next tap shows without asking.
    func testShowOneAsksOnceThenShowsTheNextAtOnce() throws {
        let app = launch(answer: "unlock")
        let before = visibleCovers(app)
        XCTAssertGreaterThanOrEqual(before.count, 2, "two covers on screen")
        XCTAssertFalse(app.buttons["chat.hideAgain"].exists, "no Hide Again before anything shows")
        before[0].tap()
        XCTAssertTrue(waitForCoverCount(app, before.count - 1), "the tapped message shows")
        XCTAssertTrue(app.buttons["chat.hideAgain"].waitFor(timeout: 2), "Hide Again comes")
        visibleCovers(app)[0].tap()
        XCTAssertTrue(waitForCoverCount(app, before.count - 2), "the next one shows")
        // Hide Again: everything covers again.
        app.buttons["chat.hideAgain"].tap()
        XCTAssertTrue(app.buttons["chat.hideAgain"].waitForNonExistence(timeout: 4), "Hide Again goes with what it covered")
        // The history is shorter again and keeps its place, so as many covers show as at the
        // start, or more (one scrolled in above).
        let end = Date().addingTimeInterval(6)
        while visibleCovers(app).count < before.count, Date() < end { pause(0.2) }
        XCTAssertGreaterThanOrEqual(visibleCovers(app).count, before.count, "Hide Again covers every message again")
    }

    /// Cancel leaves the cover where it was, and the next tap asks again.
    func testCancelKeepsTheCover() throws {
        let app = launch(answer: "cancel,unlock")
        let before = visibleCovers(app)
        before[0].tap()
        pause(1)
        XCTAssertEqual(visibleCovers(app).count, before.count, "Cancel shows nothing")
        visibleCovers(app)[0].tap()
        XCTAssertTrue(waitForCoverCount(app, before.count - 1), "the next ask shows it")
    }

    /// A failed ask leaves every cover.
    func testFailureKeepsTheCover() throws {
        let app = launch(answer: "fail")
        let before = visibleCovers(app)
        before[0].tap()
        pause(1)
        XCTAssertEqual(visibleCovers(app).count, before.count, "a failed ask shows nothing")
        XCTAssertFalse(app.buttons["chat.hideAgain"].exists)
    }

    /// A cover's menu offers Show All and nothing that reads its message; Show All shows them.
    func testShowAllFromACoversMenu() throws {
        let app = launch(answer: "unlock")
        visibleCovers(app)[0].press(forDuration: 0.8)
        let showAll = app.buttons["chat.menu.showAll"].firstMatch
        XCTAssertTrue(showAll.waitFor(timeout: 3), "Show All is in the menu")
        XCTAssertFalse(app.buttons["chat.menu.reply"].exists, "no Reply on a cover")
        XCTAssertFalse(app.buttons["chat.menu.save"].exists, "no Save on a cover")
        showAll.tap()
        XCTAssertTrue(waitForCoverCount(app, 0), "every hidden message shows")
    }

    /// Hide on a shown text covers it at once, with no ask.
    func testHideCoversAMessage() throws {
        let app = launch(answer: "fail")
        let before = visibleCovers(app).count
        let edited = app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@ AND (identifier == 'chat.bubble.own' OR identifier == 'chat.bubble.theirs')", "See you at 9"
        )).firstMatch
        XCTAssertTrue(edited.waitFor(timeout: 5))
        edited.press(forDuration: 0.8)
        let hide = app.buttons["chat.menu.hide"].firstMatch
        XCTAssertTrue(hide.waitFor(timeout: 3), "Hide is in the menu")
        hide.tap()
        XCTAssertTrue(waitForCoverCount(app, before + 1), "the message is covered")
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
#endif
