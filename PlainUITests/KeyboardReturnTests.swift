#if DEBUG
import XCTest

/// The Return key on Messages' and the sign-in's fields (docs/ui-reference.md, "The Return
/// key"): it moves to the next field, performs the form's action, or, when the action can't run
/// yet, keeps the keyboard up with the line that says why. In the composers the on-screen Return
/// makes a new line and a hardware Return sends. Debug builds (the scripted Passport scenes).
@MainActor
final class KeyboardReturnTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    /// Email: Return on an address that can't be one says so and keeps the keyboard; on a good
    /// one it sends the code.
    func testEmailReturn() throws {
        let app = launchPassport("email")
        let field = app.textFields["passportEmailField"]
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        waitForFocus(field)
        field.typeText("ana@\n")
        XCTAssertTrue(app.staticTexts["passportEmailLine"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3), "the keyboard stays up on an address that can't be one")
        XCTAssertFalse(app.textFields["passportCodeField"].exists, "no code went")
        waitForFocus(field)
        field.typeText("example.com\n")
        XCTAssertTrue(app.textFields["passportCodeField"].waitForExistence(timeout: 10), "Return sends the code")
    }

    /// Profile: Return on the name goes to the username; on a taken username it keeps the
    /// keyboard and the line says why; on a free one it continues.
    func testProfileReturn() throws {
        let app = launchPassport("handle-taken")
        let name = app.textFields["passportNameField"]
        let handle = app.textFields["passportHandleField"]
        XCTAssertTrue(name.waitForExistence(timeout: 15))
        name.tap()
        name.typeText("\n")
        XCTAssertTrue(waitForFocus(handle), "Return on the name moves to the username")
        // Taken ("ana"): the line says so, and Return keeps the keyboard.
        XCTAssertTrue(app.staticTexts["That username isn't available. Try another."].waitForExistence(timeout: 10))
        handle.typeText("\n")
        pause(1)
        XCTAssertTrue(app.keyboards.firstMatch.exists, "the keyboard stays up on a taken username")
        XCTAssertTrue(handle.exists, "still on the profile")
        // Free: Return continues (to the print, then the Passport).
        handle.typeText("bel\n")
        XCTAssertTrue(waitForGone(handle, timeout: 15), "Return on a free username continues")
    }

    /// Add Friends: Return on a name that breaks a rule shows the rule and keeps the keyboard.
    func testAddFriendReturn() throws {
        let app = launchPassport("add")
        let field = app.textFields["addFriends.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        field.tap()
        field.typeText("ab\n")
        XCTAssertTrue(app.staticTexts["addFriends.problem"].waitForExistence(timeout: 5), "the rule shows")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "the keyboard stays up")
    }

    /// New Group's name: with fewer than two people Return only closes the keyboard; with two it
    /// creates the group, which opens (owner: Return performs the form's action).
    func testNewGroupNameReturn() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "list"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitForExistence(timeout: 30))
        if app.keyboards.firstMatch.exists {
            app.closeSearchSheet()
            pause(1)
        }
        let new = app.buttons.matching(identifier: "messages.new")
        XCTAssertTrue(new.firstMatch.waitForExistence(timeout: 10))
        (new.allElementsBoundByIndex.first { $0.isHittable } ?? new.firstMatch).tap()
        let newGroup = app.buttons["messages.people.newGroup"].firstMatch
        XCTAssertTrue(newGroup.waitForExistence(timeout: 8))
        newGroup.tap()
        let people = app.descendants(matching: .any).matching(identifier: "messages.people.row")
        XCTAssertTrue(people.firstMatch.waitForExistence(timeout: 5))
        people.element(boundBy: 0).tap()
        let name = app.textFields["messages.people.groupName"].firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText("Run club 2\n")
        pause(1)
        XCTAssertFalse(app.keyboards.firstMatch.exists, "one person: Return closes the keyboard")
        XCTAssertTrue(name.exists, "and the sheet stays")
        people.element(boundBy: 1).tap()
        name.tap()
        waitForFocus(name)
        name.typeText("\n")
        XCTAssertTrue(waitForGone(name, timeout: 10), "two people: Return creates the group")
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitForExistence(timeout: 10), "and it opens")
    }

    /// The chat composer: the on-screen Return makes a new line; a hardware Return sends and
    /// Shift-Return makes a new line.
    func testComposerReturn() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "list"]
        app.launch()
        // Ana's conversation: a pinned tile, or a row where the tiles give way to rows (the
        // accessibility text sizes).
        let ana = app.descendants(matching: .any)
            .matching(NSPredicate(format: "(identifier == 'messages.pinned' OR identifier == 'messages.row') AND label BEGINSWITH 'Ana'"))
            .firstMatch
        XCTAssertTrue(ana.waitForExistence(timeout: 30))
        // On a wide window the start page's search can hold the keyboard over the pane.
        if app.keyboards.firstMatch.exists {
            app.closeSearchSheet()
            RunLoop.current.run(until: Date().addingTimeInterval(1))
        }
        ana.tap()
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("One\nTwo")
        XCTAssertEqual(field.value as? String, "One\nTwo", "the on-screen Return makes a new line")
        try app.typeKeyReachingPlain(XCUIKeyboardKey.return.rawValue, modifierFlags: .shift)
        try skipUnlessTheKeyReachedTheField(field, unchanged: "One\nTwo")
        field.typeText("Three")
        XCTAssertEqual(field.value as? String, "One\nTwo\nThree", "Shift-Return makes a new line")
        try app.typeKeyReachingPlain(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        let sent = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Three")).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 5), "a hardware Return sends")
        XCTAssertNotEqual(field.value as? String, "One\nTwo\nThree", "the field is empty after the send")
    }

    /// Site Comments' composer: the same rule as the chat's.
    func testCommentsComposerReturn() throws {
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestComments", "replying", "-PlainTestCommentsHost", "nytimes.com", "-PlainTestCommentsTintHold", "30", "-PlainTestCommentsOpen"]
        app.launch()
        let address = app.textFields["searchField"]
        XCTAssertTrue(address.waitForExistence(timeout: 20))
        address.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitForExistence(timeout: 30))
        XCTAssertTrue(app.descendants(matching: .any)["siteCommentsSheet"].firstMatch.waitForExistence(timeout: 30), "the thread opens")
        // The reply opens with the composer's field focused: the element with the keyboard.
        let field = app.descendants(matching: .any).matching(NSPredicate(format: "hasKeyboardFocus == true")).firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10), "the composer has the keyboard")
        field.typeText("One\nTwo")
        XCTAssertEqual(field.value as? String, "One\nTwo", "the on-screen Return makes a new line")
        try app.typeKeyReachingPlain(XCUIKeyboardKey.return.rawValue, modifierFlags: .shift)
        try skipUnlessTheKeyReachedTheField(field, unchanged: "One\nTwo")
        field.typeText("Three")
        XCTAssertEqual(field.value as? String, "One\nTwo\nThree", "Shift-Return makes a new line")
        try app.typeKeyReachingPlain(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        let posted = NSPredicate(format: "value != %@", "One\nTwo\nThree")
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: posted, object: field)], timeout: 5), .completed,
                       "a hardware Return posts")
    }

    /// Report's note: typed into, it stays above the keyboard (the owner's rule: every field
    /// stays above the keyboard). On the iPhone SE it stayed under it (final batch, 2026-12-06).
    func testReportNoteStaysAboveTheKeyboard() throws {
        let app = XCUIApplication.introSeen()
        // The harness opens the report over the start page (its search keyboard goes as the
        // sheet comes).
        app.launchArguments += ["-PlainDesign", "safety:report", "-PlainDesignDelay", "1"]
        app.launch()
        let sheet = app.descendants(matching: .any)["reportSheet"].firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 20))
        pause(1)
        // The list makes the note's row only once it scrolls near (the accessibility sizes).
        let note = app.descendants(matching: .any)["report.note"].firstMatch
        for _ in 0..<8 where !(note.exists && note.isHittable) {
            sheet.swipeUp()
            pause(0.6)
        }
        XCTAssertTrue(note.exists, "the note is there")
        note.tap()
        // Long enough to wrap: the note grows a line under the keyboard unless it follows.
        note.typeText("They keep sending this after I asked them to stop, and then again this morning.")
        pause(2)
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.exists, "the keyboard is up")
        XCTAssertLessThanOrEqual(note.frame.maxY, keyboard.frame.minY + 1, "the note is above the keyboard: \(note.frame) over \(keyboard.frame)")
    }

    // MARK: Pieces

    /// The simulator on the test Macs can hand a typed hardware key to the app's window and to no
    /// text view while the on-screen keyboard is up (2026-12-05: Shift-Return reached Plain and
    /// changed nothing, with the key command and with a `pressesBegan` override alike): the
    /// hardware half can't be checked there, so it is skipped rather than failed.
    private func skipUnlessTheKeyReachedTheField(_ field: XCUIElement, unchanged: String) throws {
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        if field.value as? String == unchanged {
            throw XCTSkip("the simulator delivered the hardware Return to no text view")
        }
    }

    private func launchPassport(_ scene: String) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", scene]
        app.launch()
        return app
    }

    @discardableResult
    private func waitForFocus(_ element: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        let focused = NSPredicate(format: "hasKeyboardFocus == true")
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: focused, object: element)], timeout: timeout) == .completed
    }

    private func waitForGone(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let gone = NSPredicate(format: "exists == false")
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: gone, object: element)], timeout: timeout) == .completed
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
#endif
