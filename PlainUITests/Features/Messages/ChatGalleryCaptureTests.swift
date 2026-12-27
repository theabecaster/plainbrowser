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
        pick(app, L("Links"))
        pause(1.5)
        shot("gallery-c-links")
        pick(app, L("Files"))
        pause(1.5)
        shot("gallery-d-files")
        pick(app, L("Media"))
        pause(1.2)
        let tile = app.descendants(matching: .any).matching(identifier: "chat.gallery.tile").allElementsBoundByIndex.first { $0.isHittable }
        XCTAssertNotNil(tile, "a tile on screen to hold")
        tile?.press(forDuration: 0.8)
        // The still is the menu: a capture of anything else fails (review code-9).
        XCTAssertTrue(app.buttons["chat.gallery.showInChat"].firstMatch.waitFor(timeout: 5), "the hold menu shows")
        pause(0.6)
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
        // The newest whose middle is above the composer.
        let composer = app.descendants(matching: .any)["chat.composer.field"].firstMatch
        let floor = composer.exists && !composer.frame.isEmpty ? composer.frame.minY : area.maxY
        let onScreen = covers.allElementsBoundByIndex.filter { $0.exists && !$0.frame.isEmpty && area.intersects($0.frame) && $0.frame.midY < floor }
        // The precondition the captures show (review code-11): one cover tapped, and it shows.
        let before = covers.count
        let cover = try XCTUnwrap(onScreen.max(by: { $0.frame.minY < $1.frame.minY }), "a cover on screen to show")
        // XCUITest taps an element at its accessibility activation point, which ChatMessageCell sets to the bubble; the cover's element spans the whole row and a touch on the row's empty half does nothing.
        cover.tap()
        let fewer = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in covers.count < before }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [fewer], timeout: 10), .completed, "the tapped cover shows its message")
        pause(1.5)
        shot("gallery-i-chat-one-shown")
        openInfo(app)
        pause(1.5)
        let list = app.descendants(matching: .any)["chat.info.list"].firstMatch
        list.swipeUp(velocity: .slow)
        pause(1.2)
        shot("gallery-j-one-shown-media")
        pick(app, L("Files"))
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
        pick(app, L("Links"))
        pause(1.2)
        shot("gallery-h-empty")
        app.terminate()
    }

    /// Delete for Me (delete-for-me-menus lane): someone's message's menu, the chat after it
    /// went, the user's own just-sent message's menu (Undo Send and Delete for Me), a tile's menu
    /// in Info and the gallery after the tile went.
    func testCapture5DeleteForMe() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "media", "-PlainMessagesOpen", "conversation:0", "-PlainFixturePhotos"]
        app.launch()
        dismissSearch(app)
        pause(1.5)
        let theirs = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'chat.bubble' AND label CONTAINS %@", "Send me the group shot?")
        ).firstMatch
        XCTAssertTrue(theirs.waitFor(timeout: 10), "Ivy's last message")
        pressAtFrame(app, theirs, at: CGPoint(x: 40, y: min(18, theirs.frame.height / 2)))
        let delete = app.descendants(matching: .any)["chat.menu.deleteForMe"].firstMatch
        XCTAssertTrue(delete.waitFor(timeout: 5), "the menu offers Delete for Me")
        pause(0.6)
        shot("dfm-a-chat-menu-theirs")
        delete.tap()
        XCTAssertTrue(theirs.waitForAbsence(timeout: 5), "the message leaves")
        pause(1.2)
        shot("dfm-b-chat-after")

        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 5))
        tapAtFrame(app, field)
        field.typeText("On my way")
        app.buttons["chat.composer.send"].firstMatch.tap()
        let own = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'chat.bubble.own' AND label CONTAINS %@", "On my way")
        ).firstMatch
        XCTAssertTrue(own.waitFor(timeout: 5), "the new message shows")
        pause(1.5)
        pressAtFrame(app, own, at: CGPoint(x: own.frame.width - 44, y: min(20, own.frame.height / 2)))
        XCTAssertTrue(app.descendants(matching: .any)["chat.menu.unsend"].firstMatch.waitFor(timeout: 5), "Undo Send shows")
        XCTAssertTrue(delete.exists, "and Delete for Me")
        pause(0.6)
        shot("dfm-c-chat-menu-own")
        delete.tap()
        XCTAssertTrue(own.waitForAbsence(timeout: 5), "the own message leaves")
        pause(1)

        openInfo(app)
        pause(1.5)
        let tile = app.descendants(matching: .any).matching(identifier: "chat.gallery.tile").allElementsBoundByIndex.first { $0.isHittable }
        XCTAssertNotNil(tile, "a tile on screen to hold")
        tile?.press(forDuration: 0.8)
        let galleryDelete = app.buttons["chat.gallery.deleteForMe"].firstMatch
        XCTAssertTrue(galleryDelete.waitFor(timeout: 5), "the tile's menu offers Delete for Me")
        pause(0.6)
        shot("dfm-d-gallery-menu")
        galleryDelete.tap()
        pause(1.5)
        shot("dfm-e-gallery-after")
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
        XCTAssertTrue(app.descendants(matching: .any)["chat.gallery.tabs"].firstMatch.waitFor(timeout: 30), "Info shows its tabs")
        return app
    }

    private func dismissSearch(_ app: XCUIApplication) {
        let cancel = app.buttons["search.cancel"].firstMatch
        if cancel.waitFor(timeout: 3) { tapAtFrame(app, cancel) }
        XCTAssertTrue(app.descendants(matching: .any)["chat.messages"].firstMatch.waitFor(timeout: 30), "the chat shows")
    }

    private func openInfo(_ app: XCUIApplication) {
        let title = app.descendants(matching: .any).matching(identifier: "chat.title")
        _ = title.firstMatch.waitFor(timeout: 10)
        tapAtFrame(app, title.allElementsBoundByIndex.first { !$0.frame.isEmpty } ?? title.firstMatch)
        XCTAssertTrue(app.descendants(matching: .any)["chat.gallery.tabs"].firstMatch.waitFor(timeout: 10), "Info shows its tabs")
    }

    private func pick(_ app: XCUIApplication, _ name: String) {
        let tabs = app.segmentedControls["chat.gallery.tabs"].firstMatch
        if tabs.waitFor(timeout: 5) { tabs.buttons[name].tap() }
    }

    private func shot(_ name: String) { attachEveryScreen(name) }

    /// A long press at `point` inside `element`'s frame, in the window's coordinates (as
    /// `tapAtFrame`), so it lands on the Duo's inner screen too.
    private func pressAtFrame(_ app: XCUIApplication, _ element: XCUIElement, at point: CGPoint) {
        let window = app.windows.firstMatch
        let frame = element.frame
        guard window.exists, !frame.isEmpty else { return element.press(forDuration: 0.9) }
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.minX + point.x - window.frame.minX, dy: frame.minY + point.y - window.frame.minY))
            .press(forDuration: 0.9)
    }

    /// A tap at the middle of `element`'s frame, in the window's coordinates: the window and the
    /// elements share axes on every screen, where an element's own tap missed on the Duo's inner
    /// screen (its app frame is in the screen's portrait axes).
    private func tapAtFrame(_ app: XCUIApplication, _ element: XCUIElement) {
        let window = app.windows.firstMatch
        let frame = element.frame
        guard window.exists, !frame.isEmpty else { return element.tap() }
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.midX - window.frame.minX, dy: frame.midY - window.frame.minY)).tap()
    }
}
