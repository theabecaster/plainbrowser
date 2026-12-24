#if DEBUG
import XCTest

/// The two flows where an avatar already on screen redrew with nothing about its photo changed
/// (owner, TestFlight 2026-12-18): Info's tabs, Media to Links and back, under the chat's photo;
/// and a pinned chat dragged to a new place and dropped. On made-up data with made-up photos
/// (`-PlainFixturePhotos`). It skips itself unless `PLAIN_CAPTURE=1` reaches the runner; run it
/// with `scripts/matrix.sh --record --rows 17,duo-inner
/// -only-testing:PlainUITests/AvatarSteadyCaptureTests` and cut frame strips from `run.mp4` at the
/// printed moments (`[avatar-steady] <what> <epoch seconds>`).
@MainActor
final class AvatarSteadyCaptureTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
    }

    /// Ana's Info (a photo): Links, then Media, twice, the header's photo on screen throughout.
    func testCapture1InfoTabs() throws {
        let app = launch(["-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "list"])
        let row = app.descendants(matching: .any).matching(
            NSPredicate(format: "(identifier == 'messages.pinned' OR identifier == 'messages.row') AND label BEGINSWITH %@", "Ana")
        ).firstMatch
        XCTAssertTrue(row.waitFor(timeout: 10), "Ana's chat")
        row.tap()
        let title = app.descendants(matching: .any).matching(identifier: "chat.title").firstMatch
        XCTAssertTrue(title.waitFor(timeout: 10), "the chat opens")
        pause(1.5)
        title.tap()
        let tabs = app.segmentedControls["chat.gallery.tabs"].firstMatch
        XCTAssertTrue(tabs.waitFor(timeout: 10), "Info with its tabs")
        pause(2)
        for round in 0..<2 {
            mark("links-\(round)")
            tabs.buttons["Links"].tap()
            pause(1.5)
            mark("media-\(round)")
            tabs.buttons["Media"].tap()
            pause(1.5)
        }
        app.terminate()
    }

    /// The first pinned chat dragged onto the last place and dropped.
    func testCapture2PinnedDrop() throws {
        let app = launch(["-PlainTestStore", "-PlainResetStore", "-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "list",
                          "-PlainMessagesKeepPinOrder"])
        let tiles = app.descendants(matching: .any).matching(identifier: "messages.pinned")
        XCTAssertTrue(tiles.firstMatch.waitFor(timeout: 10), "pinned chats")
        pause(2)
        let shown = tiles.allElementsBoundByIndex.filter { $0.exists && !$0.frame.isEmpty }.sorted { a, b in
            abs(a.frame.midY - b.frame.midY) > 4 ? a.frame.midY < b.frame.midY : a.frame.midX < b.frame.midX
        }
        guard shown.count >= 2 else { throw XCTSkip("one pinned chat: nothing to move") }
        let start = shown[0].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        let end = shown[shown.count - 1].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        mark("lift")
        start.press(forDuration: 0.8, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.8)
        mark("dropped")
        pause(3)
        app.terminate()
    }

    private func launch(_ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += arguments + ["-PlainNoLaunchSearch", "-PlainFixturePhotos"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30), "the list shows")
        pause(1.5)
        return app
    }

    private func mark(_ what: String) {
        print("[avatar-steady] \(what) \(Date().timeIntervalSince1970)")
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
#endif
