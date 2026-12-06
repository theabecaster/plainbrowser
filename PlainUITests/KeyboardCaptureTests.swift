#if DEBUG
import XCTest

/// Every Messages and sign-in text field with the keyboard up, in every state that adds lines
/// (errors, the typo suggestion, resend, the counter), for the keyboard layout pass on every
/// matrix row (docs/device-matrix.md). Debug builds only (the scenes are Debug hooks); it skips
/// itself unless `PLAIN_CAPTURE=1` reaches the runner. Run it through
/// `scripts/matrix.sh --rows se,duo-outer -only-testing:PlainUITests/KeyboardCaptureTests`.
/// `PLAIN_KEYBOARD_SCENES` (comma separated shot names) narrows a run.
@MainActor
final class KeyboardCaptureTests: XCTestCase {
    private static let signInScenes = ["email", "email-typo", "email-code", "email-wrong", "email-late", "email-retry", "handle", "handle-taken", "name"]

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        executionTimeAllowance = 900
    }

    /// Onboarding's Messages step: each part of the sign-in, keyboard up.
    func testKeyboard1Intro() throws {
        for scene in Self.signInScenes where wanted("kb-intro-\(scene)") {
            let app = XCUIApplication.isolated()
            app.launchArguments += ["-PlainShowIntro", "-PlainIntroMessages", "-PlainIntroStart", "messages", "-PlainIntroPassport", scene]
            app.launch()
            _ = app.buttons["introNotNow"].waitForExistence(timeout: 20)
            pause(4)
            shot("kb-intro-\(scene)")
            app.terminate()
        }
    }

    /// The update intro's Messages slide: the same form on the update's page.
    func testKeyboard2UpdateIntro() throws {
        for scene in ["email-typo", "email-late", "handle-taken"] where wanted("kb-update-\(scene)") {
            let app = XCUIApplication.isolated()
            app.launchArguments += ["-PlainIntroSeen", "YES", "-PlainShowUpdateIntro", "-PlainIntroPassport", scene]
            app.launch()
            _ = app.staticTexts["updateIntroNewInPlain"].waitForExistence(timeout: 20)
            pause(4)
            shot("kb-update-\(scene)")
            app.terminate()
        }
    }

    /// The Passport sheet's one-page sign-in.
    func testKeyboard3Sheet() throws {
        for scene in Self.signInScenes where wanted("kb-sheet-\(scene)") {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainPassport", scene]
            app.launch()
            pause(4.5)
            shot("kb-sheet-\(scene)")
            app.terminate()
        }
    }

    /// The Passport home: the profile's name, and Add a Friend's search.
    func testKeyboard4PassportHome() throws {
        if wanted("kb-profile-name") {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainPassport", "profile"]
            app.launch()
            let field = app.textFields["profileName"].firstMatch
            if field.waitForExistence(timeout: 15) {
                field.tap()
                pause(1.5)
            }
            shot("kb-profile-name")
            app.terminate()
        }
        if wanted("kb-add-friend") {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainPassport", "add"]
            app.launch()
            let field = app.textFields["addFriendHandle"].firstMatch
            if field.waitForExistence(timeout: 15) {
                field.tap()
                field.typeText("ben")
                pause(1.5)
            }
            shot("kb-add-friend")
            app.terminate()
        }
    }

    /// The chat composer: empty, replying, editing, near and over the limit, and a group's name.
    func testKeyboard5Chat() throws {
        if wanted("kb-chat-empty") || wanted("kb-chat-reply") || wanted("kb-chat-edit") || wanted("kb-group-name") {
            let app = launchMessages("standard", open: "list")
            let pinned = app.descendants(matching: .any).matching(identifier: "messages.pinned")
            XCTAssertTrue(pinned.firstMatch.waitForExistence(timeout: 30), "the list shows")
            pause(1)
            pinned.element(boundBy: 0).tap()
            let field = app.textViews["chat.composer.field"].firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            pause(1)
            field.tap()
            pause(1.5)
            shot("kb-chat-empty")
            // Reply and edit come from the menu on the last own message.
            for (action, name) in [("chat.menu.reply", "kb-chat-reply"), ("chat.menu.edit", "kb-chat-edit")] {
                let own = app.descendants(matching: .any).matching(identifier: "chat.bubble.own").allElementsBoundByIndex.last
                guard let own, own.exists else { continue }
                own.coordinate(withNormalizedOffset: CGVector(dx: 0.86, dy: 0.5)).press(forDuration: 1.0)
                let button = app.buttons[action].firstMatch
                if button.waitForExistence(timeout: 5) {
                    button.tap()
                    pause(1.5)
                    if !app.keyboards.firstMatch.exists { field.tap(); pause(1) }
                    shot(name)
                }
                let close = app.buttons["chat.composer.context.close"].firstMatch
                if close.exists, close.isHittable { close.tap(); pause(0.6) }
            }
            if wanted("kb-group-name") {
                app.buttons["chat.back"].firstMatch.tap()
                pause(1)
                pinned.element(boundBy: 1).tap()
                pause(1.5)
                app.descendants(matching: .any)["chat.title"].firstMatch.tap()
                let name = app.textFields["chat.info.name"].firstMatch
                if name.waitForExistence(timeout: 8) {
                    name.tap()
                    pause(1.5)
                }
                shot("kb-group-name")
            }
            app.terminate()
        }
        for (title, name) in [("Leo Park", "kb-chat-near-limit"), ("Dad", "kb-chat-over-limit")] where wanted(name) {
            let app = launchMessages("delivery", open: "list")
            XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitForExistence(timeout: 30))
            pause(1.5)
            let cancel = app.buttons["Cancel"].firstMatch
            if cancel.exists, cancel.isHittable { cancel.tap(); pause(1) }
            let row = app.descendants(matching: .any).matching(identifier: "messages.row")
                .matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
            for _ in 0..<4 where !row.isHittable {
                app.descendants(matching: .any)["messages.list"].firstMatch.swipeUp()
                pause(0.5)
            }
            if row.waitForExistence(timeout: 10) {
                row.tap()
                pause(1.5)
                app.textViews["chat.composer.field"].firstMatch.tap()
                pause(1.5)
            }
            shot(name)
            app.terminate()
        }
    }

    /// Report's note.
    func testKeyboard6Report() throws {
        guard wanted("kb-report") else { return }
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainDesign", "safety:report", "-PlainDesignDelay", "1"]
        app.launch()
        let note = app.descendants(matching: .any)["report.note"].firstMatch
        if note.waitForExistence(timeout: 20) {
            pause(1)
            note.tap()
            note.typeText("They keep sending this after I asked them to stop.")
            pause(1.5)
        }
        shot("kb-report")
        app.terminate()
    }

    /// Site Comments' composer, replying, its counter and limit, and its report's note.
    func testKeyboard7SiteComments() throws {
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        for state in ["replying", "counter", "over-limit", "report"] where wanted("kb-comments-\(state)") {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainTestComments", state, "-PlainTestCommentsHost", "nytimes.com", "-PlainTestCommentsTintHold", "30", "-PlainTestCommentsOpen"]
            app.launch()
            let field = app.textFields["searchField"]
            XCTAssertTrue(field.waitForExistence(timeout: 20))
            field.typeText(server.address("/long") + "\n")
            _ = app.webViews.staticTexts["Long Read"].waitForExistence(timeout: 30)
            pause(4)
            if state == "report" {
                let note = app.descendants(matching: .any)["siteCommentReport.note"].firstMatch
                if note.waitForExistence(timeout: 10) {
                    note.tap()
                    pause(1.5)
                }
            } else if !app.keyboards.firstMatch.exists {
                let composer = app.textViews.firstMatch
                if composer.exists { composer.tap(); pause(1.5) }
            }
            shot("kb-comments-\(state)")
            app.terminate()
        }
    }

    /// The address field while Messages shares the screen (the side pane on a wide window).
    func testKeyboard8AddressBesideMessages() throws {
        guard wanted("kb-address-messages") else { return }
        let app = launchMessages("standard", open: "list")
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitForExistence(timeout: 30))
        pause(1.5)
        let pane = app.descendants(matching: .any)["sidePane"].firstMatch
        guard pane.exists else {
            app.terminate()
            return
        }
        let field = app.textFields["searchField"].firstMatch
        if field.exists, field.isHittable {
            field.tap()
        } else {
            app.descendants(matching: .any)["addressPill"].firstMatch.tap()
        }
        pause(1.5)
        shot("kb-address-messages")
        app.terminate()
    }

    // MARK: Pieces

    private func launchMessages(_ scenario: String, open: String) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", scenario, "-PlainMessagesOpen", open]
        app.launch()
        return app
    }

    private func wanted(_ name: String) -> Bool {
        let picked = ProcessInfo.processInfo.environment["PLAIN_KEYBOARD_SCENES"] ?? ""
        return picked.isEmpty || picked.split(separator: ",").contains { name.hasPrefix($0) }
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
#endif
