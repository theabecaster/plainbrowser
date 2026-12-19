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
            _ = app.buttons["introNotNow"].waitFor(timeout: 20)
            pause(4)
            shot("kb-intro-\(scene)", app)
            app.terminate()
        }
    }

    /// The Messages slide under the update intro's flavor (a fixture since Packages replaced
    /// Messages' intro): the same form on the update's page.
    func testKeyboard2UpdateIntro() throws {
        for scene in ["email-typo", "email-late", "handle-taken"] where wanted("kb-update-\(scene)") {
            let app = XCUIApplication.isolated()
            app.launchArguments += [
                "-PlainIntroSeen", "YES", "-PlainShowUpdateIntro", "-PlainSplash", "-PlainUpdateIntroFixture", "messages",
                "-PlainIntroPassport", scene,
            ]
            app.launch()
            _ = app.staticTexts["updateIntroNewInPlain"].waitFor(timeout: 20)
            pause(4)
            shot("kb-update-\(scene)", app)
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
            shot("kb-sheet-\(scene)", app)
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
            if field.waitFor(timeout: 15) {
                field.tap()
                pause(1.5)
            }
            shot("kb-profile-name", app)
            app.terminate()
        }
        if wanted("kb-add-friend") {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainPassport", "add"]
            app.launch()
            let field = app.textFields["addFriends.field"].firstMatch
            if field.waitFor(timeout: 15) {
                XCTAssertTrue(waitForPassportPresented(app), "the Passport is up")
                XCTAssertTrue(field.tapToFocus(), "the field takes the keyboard")
                field.typeText("ben")
                pause(1.5)
            }
            shot("kb-add-friend", app)
            app.terminate()
        }
    }

    /// The chat composer: empty, replying, editing, near and over the limit, and a group's name.
    func testKeyboard5Chat() throws {
        // Reply on Ana's last own message, Edit on Run club's (the group's last word is the
        // user's and minutes old, so its menu offers Edit). Each raises the keyboard itself.
        for (title, action, name) in [("Ana Reyes", "chat.menu.reply", "kb-chat-reply"), ("Run club", "chat.menu.edit", "kb-chat-edit")]
        where wanted(name) || (name == "kb-chat-reply" && wanted("kb-chat-empty")) {
            let app = launchMessages("standard", open: "list")
            XCTAssertTrue(open(title, in: app), "\(title)'s conversation opens")
            let field = app.textViews["chat.composer.field"].firstMatch
            XCTAssertTrue(field.waitFor(timeout: 10))
            pause(1)
            if wanted(name), app.openOwnMessageMenu(showing: action) {
                app.descendants(matching: .any)[action].firstMatch.tap()
                pause(1.5)
                if !app.keyboards.firstMatch.exists { field.tap(); pause(1) }
                shot(name, app)
            }
            if name == "kb-chat-reply", wanted("kb-chat-empty") {
                let close = app.buttons["chat.composer.context.close"].firstMatch
                if close.exists, close.isHittable { close.tap(); pause(0.6) }
                if !app.keyboards.firstMatch.exists { field.tap() }
                pause(1.5)
                shot("kb-chat-empty", app)
            }
            app.terminate()
        }
        if wanted("kb-group-name") {
            let app = launchMessages("standard", open: "list")
            XCTAssertTrue(open("Run club", in: app), "the group opens")
            pause(1.5)
            app.descendants(matching: .any)["chat.title"].firstMatch.tap()
            let name = app.textFields["chat.info.name"].firstMatch
            if name.waitFor(timeout: 8) {
                name.tap()
                pause(1.5)
            }
            shot("kb-group-name", app)
            app.terminate()
        }
        for (title, name) in [("Leo Park", "kb-chat-near-limit"), ("Dad", "kb-chat-over-limit")] where wanted(name) {
            let app = launchMessages("delivery", open: "list")
            XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30))
            pause(1.5)
            let cancel = app.buttons["Cancel"].firstMatch
            if cancel.exists, cancel.isHittable { cancel.tap(); pause(1) }
            let row = app.descendants(matching: .any).matching(identifier: "messages.row")
                .matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
            for _ in 0..<4 where !row.isHittable {
                app.descendants(matching: .any)["messages.list"].firstMatch.swipeUp()
                pause(0.5)
            }
            if row.waitFor(timeout: 10) {
                row.tap()
                pause(1.5)
                app.textViews["chat.composer.field"].firstMatch.tap()
                pause(1.5)
            }
            shot(name, app)
            app.terminate()
        }
    }

    /// Report's note.
    func testKeyboard6Report() throws {
        guard wanted("kb-report") else { return }
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainDesign", "safety:report", "-PlainDesignDelay", "1"]
        app.launch()
        let sheet = app.descendants(matching: .any)["reportSheet"].firstMatch
        let note = app.descendants(matching: .any)["report.note"].firstMatch
        if sheet.waitFor(timeout: 20) {
            pause(1)
            // The note is a scroll away, as a person would reach it; at the accessibility sizes
            // the list makes its row only once it scrolls near.
            for _ in 0..<8 where !(note.exists && note.isHittable) {
                sheet.swipeUp()
                pause(0.6)
            }
            note.tap()
            note.typeText("They keep sending this after I asked them to stop.")
            pause(1.5)
        }
        shot("kb-report", app)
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
            XCTAssertTrue(field.waitFor(timeout: 20))
            field.typeText(server.address("/long") + "\n")
            _ = app.webViews.staticTexts["Long Read"].waitFor(timeout: 30)
            pause(4)
            if state == "report" {
                let note = app.descendants(matching: .any)["siteCommentReport.note"].firstMatch
                if note.waitFor(timeout: 10) {
                    note.tap()
                    pause(1.5)
                }
            } else if !app.keyboards.firstMatch.exists {
                let composer = app.textViews.firstMatch
                if composer.exists { composer.tap(); pause(1.5) }
            }
            shot("kb-comments-\(state)", app)
            app.terminate()
        }
    }

    /// The address field while Messages shares the screen (the side pane on a wide window).
    func testKeyboard8AddressBesideMessages() throws {
        guard wanted("kb-address-messages") else { return }
        let app = launchMessages("standard", open: "list")
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30))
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
        shot("kb-address-messages", app)
        app.terminate()
    }

    /// New Message's search with a name typed, and New Group's name with two people picked.
    func testKeyboard9NewMessage() throws {
        guard wanted("kb-new-message") || wanted("kb-new-group") else { return }
        let app = launchMessages("standard", open: "list")
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30))
        pause(1)
        // Beside the page the launch's search takes the first tap: Cancel first (a hardware
        // keyboard leaves no on-screen keyboard to find).
        let cancel = app.buttons["search.cancel"].firstMatch
        if app.keyboards.firstMatch.exists || (cancel.exists && cancel.isHittable) {
            app.closeSearchSheet()
            pause(1)
        }
        // On the Duo's inner screen Messages is the side pane's: the button that is on screen.
        let new = app.buttons.matching(identifier: "messages.new")
        _ = new.firstMatch.waitFor(timeout: 10)
        var button: XCUIElement?
        for _ in 0..<20 {
            button = new.allElementsBoundByIndex.first { $0.isHittable }
            if button != nil { break }
            pause(0.5)
        }
        (button ?? new.firstMatch).tap()
        let people = app.descendants(matching: .any).matching(identifier: "messages.people.row")
        XCTAssertTrue(people.firstMatch.waitFor(timeout: 8))
        pause(1)
        if wanted("kb-new-message") {
            // A search field (its trait), not a text field.
            let search = app.descendants(matching: .any)["messages.people.search"].firstMatch
            if search.waitFor(timeout: 5) {
                search.tap()
                search.typeText("a")
                pause(1.5)
            }
            shot("kb-new-message", app)
            // The search empty again: New Group shows only over the whole list.
            if search.exists, search.hasKeyboardFocus { search.typeText(XCUIKeyboardKey.delete.rawValue) }
            pause(0.6)
        }
        if wanted("kb-new-group") {
            let newGroup = app.buttons["messages.people.newGroup"].firstMatch
            if newGroup.waitFor(timeout: 5) { newGroup.tap() }
            pause(0.8)
            people.element(boundBy: 0).tap()
            people.element(boundBy: 1).tap()
            pause(0.6)
            let name = app.textFields["messages.people.groupName"].firstMatch
            // At the accessibility sizes the picks scroll the name away: back up to it, with the
            // search's keyboard put away first, so the name takes the keyboard.
            if app.keyboards.firstMatch.exists, let first = people.allElementsBoundByIndex.first(where: { $0.isHittable }) {
                first.swipeDown()
                pause(0.6)
            }
            for _ in 0..<4 where !(name.exists && name.isHittable) {
                // A row in view, else the sheet's middle: after the first swipe the first row can
                // be out of the list's tree, and a swipe on it failed the test (iPhone SE).
                let row = people.allElementsBoundByIndex.first { $0.exists && !$0.frame.isEmpty && $0.isHittable }
                if let row {
                    row.swipeDown()
                } else {
                    app.windowPoint(CGVector(dx: 0.5, dy: 0.45)).press(forDuration: 0.05, thenDragTo: app.windowPoint(CGVector(dx: 0.5, dy: 0.8)))
                }
                pause(0.6)
            }
            if name.waitFor(timeout: 5) {
                name.tap()
                name.typeText("Run club")
                pause(1.5)
            }
            shot("kb-new-group", app)
        }
        app.terminate()
    }

    // MARK: Pieces

    private func launchMessages(_ scenario: String, open: String) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", scenario, "-PlainMessagesOpen", open]
        app.launch()
        return app
    }

    /// Opens the conversation titled `title` from the list (pinned or a row).
    private func open(_ title: String, in app: XCUIApplication) -> Bool {
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        guard list.waitFor(timeout: 30) else { return false }
        pause(1)
        // On a wide window the start page's search can hold the keyboard over the pane.
        if app.keyboards.firstMatch.exists {
            app.closeSearchSheet()
            pause(1)
        }
        let match = NSPredicate(format: "label BEGINSWITH %@", title)
        let pinned = app.descendants(matching: .any).matching(identifier: "messages.pinned").matching(match).firstMatch
        let row = app.descendants(matching: .any).matching(identifier: "messages.row").matching(match).firstMatch
        for _ in 0..<4 where !(pinned.exists && pinned.isHittable) && !(row.exists && row.isHittable) {
            list.swipeUp()
            pause(0.5)
        }
        if pinned.exists, pinned.isHittable { pinned.tap() } else if row.exists { row.tap() } else { return false }
        return app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 10)
    }

    private func wanted(_ name: String) -> Bool {
        let picked = ProcessInfo.processInfo.environment["PLAIN_KEYBOARD_SCENES"] ?? ""
        return picked.isEmpty || picked.split(separator: ",").contains { name.hasPrefix($0) }
    }

    private func shot(_ name: String, _ app: XCUIApplication) {
        // A new simulator's first keyboard shows its slide-to-type introduction over the keys.
        let slide = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Speed up your typing")).firstMatch
        // Its Continue has no identifier (the profile's own Continue has one).
        let close = app.buttons.matching(NSPredicate(format: "label == %@ AND identifier == %@", "Continue", "")).firstMatch
        if slide.exists, close.exists {
            close.tap()
            pause(1)
        }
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
