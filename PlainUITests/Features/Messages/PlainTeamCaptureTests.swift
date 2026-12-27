import XCTest

/// Captures of Plain Team's chat (docs/research/team-friend-design.md §2): the chat with every
/// answer state, the report editor, an AI answer, Info, the device card and its
/// capsule, and the frame strips of an answer and its card arriving and of the device card's
/// arrival and Share (normal motion and Reduce Motion). Debug builds; skips itself unless `PLAIN_CAPTURE=1`. Run it with
/// `scripts/matrix.sh --rows se,17,max,duo-outer,duo-inner,ipad-mini,17-dark,17-ax3
/// -only-testing:PlainUITests/PlainTeamCaptureTests`.
@MainActor
final class PlainTeamCaptureTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        server = try startTestServer()
    }

    /// Plain Team's picture, the app icon in use (owner, 2026-12-16): its list row beside the round
    /// faces of friends, the chat's header, and Info.
    func testCapture0Avatar() throws {
        let app = launch("team")
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        XCTAssertTrue(list.waitFor(timeout: 30), "the list shows")
        pause(1.5)
        shot("team-avatar-list")
        openPlainTeam(app)
        pause(1.5)
        shot("team-avatar-chat")
        let title = app.descendants(matching: .any).matching(identifier: "chat.title").firstMatch
        XCTAssertTrue(title.waitFor(timeout: 5), "the chat's title")
        title.tap()
        pause(1.5)
        shot("team-avatar-info")
        app.terminate()
    }

    /// Plain Team's picture is the icon iOS draws on the Home Screen: for Dawn, then Night after
    /// Settings > App Icon changed it, the Home Screen's icon and the list's Plain Team row, side
    /// by side for review. It changes the real Home Screen icon (`-PlainRealAppIcon`, simulator
    /// only), and leaves Dawn. Not on the Duo: its Home press does not reach the Home Screen.
    func testCapture0AvatarMatchesHomeScreenIcon() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("never on a device: it changes the owner's Home Screen icon")
        #else
        try XCTSkipIf(isDuoDevice, "Duo simulator Home press does not reach the Home Screen")
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for choice in ["Dawn", "Night"] {
            pickIcon(choice)
            XCUIDevice.shared.press(.home)
            pause(1.5)
            let icon = springboard.icons["Plain"]
            for _ in 0..<4 where !(icon.exists && icon.isHittable) {
                springboard.swipeLeft()
                pause(0.8)
            }
            XCTAssertTrue(icon.waitFor(timeout: 5), "Plain is on the Home Screen")
            attach("team-icon-\(choice)-home", icon.screenshot())
            let app = launch("team", extra: [Self.realIcon])
            let list = app.descendants(matching: .any)["messages.list"].firstMatch
            XCTAssertTrue(list.waitFor(timeout: 30), "the list shows")
            pause(1.5)
            let row = app.descendants(matching: .any)
                .matching(NSPredicate(format: "(identifier == 'messages.pinned' OR identifier == 'messages.row') AND label BEGINSWITH 'Plain Team'"))
                .firstMatch
            XCTAssertTrue(row.waitFor(timeout: 5), "Plain Team is in the list")
            attach("team-icon-\(choice)-row", row.screenshot())
            app.terminate()
        }
        pickIcon("Dawn")
        #endif
    }

    /// `AppIcons.realIconArgument`.
    private static let realIcon = "-PlainRealAppIcon"

    /// Settings > App Icon picks `choice`, as a person would, and the system's alert is answered.
    private func pickIcon(_ choice: String) {
        let app = XCUIApplication.introSeen()
        app.launchArguments += [Self.realIcon, "-PlainOpen", "http://" + server.address("/article")]
        app.launch()
        let cancel = app.buttons["search.cancel"].firstMatch
        if cancel.waitFor(timeout: 5), cancel.isHittable { cancel.tap(); pause(1) }
        XCTAssertTrue(app.buttons["more"].waitFor(timeout: 5))
        app.buttons["more"].tap()
        let settings = app.buttons["menu.settings"]
        XCTAssertTrue(settings.waitFor(timeout: 3))
        settings.tap()
        let entry = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("App Icon"))).firstMatch
        XCTAssertTrue(entry.waitFor(timeout: 3))
        entry.tap()
        pause(1.2)
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "\(choice):")).firstMatch
        XCTAssertTrue(row.waitFor(timeout: 3), "\(choice) is a choice")
        if !row.isSelected {
            row.tap()
            let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            for source in [app, springboard] {
                let ok = source.alerts.firstMatch.buttons.firstMatch
                if ok.waitFor(timeout: 3) {
                    ok.tap()
                    break
                }
            }
            pause(1)
        }
        app.terminate()
    }

    private func attach(_ name: String, _ screenshot: XCUIScreenshot) {
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// The chat at its newest, its top (the welcome), and the report editor.
    func testCapture1Chat() throws {
        let app = launch("team")
        openPlainTeam(app)
        pause(1.5)
        shot("team-chat")
        app.descendants(matching: .any)["chat.messages"].firstMatch.swipeDown(velocity: .fast)
        pause(1)
        shot("team-chat-top")
        app.descendants(matching: .any)["chat.messages"].firstMatch.swipeUp(velocity: .fast)
        pause(1)
        let edit = app.buttons["team.report.edit"].firstMatch
        if edit.waitFor(timeout: 5), edit.isHittable {
            edit.tap()
            pause(1.5)
            shot("team-report-edit")
        }
        app.terminate()
    }

    /// The AI card at the first question (team-ai-consent, 2026-12-20), Allow, the AI's answer under
    /// the folded line, and Info with no AI switch.
    func testCapture2AIAnswer() throws {
        let app = launch("team-ai")
        openPlainTeam(app)
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.tap()
        field.typeText("where do I keep my cards")
        app.buttons["chat.composer.send"].firstMatch.tap()
        let allow = app.buttons["team.ai.allow"].firstMatch
        XCTAssertTrue(allow.waitFor(timeout: 8), "the AI card")
        pause(1)
        shot("team-ai-card")
        allow.tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "That's AutoFill.")).firstMatch
            .waitFor(timeout: 8), "the AI's answer")
        pause(1)
        shot("team-cloud-answer")
        let title = app.descendants(matching: .any).matching(identifier: "chat.title").firstMatch
        if title.waitFor(timeout: 5) {
            title.tap()
            pause(1.5)
            // The help chat's gallery has one kind, Links, and none of it: no switcher, no
            // heading, no empty line (design lead, 2026-12-15).
            XCTAssertFalse(app.segmentedControls["chat.gallery.tabs"].firstMatch.exists, "no switcher")
            XCTAssertFalse(app.descendants(matching: .any)["chat.gallery.heading"].firstMatch.exists, "no heading")
            XCTAssertFalse(app.descendants(matching: .any)["chat.info.aiAnswers"].firstMatch.exists, "no AI switch: the line in the chat is the way")
            shot("team-info")
        }
        app.terminate()
    }

    /// Info on the help chat once Plain Team sent a link: the Links heading over it, no switcher.
    func testCapture2InfoWithLinks() throws {
        let app = launch("team-ai", extra: ["-PlainFixtureTeamLink", "-PlainFixtureTeamAccountChoice", "yes"])
        openPlainTeam(app)
        let title = app.descendants(matching: .any).matching(identifier: "chat.title").firstMatch
        XCTAssertTrue(title.waitFor(timeout: 5), "the chat's title")
        title.tap()
        pause(1.5)
        XCTAssertTrue(app.descendants(matching: .any)["chat.gallery.heading"].firstMatch.waitFor(timeout: 5), "the Links heading")
        XCTAssertFalse(app.segmentedControls["chat.gallery.tabs"].firstMatch.exists, "no switcher")
        shot("team-info-links")
        app.terminate()
    }

    /// The frame strip: a question, then its answer and card arriving together, at a quarter speed.
    /// The answer waits 2.5 s (`-PlainTeamAnswerDelay`): the send's tap returns only once the
    /// app is idle, so an answer that came with the question had landed before the first frame.
    func testCapture3AnswerArriving() throws {
        let app = launch("team", extra: ["-PlainAnimationSpeed", "0.25", "-PlainTeamAnswerDelay", "2.5"])
        openPlainTeam(app)
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.tap()
        field.typeText("can I save my credit card")
        pause(0.5)
        app.buttons["chat.composer.send"].firstMatch.tap()
        let start = Date()
        var index = 0
        while Date().timeIntervalSince(start) < 5 {
            shot(String(format: "team-arrive-%02d", index))
            index += 1
        }
        app.terminate()
    }

    /// The device card (docs/research/team-assistant-next.md §2): the card as it arrives, then
    /// folded to "Shared"; an earlier ask answered Not Now sits above as "Not shared".
    func testCapture4DeviceCard() throws {
        let app = launch("team-device")
        openPlainTeam(app)
        askDevice(app)
        let share = app.buttons["team.device.share"].firstMatch
        XCTAssertTrue(share.waitFor(timeout: 5), "the device card")
        pause(1)
        shot("team-device-card")
        share.tap()
        pause(2.5)
        shot("team-device-shared")
        app.terminate()
    }

    /// Frame strips at a quarter speed: the device card arriving, then Share folding it, in normal
    /// motion and in Reduce Motion (`-PlainReduceMotion`, the app's stand-in for the setting).
    func testCapture5DeviceStrips() throws {
        for (motion, extra) in [("motion", [String]()), ("reduce", ["-PlainReduceMotion"])] {
            let app = launch("team-device", extra: ["-PlainAnimationSpeed", "0.25"] + extra)
            openPlainTeam(app)
            askDevice(app)
            // The fixture answers 1.2 s after the question goes (`FixtureTeamTransport`).
            strip("team-device-arrive-\(motion)", seconds: 4)
            let share = app.buttons["team.device.share"].firstMatch
            XCTAssertTrue(share.waitFor(timeout: 5), "the device card")
            pause(1)
            share.tap()
            strip("team-device-share-\(motion)", seconds: 4)
            app.terminate()
        }
    }

    private func askDevice(_ app: XCUIApplication) {
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.tap()
        field.typeText("can I save my card on this version")
        pause(0.5)
        app.buttons["chat.composer.send"].firstMatch.tap()
    }

    /// Shots as fast as the screen gives them, for `seconds`.
    private func strip(_ name: String, seconds: TimeInterval) {
        let start = Date()
        var index = 0
        while Date().timeIntervalSince(start) < seconds {
            shot(String(format: "%@-%02d", name, index))
            index += 1
        }
    }

    private func launch(_ scenario: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        // A page open at launch: with no tab, a launch dives into search, and on the Duo's inner
        // screen that search came up over the pane after every try to put it away.
        app.launchArguments += ["-PlainMessagesDesign", scenario, "-PlainMessagesOpen", "list", "-PlainOpen", "http://" + server.address("/article")] + extra
        app.launch()
        let cancel = app.buttons["search.cancel"].firstMatch
        if cancel.waitFor(timeout: 5), cancel.isHittable { cancel.tap(); pause(1) }
        return app
    }

    private func openPlainTeam(_ app: XCUIApplication) {
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        XCTAssertTrue(list.waitFor(timeout: 30), "the list shows")
        pause(1)
        // Wide windows open with the search field up: put it away first.
        for _ in 0..<2 where app.keyboards.firstMatch.exists || app.buttons["search.cancel"].exists || app.buttons["search.close"].exists {
            app.closeSearchSheet()
            pause(1)
        }
        let rows = app.descendants(matching: .any)
            .matching(NSPredicate(format: "(identifier == 'messages.pinned' OR identifier == 'messages.row') AND label BEGINSWITH 'Plain Team'"))
        // At the largest text sizes the row is further down.
        for _ in 0..<6 where !rows.firstMatch.exists { list.swipeUp() }
        XCTAssertTrue(rows.firstMatch.waitFor(timeout: 5), "Plain Team is in the list")
        // Beside the page the launch search can come up late, and then the row's tap only ends
        // it: put it away and tap again, up to three times.
        let conversation = app.descendants(matching: .any)["chat.conversation"].firstMatch
        for _ in 0..<3 where !conversation.exists {
            let cancel = app.buttons["search.cancel"].firstMatch
            if cancel.exists, cancel.isHittable { cancel.tap(); pause(1) }
            for _ in 0..<10 {
                if let row = rows.allElementsBoundByIndex.first(where: { $0.isHittable }) {
                    row.tap()
                    break
                }
                list.swipeUp()
                pause(0.5)
            }
            _ = conversation.waitFor(timeout: 5)
        }
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 10), "the chat opens")
    }

    private func shot(_ name: String) { attachEveryScreen(name) }
}
