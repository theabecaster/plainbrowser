import XCTest

/// Captures of real post cards, one per platform, built by the app's own card builder from live
/// public links at test time (`-PlainMessagesDesign previews`; docs/research/post-previews.md).
/// It needs the network, and skips itself unless `PLAIN_CAPTURE=1` reaches the runner. Run it
/// through `scripts/matrix.sh --rows se,se-dark,17,17-dark -only-testing:PlainUITests/PostPreviewCaptureTests`.
/// A link whose site gives nothing shows its fallback card: the capture is the record either way.
@MainActor
final class PostPreviewCaptureTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
    }

    func testCaptureEveryPlatformsCard() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "previews", "-PlainMessagesOpen", "conversation:0"]
        app.launch()
        let cancel = app.buttons["search.cancel"].firstMatch
        if cancel.waitFor(timeout: 3), cancel.isHittable { cancel.tap() }
        XCTAssertTrue(app.descendants(matching: .any)["chat.title"].firstMatch.waitFor(timeout: 30))
        // Fourteen links, each within the builder's 8 s: the last line says they are all in.
        let ready = app.staticTexts["Previews ready"].firstMatch
        XCTAssertTrue(ready.waitFor(timeout: 150), "every card was built")
        pause(2)
        // From the newest up: every card is in one of the shots.
        let thread = app.descendants(matching: .any)["chat.messages"].firstMatch
        // The first link's card (the reel) ends the walk; its address is on it whatever was read.
        let first = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@ OR label CONTAINS[c] %@", "SunshineNate", "Instagram reel"))
        for page in 1...14 {
            shot(String(format: "previews-%02d", page))
            if page > 1, first.allElementsBoundByIndex.contains(where: { $0.isHittable }) { break }
            let start = thread.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
            let end = thread.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: 500, thenHoldForDuration: 0.3)
            pause(0.8)
        }
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func shot(_ name: String) {
        for screen in XCUIScreen.screens {
            let attachment = XCTAttachment(screenshot: screen.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
