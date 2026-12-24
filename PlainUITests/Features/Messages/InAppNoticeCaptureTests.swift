#if DEBUG
import XCTest

/// Films the in-app notice's card (docs/research/in-app-notices.md) with real touches, for
/// `scripts/matrix.sh --record`: it comes and goes, is tapped, thrown away, held into its chat, and
/// several come in a row. Prints each step's time, to cut the film by. Skips itself unless
/// `PLAIN_CAPTURE=1` reaches the runner.
@MainActor
final class InAppNoticeCaptureTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        executionTimeAllowance = 900
    }

    // The row says the appearance: set from here, it does not reach the app.
    func testCaptureSticker() throws { try film() }
    func testCaptureStickerPrivate() throws { try film(isPrivate: true) }

    /// Every state of the card, for the state sheet. The row says the appearance, the text size
    /// and the language.
    func testCaptureStates() throws {
        let (server, app, card) = try launch()
        defer { server.stop() }
        let kinds = [
            "a-short", "b-long", "c-photo", "d-link", "e-group", "f-mention", "g-reply", "h-reaction", "i-request", "j-countdown",
            "k-comment-mention", "l-neutral",
        ]
        for (n, name) in kinds.enumerated() {
            arrive(n)
            XCTAssertTrue(card.waitForExistence(timeout: 5), name)
            pause(0.6)
            attachMainScreen("state-" + name)
            if n == 0 { report(app, card) }
            clear(card)
        }
        arrive(14)
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        pause(0.6)
        attachMainScreen("state-m-long-name")
        clear(card)
        arrive(15)
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        pause(0.6)
        attachMainScreen("state-v-site-claim")
        clear(card)

        // The same chat again: its card, in place. Then another chat's.
        arrive(0)
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        arrive(12)
        XCTAssertTrue(card.wait(for: \.label, toEqual: "Ana Reyes, Platform 4, by the stairs", timeout: 3), "updated in place: \(card.label)")
        pause(0.5)
        attachMainScreen("state-n-second-message")
        arrive(13)
        let other = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'inAppNotice' AND label BEGINSWITH 'Leo Park'")).firstMatch
        XCTAssertTrue(other.waitForExistence(timeout: 6), "the next chat's card followed")
        pause(0.6)
        attachMainScreen("state-o-other-chat")
        // With one of the app's own toasts.
        arrive(98)
        pause(0.5)
        attachMainScreen("state-p-with-toast")
        clear(card)

        arrive(4)
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        pause(0.6)
        card.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.7)).press(forDuration: 0.7)
        let held = app.descendants(matching: .any)["inAppNotice.held"].firstMatch
        XCTAssertTrue(held.waitForExistence(timeout: 5))
        pause(1)
        attachMainScreen("state-q-held")
        let field = app.descendants(matching: .any)["chat.composer.field"].firstMatch
        XCTAssertTrue(field.isHittable, "the reply field is in reach")
        field.tap()
        app.typeText("See you there")
        pause(0.6)
        attachMainScreen("state-r-held-keyboard")
        let send = app.buttons["chat.composer.send"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 3) && send.isHittable, "Send is in reach")
        send.tap()
        pause(1)
        attachMainScreen("state-s-replied")
        // The margin beside the chat: outside it with the keyboard up or down, and not the status bar.
        let beside = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.3))
        beside.tap()
        pause(0.6)
        if held.exists { beside.tap() }
        XCTAssertTrue(held.waitForNonExistence(timeout: 5), "outside: the keyboard, then the chat")

        // Someone typing an address is left alone; the card comes once they are done.
        app.descendants(matching: .any)["addressPill"].firstMatch.tap()
        pause(1.5)
        arrive(0)
        XCTAssertFalse(card.waitForExistence(timeout: 2), "nothing over an address being typed")
        attachMainScreen("state-t-typing-address")
    }

    /// Beside a chat open in the side pane, where there is one: another chat's card is over the page.
    func testCaptureBesidePane() throws {
        let (server, app, card) = try launch(extra: ["-PlainMessagesOpen", "conversation:1"])
        defer { server.stop() }
        arrive(13)
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        pause(0.6)
        attachMainScreen("state-u-beside-chat")
        report(app, card)
    }

    /// "New message" under the chat's name, then the message's own words in the same sticker: one
    /// line to two. Then a shorter message: two lines to one. Run with `--record`.
    func testCaptureLateWords() throws {
        let (server, app, card) = try launch()
        defer { server.stop() }
        // On a busy Mac the first one can come before the sticker's drawing is ready, and shows as a
        // still view. It gets ready behind that one.
        arrive(13)
        XCTAssertTrue(card.waitForExistence(timeout: 8))
        pause(4)
        clear(card)
        arrive(16)
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        pause(1)
        attachMainScreen("late-before")
        report(app, card)
        XCTAssertTrue(card.wait(for: \.label, toEqual: "Ana Reyes, The table is by the window, and they only hold it for ten minutes", timeout: 5), card.label)
        attachMainScreen("late-changing")
        pause(0.8)
        attachMainScreen("late-after")
        report(app, card)
        arrive(12)
        XCTAssertTrue(card.wait(for: \.label, toEqual: "Ana Reyes, Platform 4, by the stairs", timeout: 5), card.label)
        pause(0.8)
        attachMainScreen("late-shorter")
    }

    /// Only the fall: over a page, then over a chat being typed in, with the keyboard up.
    func testCaptureFall() throws {
        var (server, app, card) = try launch()
        for (name, n) in [("page", 4), ("keyboard", 13)] {
            if name == "keyboard" {
                app.terminate()
                server.stop()
                (server, app, card) = try launch(extra: ["-PlainMessagesOpen", "conversation:1"])
                let field = app.descendants(matching: .any)["chat.composer.field"].firstMatch
                XCTAssertTrue(field.waitForExistence(timeout: 8))
                field.tap()
                XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
                pause(1)
            }
            arrive(n)
            XCTAssertTrue(card.waitForExistence(timeout: 5), name)
            pause(1)
            attachMainScreen("fall-" + name)
            step("fall", name)
            XCTAssertTrue(card.waitForNonExistence(timeout: 12), "it left by itself")
            step("fall", name + "-gone")
            pause(1)
        }
        app.terminate()
        server.stop()
    }

    private func launch(extra: [String] = []) throws -> (TestServer, XCUIApplication, XCUIElement) {
        let server = try TestServer()
        try server.start()
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainNoLaunchSearch", "-PlainMessagesDesign", "standard", "-PlainInAppNotices", "-PlainHapticLog", "-PlainStickerSeed", "11", "-PlainStickerProbe",
            "-PlainOpen", "http://" + server.address("/article"),
        ] + extra
        app.launch()
        pause(6)
        return (server, app, app.descendants(matching: .any)["inAppNotice"].firstMatch)
    }

    /// Where the card lives, in points.
    private func report(_ app: XCUIApplication, _ card: XCUIElement) {
        let pill = app.descendants(matching: .any)["addressPill"].firstMatch
        print("[in-app-notice] place window \(app.windows.firstMatch.frame) card \(card.frame) pill \(pill.exists ? pill.frame : .null)")
    }

    private func clear(_ card: XCUIElement) {
        arrive(99)
        XCTAssertTrue(card.waitForNonExistence(timeout: 3))
        pause(0.3)
    }

    private func film(isPrivate: Bool = false) throws {
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let name = isPrivate ? "sticker-private" : "sticker"
        let app = XCUIApplication.introSeen()
        let page = "http://" + server.address("/article")
        app.launchArguments += [
            "-PlainNoLaunchSearch", "-PlainMessagesDesign", "standard", "-PlainInAppNotices", "-PlainHapticLog", "-PlainStickerSeed", "11", "-PlainStickerProbe",
        ] + (isPrivate ? ["-PlainOpenPrivate", page] : ["-PlainOpen", page])
        app.launch()
        pause(6)
        let card = app.descendants(matching: .any)["inAppNotice"].firstMatch

        step(name, "arrive")
        arrive(4)
        XCTAssertTrue(card.waitForExistence(timeout: 5), "the card came")
        // The first one of a launch is still being drawn when it is found.
        pause(2)
        attachMainScreen(name + "-card")
        let question = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Page Appearance. ")).firstMatch
        if question.exists { XCTAssertFalse(card.frame.intersects(question.frame), "the page's question can be read") }
        XCTAssertTrue(card.waitForNonExistence(timeout: 12), "it left by itself")
        pause(1)

        // A finger while it dries: flat and fresh again, then its last part anew.
        step(name, "press")
        arrive(4)
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        pause(3)
        card.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5)).press(forDuration: 0.25)
        pause(1)
        XCTAssertTrue(card.exists, "a finger stopped it")
        XCTAssertTrue(card.waitForNonExistence(timeout: 8))
        pause(1)

        step(name, "throw")
        arrive(13)
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        let middle = card.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.6))
        middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: -110)), withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(card.waitForNonExistence(timeout: 3), "thrown away")
        pause(1)

        step(name, "row")
        for n in [0, 4, 13] { arrive(n) }
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        pause(10)
        XCTAssertTrue(card.waitForNonExistence(timeout: 8))

        step(name, "hold")
        arrive(4)
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        card.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.7)).press(forDuration: 0.7)
        let held = app.descendants(matching: .any)["inAppNotice.held"].firstMatch
        XCTAssertTrue(held.waitForExistence(timeout: 5), "the hold opened the chat")
        pause(1.5)
        attachMainScreen(name + "-held")
        for id in ["inAppNotice.mute", "inAppNotice.open"] {
            XCTAssertTrue(app.frame.contains(app.buttons[id].frame), "\(id) is whole on the screen, at any text size")
        }
        app.tapInWindow(CGVector(dx: 0.5, dy: 0.97))
        XCTAssertTrue(held.waitForNonExistence(timeout: 5), "a tap outside closed it")
        pause(1)

        step(name, "tap")
        arrive(4)
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        card.tap()
        XCTAssertTrue(app.descendants(matching: .any)["messages"].firstMatch.waitForExistence(timeout: 5), "the tap opened Messages")
        pause(1.5)
        attachMainScreen(name + "-opened")
        step(name, "end")
        app.terminate()
    }

    private func arrive(_ n: Int) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName("dev.plain.inAppNotice.\(n)" as CFString), nil, nil, true
        )
    }

    private func step(_ film: String, _ name: String) {
        print("[in-app-notice] \(film) \(name) \(Date().timeIntervalSince1970)")
    }

    private func pause(_ seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }
}
#endif
