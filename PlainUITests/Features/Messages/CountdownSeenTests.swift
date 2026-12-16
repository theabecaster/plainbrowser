#if DEBUG
import XCTest

/// Who has read a countdown (fix-seen-face-twice; docs/state-rules.md, "Messages: who has read a
/// group message") on the made-up data (`-PlainMessagesDesign countdownSeen`): a person whose
/// answer face shows under a countdown has no seen face under it too. Debug builds.
@MainActor
final class CountdownSeenTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    /// Games: the user's own countdown, Leo answered In and read it, Sam read it. Then Sam
    /// answers In and Leo changes to Late (`playCountdownSeen`). Game night: who answered read on
    /// to Ana's, whose capsules show.
    func testAnswerAndSeenFaces() throws {
        let app = launch()
        XCTAssertTrue(open("Games", in: app), "Games opens")
        let games = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Games?")).firstMatch
        XCTAssertTrue(games.waitFor(timeout: 10), "the countdown shows")
        shot("countdown-seen-open")
        let samIn = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Games?", "Sam Okafor: In")
        ).firstMatch
        XCTAssertTrue(samIn.waitFor(timeout: 10), "Sam answers In")
        pause(1)
        shot("countdown-seen-answered")
        let leoLate = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Games?", "Leo Park: Late")
        ).firstMatch
        XCTAssertTrue(leoLate.waitFor(timeout: 10), "Leo changes to Late")
        pause(1)
        shot("countdown-seen-late")
        // Both read it: VoiceOver still names them with the message.
        XCTAssertTrue(games.label.contains("Seen by"), "the message still says who saw it")

        // DMs: the answer in words in Read's place, once.
        for (title, words, name) in [
            ("Ana Reyes", "Ana Reyes: In", "countdown-dm-in"), ("Mia Chen", "Mia Chen: Late", "countdown-dm-late"), ("Dad", "Dad: Can't", "countdown-dm-cant"),
            ("Noor Haddad", "Your answer: I'm in", "countdown-dm-received"), ("Board games", "Your answer: I'm in", "countdown-group-six"),
        ] {
            app.buttons["chat.back"].firstMatch.tap()
            XCTAssertTrue(open(title, in: app), "\(title) opens")
            let line = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", words)).firstMatch
            XCTAssertTrue(line.waitFor(timeout: 10), "\(title): the answer says \(words)")
            pause(1)
            shot(name)
        }

        app.buttons["chat.back"].firstMatch.tap()
        XCTAssertTrue(open("Game night", in: app), "Game night opens")
        let squads = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Squads in 10")).firstMatch
        XCTAssertTrue(squads.waitFor(timeout: 10), "Ana's countdown shows")
        pause(1)
        shot("countdown-seen-read-on")
    }

    /// The moment an answer is tapped: the In capsule travels to the 👍 chip (a strip of frames,
    /// at a quarter speed). Game night: Ana's countdown, unanswered.
    func testAnswerTravelsToItsChip() throws {
        let app = launch(["-PlainAnimationSpeed", "0.25"])
        XCTAssertTrue(open("Game night", in: app), "Game night opens")
        let capsule = app.descendants(matching: .any)["chat.countdown.answer.in"].firstMatch
        XCTAssertTrue(capsule.waitFor(timeout: 10), "Ana's countdown offers In")
        pause(1)
        shot("answer-travel-00")
        capsule.tap()
        for index in 1...8 { shot(String(format: "answer-travel-%02d", index)) }
        pause(1)
        shot("answer-travel-09")
        XCTAssertTrue(
            app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Squads in 10", "Your answer: I'm in")).firstMatch
                .waitFor(timeout: 5),
            "the answer is the user's"
        )
    }

    // MARK: Helpers

    private func launch(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "countdownSeen", "-PlainMessagesOpen", "list"] + extra
        app.launch()
        return app
    }

    /// Opens a conversation from the list (a pinned tile, or a row).
    private func open(_ title: String, in app: XCUIApplication) -> Bool {
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        guard list.waitFor(timeout: 30) else { return false }
        pause(1)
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
        if pinned.exists, pinned.isHittable {
            pinned.tap()
        } else if row.exists {
            row.tap()
        } else {
            return false
        }
        return app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 10)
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
