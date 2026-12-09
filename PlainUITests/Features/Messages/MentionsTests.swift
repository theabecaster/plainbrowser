#if DEBUG
import XCTest

/// Group mentions (docs/state-rules.md, "Messages: mentions") on the made-up data
/// (`-PlainMessagesDesign mentions`): `@` offers Run club's people, a pick puts the name in as
/// one unit, the bubble draws it, a tap opens the person, Backspace takes the whole name. Debug
/// builds.
///
/// With `PLAIN_CAPTURE=1` the strips also run at a quarter speed (`-PlainAnimationSpeed 0.25`)
/// with a shot every few frames: the suggestions arriving and leaving, a mention arriving.
@MainActor
final class MentionsTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    /// `@`, then "no": only Noor; a tap makes "Noor Haddad " in the field; Send; the bubble says
    /// it; a tap on the name says whom it opens.
    func testSuggestPickSendAndOpen() throws {
        let app = launch()
        XCTAssertTrue(open("Run club", in: app), "Run club opens")
        // The list's `@` and the user's own mention, with its wash (a shot).
        let field = app.textViews["chat.composer.field"]
        XCTAssertTrue(field.waitFor(timeout: 5), "the field")
        field.tap()
        field.typeText("@")
        let list = app.descendants(matching: .any)["chat.mention.list"].firstMatch
        XCTAssertTrue(list.waitFor(timeout: 5), "@ opens the suggestions")
        pause(0.6)
        shot("mention-list")
        XCTAssertTrue(row("Noor Haddad", in: app).exists && row("Sam Okafor", in: app).exists, "the members are offered")
        XCTAssertFalse(row("Abe", in: app).exists, "never the user")
        field.typeText("no")
        pause(0.4)
        XCTAssertTrue(row("Noor Haddad", in: app).exists, "Noor matches")
        XCTAssertFalse(row("Sam Okafor", in: app).exists, "Sam does not")
        shot("mention-list-filtered")
        row("Noor Haddad", in: app).tap()
        XCTAssertTrue(list.waitForNonExistence(timeout: 3) || !list.isHittable, "the suggestions go")
        XCTAssertEqual(field.value as? String, "Noor Haddad ", "the name and a space, no @")
        field.typeText("see you there")
        shot("mention-field")
        let send = app.buttons["chat.composer.send"]
        XCTAssertTrue(send.waitFor(timeout: 5) && send.isEnabled, "Send is on")
        pause(0.4)
        send.tap()
        let sent = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Noor Haddad see you there")).firstMatch
        XCTAssertTrue(sent.waitFor(timeout: 10), "the bubble says it")
        pause(1)
        shot("mention-sent")
        // A tap on the name opens the person with no request: the group's Info, where she is listed.
        let frame = sent.frame
        sent.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.width - 140, dy: frame.height / 2)).tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat.info.name"].firstMatch.waitFor(timeout: 5), "the tap opens the group's Info")
    }

    /// Backspace right after a name takes the whole name; typing inside one turns it to words.
    func testBackspaceTakesTheWholeName() throws {
        let app = launch()
        XCTAssertTrue(open("Run club", in: app), "Run club opens")
        let field = app.textViews["chat.composer.field"]
        field.tap()
        field.typeText("hi @sa")
        let sam = row("Sam Okafor", in: app)
        XCTAssertTrue(sam.waitFor(timeout: 5), "Sam is offered")
        pause(0.5)
        sam.tap()
        XCTAssertEqual(field.value as? String, "hi Sam Okafor ")
        field.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertEqual(field.value as? String, "hi Sam Okafor")
        field.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertEqual(field.value as? String, "hi ", "the name goes whole")
    }

    /// The made-up history: Ivy's mention of the user, Sam's of Noor, and Mira (who left) as
    /// plain words; Run club's row carries `@`.
    func testMentionsInTheHistoryAndTheList() throws {
        let app = launch()
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        XCTAssertTrue(list.waitFor(timeout: 30), "the list")
        pause(1)
        let marked = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Run club", "Mentions you")).firstMatch
        XCTAssertTrue(marked.exists, "Run club's row says it mentions the user")
        shot("mention-list-row")
        XCTAssertTrue(open("Run club", in: app), "Run club opens")
        XCTAssertTrue(bubble("Abe, can you bring the map?", in: app).waitFor(timeout: 5), "Ivy's mention of the user")
        XCTAssertTrue(bubble("Noor Haddad you in for the hills?", in: app).exists, "Sam's mention of Noor")
        XCTAssertTrue(bubble("Mira said she'd pace us", in: app).exists, "Mira's words stay")
        pause(1)
        shot("mention-history")
    }

    /// The frame strips, at a quarter speed: the suggestions arriving and leaving; a mention of
    /// the user arriving.
    func testCaptureStrips() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = launch(["-PlainAnimationSpeed", "0.25"])
        XCTAssertTrue(open("Run club", in: app), "Run club opens")
        var index = 0
        func frames(_ prefix: String, for seconds: TimeInterval) {
            let start = Date()
            while Date().timeIntervalSince(start) < seconds {
                shot(String(format: "\(prefix)-%02d", index))
                index += 1
            }
        }
        // A mention arriving (2 s after the open).
        frames("mention-arrive", for: 5)
        let field = app.textViews["chat.composer.field"]
        field.tap()
        pause(1)
        index = 0
        field.typeText("@")
        frames("mention-list-in", for: 3)
        index = 0
        field.typeText(XCUIKeyboardKey.delete.rawValue)
        frames("mention-list-out", for: 3)
    }

    // MARK: Helpers

    private func launch(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "mentions", "-PlainMessagesOpen", "list"] + extra
        app.launch()
        return app
    }

    private func row(_ name: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "chat.mention.row").matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
    }

    private func bubble(_ text: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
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
        if pinned.exists, pinned.isHittable { pinned.tap() } else if row.exists { row.tap() } else { return false }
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
