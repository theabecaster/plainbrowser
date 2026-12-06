import XCTest

/// Captures for round 2's package 4 (docs/research/messages-review-2026-12-06.md §7): a new phone
/// setting up, on the Passport, the intro and the Messages list; New Message's one-tap routing
/// and New Group; the way to a held key change; the pinned tiles' marks; Update Plain; the Name
/// screen; and Site Comments on a phone setting up. Debug builds only; it skips itself unless
/// `PLAIN_CAPTURE=1` reaches the runner. Run it through
/// `scripts/matrix.sh --rows 17,17-dark -only-testing:PlainUITests/NewPhoneCaptureTests`.
@MainActor
final class NewPhoneCaptureTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
    }

    /// The Passport's setup rows (publishing, waiting, the choice), Update Plain and the Name screen.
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
            app.terminate()
        }
    }

    /// The intro's Messages step on a new phone, and on a build the server refuses.
    func testCapture2Intro() throws {
        for scene in ["setup-waiting", "setup-missing", "update"] {
            let app = XCUIApplication.isolated()
            app.launchArguments += ["-PlainShowIntro", "-PlainIntroMessages", "-PlainIntroStart", "messages", "-PlainIntroPassport", scene]
            app.launch()
            _ = app.buttons["introNotNow"].waitForExistence(timeout: 20)
            pause(3)
            shot("np-intro-\(scene)")
            if scene.hasPrefix("setup-") {
                XCTAssertTrue(app.descendants(matching: .any)["introMessagesSetup"].firstMatch.exists, "the step says where setup stands")
            }
            app.terminate()
        }
    }

    /// The Messages list on a new phone: the wait with nothing yet, then the choice over what
    /// was restored.
    func testCapture3List() throws {
        for scenario in ["setup-waiting", "setup-missing"] {
            let app = launch(scenario: scenario, open: "list")
            XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitForExistence(timeout: 30))
            pause(2)
            shot("np-list-\(scenario)")
            app.terminate()
        }
    }

    /// New Message: one tap opens the conversation; New Group picks several.
    func testCapture4NewMessage() throws {
        let app = launch(scenario: "standard", open: "list")
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitForExistence(timeout: 30))
        app.buttons["messages.new"].firstMatch.tap()
        let people = app.descendants(matching: .any).matching(identifier: "messages.people.row")
        XCTAssertTrue(people.firstMatch.waitForExistence(timeout: 8))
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
        // Back to New Message: one tap opens the conversation.
        app.buttons["messages.people.back"].firstMatch.tap()
        pause(0.8)
        people.element(boundBy: 0).tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitForExistence(timeout: 10), "one tap opens it")
        pause(1.5)
        shot("np-new-message-opened")
        app.terminate()
    }

    /// Key changes: the pinned tiles' marks, and "Not delivered to Leo · Review" taking the view
    /// to the row.
    func testCapture5KeyChange() throws {
        let app = launch(scenario: "keychange", open: "list")
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitForExistence(timeout: 30))
        pause(2)
        shot("np-keychange-list")
        let rows = app.descendants(matching: .any).matching(identifier: "messages.row")
        let club = rows.containing(NSPredicate(format: "label CONTAINS 'Run club'")).firstMatch
        if club.exists { club.tap() } else if rows.firstMatch.exists { rows.firstMatch.tap() }
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitForExistence(timeout: 10))
        pause(1.5)
        shot("np-keychange-review")
        app.terminate()
    }

    /// Site Comments, signed in on a phone still setting up.
    func testCapture6SiteComments() throws {
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestComments", "setting-up", "-PlainTestCommentsHost", "nytimes.com", "-PlainTestCommentsOpen"]
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitForExistence(timeout: 20))
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitForExistence(timeout: 30))
        XCTAssertTrue(app.descendants(matching: .any)["siteComments.notice"].firstMatch.waitForExistence(timeout: 15))
        pause(1.5)
        shot("np-comments-setting-up")
        app.terminate()
    }

    // MARK: Pieces

    private func launch(scenario: String, open: String?) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", scenario]
        if let open { app.launchArguments += ["-PlainMessagesOpen", open] }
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
