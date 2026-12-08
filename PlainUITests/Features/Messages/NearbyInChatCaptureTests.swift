#if DEBUG
import XCTest

/// People Nearby's mark in a conversation (docs/research/nearby.md, "In a conversation"), on the
/// made-up data with People Nearby running (`-PlainMessagesDesign nearby`): a DM with the person
/// near, groups with one, two and five near, the group's Info with its near members marked, and a
/// slowed strip of the mark arriving and leaving (`nearby-cycle`). It skips itself unless
/// `PLAIN_CAPTURE=1` reaches the runner. Run it through
/// `scripts/matrix.sh --rows 17,17-dark,se-ax3,duo-outer,duo-inner -only-testing:PlainUITests/NearbyInChatCaptureTests`.
@MainActor
final class NearbyInChatCaptureTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        executionTimeAllowance = 900
    }

    /// The header of each conversation, with what VoiceOver reads.
    func testCaptureNearbyHeaders() throws {
        // The list's order: Climbing (newest), Ana, Run club.
        for (open, name, says) in [
            ("conversation:1", "nearby-dm", "Ana Reyes, Nearby"),
            ("conversation:2", "nearby-group-2", "2 nearby"),
            ("conversation:0", "nearby-group-5", "5 nearby"),
        ] {
            let app = launch("nearby", open: open)
            let title = onScreen(app.descendants(matching: .any).matching(identifier: "chat.title"))
            XCTAssertTrue(title.waitFor(timeout: 30), "\(name): the conversation opens")
            pause(2)
            XCTAssertTrue(title.label.contains(says), "\(name): the title reads “\(title.label)”")
            shot(name)
            if name == "nearby-group-5" {
                title.tap()
                pause(2)
                // The sheet opens folded at Mute: up to the members.
                app.swipeUp()
                pause(1)
                app.swipeUp()
                pause(1.5)
                shot("nearby-group-info")
            }
            app.terminate()
        }
        // One near in a group: Saturday football, from the list.
        let app = launch("nearby", open: "list")
        let row = app.staticTexts["Saturday football"].firstMatch
        for _ in 0..<6 where !row.isHittable { app.swipeUp() }
        XCTAssertTrue(row.waitFor(timeout: 10), "Saturday football is listed")
        row.tap()
        let title = onScreen(app.descendants(matching: .any).matching(identifier: "chat.title"))
        XCTAssertTrue(title.waitFor(timeout: 10))
        pause(2)
        XCTAssertTrue(title.label.contains("1 nearby"), "group-1: the title reads “\(title.label)”")
        shot("nearby-group-1")
        app.terminate()
    }

    /// The mark arriving and leaving, ten times slower (`-PlainAnimationSpeed 0.1`): the made-up
    /// people come for 6 s and go for 6 s. Ana's header, a frame about every 0.4 s for 14 s.
    func testCaptureNearbyStrip() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "nearby-cycle", "-PlainMessagesOpen", "conversation:1", "-PlainAnimationSpeed", "0.1"]
        app.launch()
        let title = onScreen(app.descendants(matching: .any).matching(identifier: "chat.title"))
        XCTAssertTrue(title.waitFor(timeout: 30))
        for index in 0..<36 {
            shot(String(format: "nearby-strip-%02d", index))
            pause(0.4)
        }
        app.terminate()
    }

    // MARK: Pieces

    private func launch(_ scenario: String, open: String) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", scenario, "-PlainMessagesOpen", open]
        app.launch()
        // Beside the page (a wide window) launch opens the address field's search: end it first.
        let cancel = app.buttons["search.cancel"].firstMatch
        if cancel.waitFor(timeout: 3), cancel.isHittable {
            cancel.tap()
            pause(1)
        }
        return app
    }

    private func onScreen(_ query: XCUIElementQuery, timeout: TimeInterval = 20) -> XCUIElement {
        _ = query.firstMatch.waitFor(timeout: timeout)
        for _ in 0..<10 {
            if let element = query.allElementsBoundByIndex.first(where: { $0.isHittable }) { return element }
            pause(0.5)
        }
        return query.firstMatch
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
