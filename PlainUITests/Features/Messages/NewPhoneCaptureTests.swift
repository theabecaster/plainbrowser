import XCTest

/// A new phone setting up, on the Passport, the intro and the Messages list; New Message and New
/// Group; the way to a held key change; the pinned tiles' marks; Update Plain; the Name screen; and
/// Site Comments on a phone setting up. Debug builds only; it skips itself unless `PLAIN_CAPTURE=1`
/// reaches the runner. Run it through
/// `scripts/matrix.sh --rows 17,17-dark -only-testing:PlainUITests/NewPhoneCaptureTests`.
@MainActor
final class NewPhoneCaptureTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
    }

    /// The setup rows (publishing, waiting, the choice), Update Plain and the Name screen.
    func testCapture1Passport() throws {
        for scene in ["setup-publishing", "setup-waiting", "setup-missing", "update", "profile"] {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainPassport", scene]
            app.launch()
            pause(4)
            shot("np-passport-\(scene)")
            if scene == "update" {
                XCTAssertTrue(app.buttons["passportUpdate"].firstMatch.exists, "the line has its Update button")
            }
            if scene == "setup-missing" {
                // The ask's one action, and the line it confirms with.
                let fresh = app.buttons["passportStartFresh"].firstMatch
                XCTAssertTrue(fresh.waitFor(timeout: 5), "the ask has Start Fresh")
                XCTAssertTrue(fresh.isHittable, "Start Fresh is on screen without scrolling")
                fresh.tap()
                pause(1.5)
                shot("np-passport-setup-confirm")
            }
            app.terminate()
        }
    }

    /// On a new phone, and on a build the server refuses.
    func testCapture2Intro() throws {
        for scene in ["setup-waiting", "setup-missing", "update"] {
            let app = XCUIApplication.isolated()
            app.launchArguments += ["-PlainShowIntro", "-PlainIntroMessages", "-PlainIntroStart", "messages", "-PlainIntroPassport", scene]
            app.launch()
            // Setting up, the step has Continue alone; a refused build, Update Plain and Not Now.
            _ = app.buttons[scene == "update" ? "introNotNow" : "introMessagesContinue"].waitFor(timeout: 20)
            pause(3)
            shot("np-intro-\(scene)")
            if scene.hasPrefix("setup-") {
                XCTAssertTrue(app.descendants(matching: .any)["introMessagesSetup"].firstMatch.exists, "the step says where setup stands")
            }
            app.terminate()
        }
    }

    /// The wait with nothing yet, then the choice over what was restored.
    func testCapture3List() throws {
        for scenario in ["setup-waiting", "setup-missing", "setup-fresh"] {
            let app = launch(scenario: scenario, open: "list")
            XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30))
            pause(2)
            shot("np-list-\(scenario)")
            if scenario == "setup-fresh" {
                XCTAssertTrue(app.buttons["messages.setup.startFresh"].firstMatch.exists, "the ask has its one action on the list")
            }
            app.terminate()
        }
    }

    /// One tap opens the conversation; New Group picks several.
    func testCapture4NewMessage() throws {
        let app = launch(scenario: "standard", open: "list")
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30))
        // On the Duo's inner screen Messages is the side pane's: the button that is on screen.
        tapHittable(app.buttons.matching(identifier: "messages.new"))
        let people = app.descendants(matching: .any).matching(identifier: "messages.people.row")
        XCTAssertTrue(people.firstMatch.waitFor(timeout: 8))
        pause(1)
        shot("np-new-message")
        let newGroup = app.buttons["messages.people.newGroup"].firstMatch
        XCTAssertTrue(newGroup.exists, "New Group is offered")
        newGroup.tap()
        pause(1)
        shot("np-new-group")
        people.element(boundBy: 0).tap()
        pause(0.6)
        shot("np-new-group-one")
        XCTAssertFalse(app.buttons["messages.people.confirm"].firstMatch.isEnabled, "one person is not a group")
        people.element(boundBy: 1).tap()
        pause(0.8)
        shot("np-new-group-two")
        XCTAssertTrue(app.buttons["messages.people.confirm"].firstMatch.isEnabled)
        app.buttons["messages.people.back"].firstMatch.tap()
        pause(0.8)
        people.element(boundBy: 0).tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 10), "one tap opens it")
        pause(1.5)
        shot("np-new-message-opened")
        app.terminate()
    }

    /// The pinned tiles' marks, and "Not delivered to Leo · Review" taking the view to the row.
    func testCapture5KeyChange() throws {
        let app = launch(scenario: "keychange", open: "list")
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30))
        pause(2)
        shot("np-keychange-list")
        let rows = app.descendants(matching: .any).matching(identifier: "messages.row")
        // Leo's conversation: his message waits for his key change.
        tapHittable(rows.matching(NSPredicate(format: "label BEGINSWITH 'Leo'")))
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 10))
        pause(1.5)
        shot("np-keychange-review")
        app.terminate()
    }

    /// Signed in on a phone still setting up.
    func testCapture6SiteComments() throws {
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestComments", "setting-up", "-PlainTestCommentsHost", "nytimes.com", "-PlainTestCommentsOpen"]
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 20))
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 30))
        // By its words: the composer's own identifier covers what it holds.
        let finish = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", L("Finish Setting Up to Comment"))).firstMatch
        XCTAssertTrue(finish.waitFor(timeout: 15), "the composer offers the way to finish setting up")
        pause(1.5)
        shot("np-comments-setting-up")
        app.terminate()
    }

    /// The list and a chat while the history is on its way, twice so the spinner is seen to turn,
    /// then filled; and both with no connection.
    func testCapture7History() throws {
        for (scenario, open, screen) in [("history-list", "list", "messages.list"), ("history-chat", "conversation:0", "chat.conversation")] {
            let app = launch(scenario: scenario, open: open, more: ["-PlainFixtureHistoryAfter", "14"])
            XCTAssertTrue(app.descendants(matching: .any)[screen].firstMatch.waitFor(timeout: 30))
            let busy = app.descendants(matching: .any)["messages.busy"].firstMatch
            XCTAssertTrue(busy.waitFor(timeout: 5), "\(scenario): nothing says that it loads")
            shot("np-\(scenario)-1")
            pause(0.4)
            shot("np-\(scenario)-2")
            XCTAssertTrue(busy.waitForNonExistence(timeout: 20), "\(scenario): it still loads")
            pause(1.5)
            shot("np-\(scenario)-filled")
            app.terminate()
            let offline = launch(scenario: "\(scenario)-offline", open: open)
            XCTAssertTrue(offline.staticTexts["messages.historyHeld"].firstMatch.waitFor(timeout: 30))
            pause(1)
            shot("np-\(scenario)-offline")
            offline.terminate()
        }
    }

    // MARK: Pieces

    /// A hidden copy of Messages may hold the same names.
    private func tapHittable(_ query: XCUIElementQuery) {
        _ = query.firstMatch.waitFor(timeout: 10)
        // The pane slides in after launch: wait until one copy can take the tap.
        var element: XCUIElement?
        for _ in 0..<20 {
            element = query.allElementsBoundByIndex.first { $0.isHittable }
            if element != nil { break }
            pause(0.5)
        }
        (element ?? query.firstMatch).tap()
    }

    private func launch(scenario: String, open: String?, more: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", scenario] + more
        if let open { app.launchArguments += ["-PlainMessagesOpen", open, "-PlainNoLaunchSearch"] }
        app.launch()
        return app
    }

    private func shot(_ name: String) {
        for screen in XCUIScreen.screens {
            let image = screen.screenshot()
            let size = image.image.size
            let suffix = XCUIScreen.screens.count > 1 ? "-\(Int(size.width))x\(Int(size.height))" : ""
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = "\(name)\(suffix)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
