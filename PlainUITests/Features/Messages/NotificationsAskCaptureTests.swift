import XCTest

/// Captures of the notifications ask (docs/research/notification-permission.md): the Turn On card
/// after a sign-up's print on the Passport sheet and on the intro's Messages step, the
/// conversation's one line (the second chance), and the Passport's row after a no. iOS's answer
/// is scripted with `-PlainSystemAccess notifications=…`, so no system prompt shows. Debug builds
/// only; it skips itself unless `PLAIN_CAPTURE=1` reaches the runner. Run it through
/// `scripts/matrix.sh --rows 17,17-dark,se,duo-outer,duo-inner -only-testing:PlainUITests/NotificationsAskCaptureTests`.
@MainActor
final class NotificationsAskCaptureTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
    }

    /// The sheet: the print, then the card; Not Now, then the Passport with its row.
    func testCapture1SheetCard() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", "print", "-PlainSystemAccess", "notifications=notAsked"]
        app.launch()
        let turnOn = app.buttons["passportNotificationsTurnOn"].firstMatch
        XCTAssertTrue(turnOn.waitFor(timeout: 20), "the card follows the print")
        pause(1.5)
        shot("notifications-sheet-card")
        app.buttons["passportNotificationsNotNow"].firstMatch.tap()
        pause(2)
        shot("notifications-sheet-after-notnow")
        app.terminate()
    }

    /// The Passport's row after a no: "Off", and a tap opens Plain's notification settings.
    func testCapture2RowOff() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", "home", "-PlainSystemAccess", "notifications=denied"]
        app.launch()
        pause(4)
        // The privacy rows' own Notifications; the Passport's ("passportNotifications") shows only without them.
        let row = app.descendants(matching: .any)["passportEntry.messages.notifications"].firstMatch
        XCTAssertTrue(app.scroll(app.descendants(matching: .any)["passport"].firstMatch, until: row), "the Notifications row is on screen")
        shot("notifications-row-off")
        app.terminate()
    }

    /// The intro's Messages step: the print where the fields were, then the card.
    func testCapture3IntroCard() throws {
        let app = XCUIApplication.isolated()
        app.launchArguments += [
            "-PlainShowIntro", "-PlainIntroMessages", "-PlainIntroStart", "messages", "-PlainIntroPassport", "print",
            "-PlainSystemAccess", "notifications=notAsked",
        ]
        app.launch()
        let turnOn = app.buttons["introNotificationsTurnOn"].firstMatch
        XCTAssertTrue(turnOn.waitFor(timeout: 30), "the card follows the intro's print")
        pause(1.5)
        shot("notifications-intro-card")
        app.terminate()
    }

    /// The second chance: a message sent, then the one line over the composer.
    func testCapture4ConversationLine() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "conversation:0", "-PlainSystemAccess", "notifications=notAsked",
        ]
        app.launch()
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 30), "the conversation opens")
        field.tap()
        pause(1)
        // The Duo's inner screen shows the conversation in the side pane: a second tap focuses it.
        if !(field.value(forKey: "hasKeyboardFocus") as? Bool ?? false) {
            field.tap()
            pause(1)
        }
        field.typeText("See you at 8")
        app.buttons["chat.composer.send"].firstMatch.tap()
        let line = app.descendants(matching: .any)["chat.notifications"].firstMatch
        XCTAssertTrue(line.waitFor(timeout: 10), "the line shows after the send left")
        // Keyboard down: the line as it sits over the composer (the history's interactive
        // dismiss, dragged down through the keys).
        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
            .press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.98)))
        pause(1.2)
        shot("notifications-conversation-line")
        app.terminate()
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
