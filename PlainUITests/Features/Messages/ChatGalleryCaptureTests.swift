import XCTest

/// Captures of a chat's gallery in Info (docs/research/chat-gallery-design.md §12, A to F): Info
/// at its first height (a group), Media scrolled with the tabs under the bar, Links, Files, a
/// tile's menu, and a Hide Media chat's cover. Debug builds only; it skips itself unless
/// `PLAIN_CAPTURE=1` reaches the runner. Run it through
/// `scripts/matrix.sh --quick -only-testing:PlainUITests/ChatGalleryCaptureTests`.
@MainActor
final class ChatGalleryCaptureTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
    }

    func testCapture1Gallery() throws {
        let app = launchInInfo("gallery")
        pause(2.5)
        shot("gallery-a-info")
        // B: up the sheet and down the list, the tabs pinned under the bar.
        let list = app.descendants(matching: .any)["chat.info.list"].firstMatch
        list.swipeUp(velocity: .slow)
        pause(0.8)
        list.swipeUp(velocity: .slow)
        pause(1.5)
        shot("gallery-b-media")
        pick(app, "Links")
        pause(1.5)
        shot("gallery-c-links")
        pick(app, "Files")
        pause(1.5)
        shot("gallery-d-files")
        pick(app, "Media")
        pause(1.2)
        let tile = app.descendants(matching: .any).matching(identifier: "chat.gallery.tile").allElementsBoundByIndex.first { $0.isHittable }
        tile?.press(forDuration: 0.8)
        pause(1.2)
        shot("gallery-e-menu")
        app.terminate()
    }

    func testCapture2Cover() throws {
        let app = launchInInfo("hidden")
        pause(1.5)
        let list = app.descendants(matching: .any)["chat.info.list"].firstMatch
        list.swipeUp(velocity: .slow)
        pause(1.2)
        shot("gallery-f-cover")
        app.terminate()
    }

    /// One message shown in the chat (a tap on its cover): in Info only its items are listed, with
    /// Show All above them (lead, 2026-12-10: the unlock is per message).
    func testCapture4OneShown() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainMessagesDesign", "hidden", "-PlainMessagesOpen", "conversation:0", "-PlainFixturePhotos",
            "-PlainPrivateLock", "faceID", "-PlainPrivateLockAnswer", "unlock",
        ]
        app.launch()
        dismissSearch(app)
        let covers = app.descendants(matching: .any).matching(identifier: "chat.cover")
        _ = covers.firstMatch.waitFor(timeout: 10)
        pause(1)
        // The newest cover on screen: a photo in Ivy's chat.
        let area = app.windows.firstMatch.frame.insetBy(dx: 0, dy: 110)
        // Hittable too: on the Duo's inner screen held upright the window's frame and the
        // elements' are in different axes, and a cover under the composer was picked (captures-6).
        let onScreen = covers.allElementsBoundByIndex.filter { $0.exists && !$0.frame.isEmpty && area.intersects($0.frame) && $0.isHittable }
        onScreen.max { $0.frame.minY < $1.frame.minY }?.tap()
        pause(1.5)
        shot("gallery-i-chat-one-shown")
        openInfo(app)
        pause(1.5)
        let list = app.descendants(matching: .any)["chat.info.list"].firstMatch
        list.swipeUp(velocity: .slow)
        pause(1.2)
        shot("gallery-j-one-shown-media")
        pick(app, "Files")
        pause(1.2)
        shot("gallery-k-one-shown-files")
        app.terminate()
    }

    /// A DM's Info, the empty tabs (Sam's chat has no links or files).
    func testCapture3DirectMessage() throws {
        // Info open at launch: a tap on the side pane's header missed on the Duo's inner screen
        // (captures-6), as `launchInInfo` says.
        let app = launchInInfo("media", conversation: 1)
        pause(2)
        shot("gallery-g-dm")
        pick(app, "Links")
        pause(1.2)
        shot("gallery-h-empty")
        app.terminate()
    }

    // MARK: Pieces

    /// Info open at launch (`info:0`): the side pane's header is not always hittable on the
    /// Duo's inner screen, where a tap on it left Info closed (2026-12-10).
    private func launchInInfo(_ scenario: String, conversation: Int = 0) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", scenario, "-PlainMessagesOpen", "info:\(conversation)", "-PlainFixturePhotos"]
        app.launch()
        let cancel = app.buttons["search.cancel"].firstMatch
        if cancel.waitFor(timeout: 3), cancel.isHittable { cancel.tap() }
        _ = app.descendants(matching: .any)["chat.gallery.tabs"].firstMatch.waitFor(timeout: 30)
        return app
    }

    private func dismissSearch(_ app: XCUIApplication) {
        let cancel = app.buttons["search.cancel"].firstMatch
        if cancel.waitFor(timeout: 3), cancel.isHittable { cancel.tap() }
        _ = app.descendants(matching: .any)["chat.messages"].firstMatch.waitFor(timeout: 30)
    }

    private func openInfo(_ app: XCUIApplication) {
        let title = app.descendants(matching: .any).matching(identifier: "chat.title")
        _ = title.firstMatch.waitFor(timeout: 10)
        (title.allElementsBoundByIndex.first { $0.isHittable } ?? title.firstMatch).tap()
        _ = app.descendants(matching: .any)["chat.gallery.tabs"].firstMatch.waitFor(timeout: 10)
    }

    private func pick(_ app: XCUIApplication, _ name: String) {
        let tabs = app.segmentedControls["chat.gallery.tabs"].firstMatch
        if tabs.waitFor(timeout: 5) { tabs.buttons[name].tap() }
    }

    private func shot(_ name: String) { attachEveryScreen(name) }
}
