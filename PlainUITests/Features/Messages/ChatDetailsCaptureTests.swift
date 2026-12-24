import XCTest

/// Captures of a chat's top bar and its Info (lane chat-details-design, 2026-12-18): every state
/// the two show, for the before and after sheets. A DM with a photo and without, a muted one,
/// one with almost nothing in it, a group with a photo and its members, a long name, a chat with
/// thousands of items, and Plain Team's; then the push and the pop at a quarter speed, so the
/// title's move is seen frame by frame. It skips itself unless `PLAIN_CAPTURE=1` reaches the
/// runner. Run it through `scripts/matrix.sh --rows 17,17-dark,duo-outer,duo-outer-dark
/// -only-testing:PlainUITests/ChatDetailsCaptureTests` (the inner rows on a fold host).
@MainActor
final class ChatDetailsCaptureTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
    }

    /// Ana (pinned, a photo), Mia (muted, a photo), Leo (no photo, two messages).
    func testCapture1DirectChats() throws {
        let app = launch("standard")
        for (name, shotName) in [("Ana Reyes", "dm-photo"), ("Mia", "dm-muted"), ("Leo", "dm-few")] {
            openChat(app, named: name)
            shot("details-\(shotName)-thread")
            openInfo(app)
            shot("details-\(shotName)-info")
            closeInfo(app)
            goBack(app)
        }
        app.terminate()
    }

    /// Run club: a group with a photo, the user its admin; Info, then scrolled to the gallery.
    func testCapture2Group() throws {
        let app = launch("standard", extra: ["-PlainMessagesGroupPhoto", "preset"])
        openChat(app, named: "Run club")
        shot("details-group-thread")
        openInfo(app)
        shot("details-group-info")
        let list = app.descendants(matching: .any)["chat.info.list"].firstMatch
        if list.waitFor(timeout: 3) {
            list.swipeUp(velocity: .slow)
            pause(1.2)
            shot("details-group-info-scrolled")
        }
        app.terminate()
    }

    /// The longest names the fixtures have: a person and a group without a photo.
    func testCapture3LongNames() throws {
        let app = launch("crowd")
        for (name, shotName) in [("Tomás Okonkwo-Bright", "long-dm"), ("Saturday football", "long-group")] {
            openChat(app, named: name)
            shot("details-\(shotName)-thread")
            openInfo(app)
            shot("details-\(shotName)-info")
            closeInfo(app)
            goBack(app)
        }
        app.terminate()
    }

    /// Trail crew: a group of six with 3,000 items in its gallery.
    func testCapture4ManyItems() throws {
        let app = launch("gallery")
        openChat(app, named: "Trail")
        shot("details-many-thread")
        openInfo(app)
        shot("details-many-info")
        app.terminate()
    }

    /// Plain Team's help chat: its header and its Info.
    func testCapture5PlainTeam() throws {
        let app = launch("team")
        openChat(app, named: "Plain Team")
        shot("details-team-thread")
        openInfo(app)
        shot("details-team-info")
        app.terminate()
    }

    /// The push into a chat and the pop back, at a quarter speed: the title's move, frame by frame.
    func testCapture6Transition() throws {
        let app = launch("standard", extra: ["-PlainAnimationSpeed", "0.25"])
        let row = chatRow(app, named: "Ana Reyes")
        XCTAssertTrue(row.waitFor(timeout: 10), "Ana's row")
        tapAtFrame(app, row)
        burst("details-push", seconds: 2.4)
        pause(1)
        let back = app.buttons["chat.back"].firstMatch
        if back.waitFor(timeout: 5) {
            tapAtFrame(app, back)
            burst("details-pop", seconds: 2.4)
        }
        app.terminate()
    }

    // MARK: Pieces

    private func launch(_ scenario: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainMessagesDesign", scenario, "-PlainMessagesOpen", "list", "-PlainNoLaunchSearch", "-PlainFixturePhotos",
        ] + extra
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30), "the list shows")
        pause(1)
        return app
    }

    private func chatRow(_ app: XCUIApplication, named name: String) -> XCUIElement {
        let rows = app.descendants(matching: .any).matching(
            NSPredicate(format: "(identifier == 'messages.pinned' OR identifier == 'messages.row') AND label BEGINSWITH %@", name)
        )
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        for _ in 0..<6 where !(rows.allElementsBoundByIndex.contains { $0.isHittable }) { list.swipeUp(velocity: .slow) }
        return rows.allElementsBoundByIndex.first { $0.isHittable } ?? rows.firstMatch
    }

    private func openChat(_ app: XCUIApplication, named name: String) {
        let row = chatRow(app, named: name)
        XCTAssertTrue(row.waitFor(timeout: 10), "\(name)'s row")
        tapAtFrame(app, row)
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 10), "\(name)'s chat")
        pause(1.5)
    }

    private func openInfo(_ app: XCUIApplication) {
        let title = app.descendants(matching: .any).matching(identifier: "chat.title")
        _ = title.firstMatch.waitFor(timeout: 10)
        tapAtFrame(app, title.allElementsBoundByIndex.first { $0.isHittable } ?? title.firstMatch)
        XCTAssertTrue(app.descendants(matching: .any)["chat.info.list"].firstMatch.waitFor(timeout: 10), "Info shows")
        pause(1.5)
    }

    private func closeInfo(_ app: XCUIApplication) {
        let done = app.buttons[L("Done")].firstMatch
        if done.waitFor(timeout: 3) { tapAtFrame(app, done) }
        pause(1)
    }

    private func goBack(_ app: XCUIApplication) {
        let back = app.buttons["chat.back"].firstMatch
        if back.waitFor(timeout: 3), back.isHittable { tapAtFrame(app, back) }
        pause(1)
    }

    /// Shots as fast as the screen gives them, for `seconds`.
    /// Info's bar takes the chat's name once the header scrolls under it (a crossfade, here at a
    /// quarter speed): the rest state, then small held drags up, each followed by a burst whose
    /// names carry the milliseconds since the drag ended, so two frames mid-fade can be picked
    /// about 150 ms apart (lead design review, 2026-12-18).
    func testCapture7BarTitleFade() throws {
        // A tenth of the speed: the 0.2 s crossfade takes 2 s, so frames land inside it.
        let app = launch("gallery", extra: ["-PlainAnimationSpeed", "0.1"])
        openChat(app, named: "Trail")
        openInfo(app)
        let list = app.collectionViews["chat.info.list"].firstMatch
        XCTAssertTrue(list.waitFor(timeout: 10), "Info's list")
        // A phone's sheet opens at its middle height: the first drag up grows it, and the list
        // starts scrolling only at the full height.
        if app.windows.firstMatch.frame.width < 600 {
            let grabber = app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: app.windows.firstMatch.frame.midX, dy: list.frame.minY - 50))
            grabber.press(forDuration: 0.05, thenDragTo: grabber.withOffset(CGVector(dx: 0, dy: -500)), withVelocity: .fast, thenHoldForDuration: 0.2)
        }
        pause(4)
        // The widest screen: the Duo's inner one when it is open, the phone's only one.
        frameScreen = XCUIScreen.screens.max { $0.screenshot().image.size.width < $1.screenshot().image.size.width }
        shot("details-bar-rest-top")
        for step in 0..<14 {
            let from = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
            let to = from.withOffset(CGVector(dx: 0, dy: -22))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0)
            timedBurst(String(format: "details-bar-step%02d", step), seconds: 2.6)
        }
        pause(3)
        shot("details-bar-rest-scrolled")
        app.terminate()
    }

    private var frameScreen: XCUIScreen?

    private func timedBurst(_ name: String, seconds: TimeInterval) {
        let start = Date()
        var index = 0
        while Date().timeIntervalSince(start) < seconds {
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            let attachment = XCTAttachment(screenshot: (frameScreen ?? XCUIScreen.main).screenshot())
            attachment.name = String(format: "\(name)-%02d-%04dms", index, ms)
            attachment.lifetime = .keepAlways
            add(attachment)
            index += 1
        }
    }

    private func burst(_ name: String, seconds: TimeInterval) {
        let start = Date()
        var index = 0
        while Date().timeIntervalSince(start) < seconds {
            shot(String(format: "\(name)-%02d", index))
            index += 1
        }
    }

    private func shot(_ name: String) { attachEveryScreen(name) }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// A tap at the middle of `element`'s frame, in the window's coordinates, so it lands on the
    /// Duo's inner screen too (`ChatGalleryCaptureTests.tapAtFrame`).
    private func tapAtFrame(_ app: XCUIApplication, _ element: XCUIElement) {
        let window = app.windows.firstMatch
        let frame = element.frame
        guard window.exists, !frame.isEmpty else { return element.tap() }
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.midX - window.frame.minX, dy: frame.midY - window.frame.minY)).tap()
    }
}
