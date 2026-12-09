#if DEBUG
import XCTest

/// Who has read a group message (docs/state-rules.md, "Messages: who has read a group message")
/// on the made-up data (`-PlainMessagesDesign seen`): faces under the message each member read
/// last, moving as they read on, and "Seen by" with their names on a tap. Debug builds.
///
/// With `PLAIN_CAPTURE=1` the walk also runs at a quarter speed (`-PlainAnimationSpeed 0.25`)
/// with a shot every few frames: its shots are the frame strip of a face gliding down.
@MainActor
final class GroupSeenTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    /// Run club: Ivy and Sam under the user's last message at the open; then people read on
    /// (`playSeen`), and the faces end where the last reads put them. A tap lists the names.
    func testFacesFollowWhoReadAndListTheirNames() throws {
        let app = launch()
        XCTAssertTrue(open("Run club", in: app), "Run club opens")
        XCTAssertTrue(bubble(saying: "We always do", seenBy: "Ivy Tran and Sam Okafor", in: app).waitFor(timeout: 5), "Ivy and Sam at the open")
        // Ivy wrote last at the end of the walk: her own message says she read it, so her face
        // left; Noor and Sam read it, and nobody stays under the user's message.
        let ivys = bubble(saying: "See you at the bridge", seenBy: "Noor Haddad and Sam Okafor", in: app)
        XCTAssertTrue(ivys.waitFor(timeout: 20), "Noor's and Sam's faces end under Ivy's message")
        let own = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "We always do", "Seen by")).firstMatch
        XCTAssertFalse(own.exists, "nobody's face stays under the user's message")
        pause(1)
        shot("seen-group")

        tapFaces(of: ivys, in: app)
        XCTAssertTrue(app.staticTexts["Seen by"].firstMatch.waitFor(timeout: 5), "the list is titled Seen by")
        pause(1)
        XCTAssertFalse(app.keyboards.firstMatch.exists, "no keyboard over the list")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Noor Haddad'")).firstMatch.exists, "Noor is listed")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Sam Okafor'")).firstMatch.exists, "Sam is listed")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Ivy Tran'")).firstMatch.exists, "Ivy is not")
        shot("seen-list")
    }

    /// Trail crew: seven people read the user's last message: four faces, "+3", and all seven
    /// in the list.
    func testABigGroupShowsFourFacesAndTheRestInTheList() throws {
        let app = launch()
        XCTAssertTrue(open("Trail crew", in: app), "Trail crew opens")
        let own = bubble(saying: "8 works", seenBy: "Grace Liu", in: app)
        XCTAssertTrue(own.waitFor(timeout: 10), "the user's message says who read it")
        pause(1)
        shot("seen-crowd")
        tapFaces(of: own, in: app)
        XCTAssertTrue(app.staticTexts["Seen by"].firstMatch.waitFor(timeout: 5), "the list opens")
        pause(1)
        XCTAssertFalse(app.keyboards.firstMatch.exists, "no keyboard over the list")
        // All seven are named with the message (VoiceOver), in name order; the list shows them
        // with their handles (at the largest text sizes it scrolls, so its first is checked).
        XCTAssertTrue(
            bubble(saying: "8 works", seenBy: "Grace Liu, Hana Sato, Kofi Mensah, Omar Haddad, Pedro Alvarez, Tomás Okonkwo, and Zoe Martin", in: app).exists,
            "all seven are named, in order"
        )
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Grace Liu'")).firstMatch.exists, "the list starts with Grace")
        // Lucía wrote the first message and has not read the user's: she is not listed.
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Lucía Fernández'")).firstMatch.exists, "Lucía is not")
        shot("seen-crowd-list")
    }

    /// The frame strip: Noor's face gliding down to the user's message, at a quarter speed.
    func testCaptureGlide() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = launch(["-PlainAnimationSpeed", "0.25"])
        XCTAssertTrue(open("Run club", in: app), "Run club opens")
        let start = Date()
        var index = 0
        while Date().timeIntervalSince(start) < 9 {
            shot(String(format: "seen-glide-%02d", index))
            index += 1
        }
    }

    // MARK: Helpers

    private func launch(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "seen", "-PlainMessagesOpen", "list"] + extra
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
        if pinned.exists, pinned.isHittable { pinned.tap() } else if row.exists { row.tap() } else { return false }
        return app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 10)
    }

    /// The message whose spoken label has `text` and, after it, "Seen by" with `seenBy` in it.
    private func bubble(saying text: String, seenBy: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", text, "Seen by \(seenBy)")
        ).firstMatch
    }

    /// The faces sit in the row's last strip, at its trailing edge (`ChatMeasurer`): the row is
    /// one VoiceOver element, so the tap goes to that place.
    private func tapFaces(of row: XCUIElement, in app: XCUIApplication) {
        let frame = row.frame
        row.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.width - 28, dy: frame.height - 8)).tap()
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
