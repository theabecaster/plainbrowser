#if DEBUG
import XCTest

/// A video in a chat plays in Plain (owner, 2026-12-22): picked in Files it goes as a video, a tap
/// on its middle while it is still on its way plays it, and a swipe down closes it as it plays.
/// The made-up conversation (`-PlainMessagesDesign media`), so nothing leaves the simulator.
@MainActor
final class VideoViewerTests: XCTestCase {
    override func setUp() async throws { continueAfterFailure = false }

    override func tearDown() async throws { XCUIDevice.shared.orientation = .portrait }

    /// From Files, through the tray, and played before it has gone: it goes all the same.
    func testAVideoFromFilesPlaysWhileItIsSent() throws {
        let app = launch(["-PlainPickFiles", "one", "-PlainSlowUploads"])
        app.buttons["chat.composer.attach"].firstMatch.tap()
        let files = app.buttons["Files"].firstMatch
        XCTAssertTrue(files.waitForExistence(timeout: 5))
        files.tap()
        XCTAssertTrue(app.buttons["chat.composer.tray.remove"].firstMatch.waitForExistence(timeout: 20), "the pick waits in the tray")
        shot("video-tray")
        app.buttons["chat.composer.send"].firstMatch.tap()
        let sent = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'chat.bubble.own' AND label CONTAINS 'Video'")).allElementsBoundByIndex.last
        let bubble = try XCTUnwrap(sent, "it went as a video, not a file")
        pause(1.5)
        shot("video-sending")
        tapPicture(of: bubble, in: app, fromTrailing: 140)
        XCTAssertTrue(app.buttons["viewer.close"].firstMatch.waitForExistence(timeout: 5), "the middle plays, it does not cancel")
        pause(2)
        shot("video-playing-1")
        // Past the moment its smaller file takes the picked one's place: it goes on.
        pause(5)
        shot("video-playing-2")
        XCTAssertFalse(app.buttons["viewer.play"].firstMatch.exists, "no failure brought Play back")
        let first = screens(), later = { pause(1); return screens() }()
        XCTAssertNotEqual(first, later, "the picture moves")
        // Turned on its side it goes on.
        XCUIDevice.shared.orientation = .landscapeLeft
        pause(1.5)
        shot("video-side")
        XCTAssertFalse(app.buttons["viewer.play"].firstMatch.exists, "a turn does not stop it")
        XCUIDevice.shared.orientation = .portrait
        pause(1.5)
        center(app).press(forDuration: 0.05, thenDragTo: center(app, down: 0.98))
        XCTAssertTrue(app.buttons["viewer.close"].firstMatch.waitForNonExistence(timeout: 5))
        pause(6)
        shot("video-sent")
        XCTAssertTrue(bubble.exists, "it went")
        XCTAssertFalse(bubble.label.contains("Sending"), bubble.label)
    }

    /// What waits in the tray opens before it is sent (owner, 2026-12-23): the same viewer, with
    /// nothing a message has, and the words, the picks and the keyboard as they were after it.
    func testAPickOpensFromTheTrayBeforeItIsSent() throws {
        let app = launch(["-PlainPickFiles", "mixed"])
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Look")
        app.buttons["chat.composer.attach"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Files"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["Files"].firstMatch.tap()
        let crosses = app.buttons.matching(identifier: "chat.composer.tray.remove")
        XCTAssertTrue(crosses.element(boundBy: 4).waitForExistence(timeout: 20), "all five wait in the tray")
        let film = app.descendants(matching: .any)["chat.composer.tray.open"].firstMatch
        XCTAssertTrue(film.waitForExistence(timeout: 20))
        pause(1)
        shot("tray-five-end")
        app.descendants(matching: .any)["chat.composer.tray"].firstMatch.swipeRight()
        pause(1)
        shot("tray-five-start")
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        pause(1)
        shot("tray-five-keyboard")
        film.tap()
        let close = app.buttons["viewer.close"].firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 5), "a tap opens it")
        XCTAssertTrue(app.buttons["viewer.playPause"].firstMatch.waitForExistence(timeout: 5), "and it plays")
        XCTAssertFalse(app.buttons["viewer.save"].firstMatch.exists)
        XCTAssertFalse(app.buttons["viewer.share"].firstMatch.exists)
        shot("tray-viewer")
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "the keyboard is back")
        XCTAssertEqual(field.value as? String, "Look")
        XCTAssertEqual(crosses.count, 5)
        pause(1)
        shot("tray-after")
        crosses.firstMatch.tap()
        XCTAssertTrue(crosses.element(boundBy: 4).waitForNonExistence(timeout: 5), "its × takes one out, and opens nothing")
        XCTAssertFalse(close.exists)
        // Closed and sent in one breath: all four go, the watched one with them.
        film.tap()
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        close.tap()
        app.buttons["chat.composer.send"].firstMatch.tap()
        XCTAssertTrue(crosses.firstMatch.waitForNonExistence(timeout: 5), "the tray is empty")
        XCTAssertFalse(close.exists)
        XCTAssertNotEqual(field.value as? String, "Look")
    }

    /// Pictures of one pick at a time, upright and on its side, with the keyboard.
    func testOnePickInTheTray() throws {
        for what in ["upright", "one", "photo"] {
            let app = launch(["-PlainPickFiles", what])
            app.buttons["chat.composer.attach"].firstMatch.tap()
            XCTAssertTrue(app.buttons["Files"].firstMatch.waitForExistence(timeout: 5))
            app.buttons["Files"].firstMatch.tap()
            XCTAssertTrue(app.descendants(matching: .any)["chat.composer.tray.open"].firstMatch.waitForExistence(timeout: 20))
            pause(1)
            shot("tray-\(what)")
            app.textViews["chat.composer.field"].firstMatch.tap()
            pause(1.5)
            shot("tray-\(what)-keyboard")
            XCUIDevice.shared.orientation = .landscapeLeft
            pause(1.5)
            shot("tray-\(what)-side")
            // Down again: the tile takes its other face with the keyboard's own move.
            XCUIDevice.shared.orientation = .portrait
            pause(1)
            // From just above the tile: the open Duo's pane shows little of the history.
            let tile = app.descendants(matching: .any)["chat.composer.tray.open"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
            // Straight down: across the pane it would be a swipe, not the keyboard's.
            tile.withOffset(CGVector(dx: 60, dy: -24)).press(forDuration: 0.05, thenDragTo: tile.withOffset(CGVector(dx: 60, dy: 380)))
            XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
            XCUIDevice.shared.orientation = .landscapeLeft
            pause(1.5)
            shot("tray-\(what)-side-down")
            app.textViews["chat.composer.field"].firstMatch.tap()
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
            pause(1)
            XCUIDevice.shared.orientation = .portrait
            pause(1)
        }
    }

    /// One close button upright and on its side, with the controls shown and hidden.
    func testOneCloseButtonInEveryState() throws {
        for what in ["upright", "one"] {
            let app = launch(["-PlainPickFiles", what])
            app.buttons["chat.composer.attach"].firstMatch.tap()
            XCTAssertTrue(app.buttons["Files"].firstMatch.waitForExistence(timeout: 5))
            app.buttons["Files"].firstMatch.tap()
            XCTAssertTrue(app.buttons["chat.composer.tray.remove"].firstMatch.waitForExistence(timeout: 20))
            app.buttons["chat.composer.send"].firstMatch.tap()
            pause(4)
            let sent = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'chat.bubble.own' AND label CONTAINS 'Video'")).allElementsBoundByIndex.last
            tapPicture(of: try XCTUnwrap(sent), in: app, fromTrailing: 110)
            let pausing = app.buttons["viewer.playPause"].firstMatch
            XCTAssertTrue(pausing.waitForExistence(timeout: 5))
            pausing.tap()
            for (name, side) in [("up", UIDeviceOrientation.portrait), ("side", .landscapeLeft)] {
                XCUIDevice.shared.orientation = side
                pause(1.5)
                shot("row-\(what)-\(name)-shown")
                assertOneClose(app, 1)
                XCTAssertTrue(app.sliders["viewer.timeline"].firstMatch.exists)
                let viewer = app.descendants(matching: .any)["viewer"].firstMatch, row = app.descendants(matching: .any)["viewer.video"].firstMatch
                let airPlay = NSPredicate(format: "label CONTAINS[c] 'airplay' OR identifier CONTAINS[c] 'airplay'")
                XCTAssertEqual(row.buttons.matching(airPlay).count, 1, "VoiceOver hears AirPlay once: \(row.debugDescription)")
                XCTAssertEqual(row.images.matching(airPlay).count, 0, "Plain's icon is not heard: \(row.debugDescription)")
                XCTAssertEqual(row.frame.midX, viewer.frame.midX, accuracy: 1, "the row is in the window's middle")
                center(app).tap()
                pause(1)
                shot("row-\(what)-\(name)-hidden")
                assertOneClose(app, 0)
                center(app).tap()
                pause(1)
            }
            XCUIDevice.shared.orientation = .portrait
            pause(1.5)
            app.sliders["viewer.timeline"].firstMatch.adjust(toNormalizedSliderPosition: 0.9)
            pause(1)
            shot("row-\(what)-moved")
            // "0:09 / 0:10": near its end, and a play from there reaches it.
            let said = app.sliders["viewer.timeline"].firstMatch.value as? String ?? ""
            XCTAssertTrue(said.hasPrefix("0:08") || said.hasPrefix("0:09"), said)
            app.buttons["viewer.close"].firstMatch.tap()
            XCTAssertTrue(app.buttons["viewer.close"].firstMatch.waitForNonExistence(timeout: 5))
        }
    }

    /// The buttons that can be tapped now: a hidden bar's are at no opacity, so out of the tree.
    private func assertOneClose(_ app: XCUIApplication, _ count: Int, file: StaticString = #filePath, line: UInt = #line) {
        let labels = app.descendants(matching: .any)["viewer"].firstMatch.buttons.allElementsBoundByIndex.map { "\($0.identifier)|\($0.label)" }
        let closes = labels.filter { $0.lowercased().contains("close") || $0.hasSuffix("|Done") }
        XCTAssertEqual(closes.count, count, "\(labels)", file: file, line: line)
        XCTAssertFalse(closes.contains { !$0.hasPrefix("viewer.close") }, "\(labels)", file: file, line: line)
    }

    /// Every screen as it looks now: the open Duo's outer one is black. With the controls away there
    /// is no clock on them.
    private func screens() -> [Data] { XCUIScreen.screens.map { $0.screenshot().pngRepresentation } }

    /// The middle of what shows of the picture: on the open Duo the keyboard leaves the chat short,
    /// and the picture's top is under the chat's header. The row is as wide as the chat; its own
    /// bubble trails.
    private func tapPicture(of bubble: XCUIElement, in app: XCUIApplication, fromTrailing: CGFloat) {
        let row = bubble.frame, seen = row.intersection(app.descendants(matching: .any)["chat.messages"].firstMatch.frame)
        bubble.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0))
            .withOffset(CGVector(dx: -fromTrailing, dy: seen.minY - row.minY + seen.height * 0.4)).tap()
    }

    /// Of the viewer, not the app: the app has no frame of its own on the open Duo.
    private func center(_ app: XCUIApplication, down: Double = 0.35) -> XCUICoordinate {
        app.descendants(matching: .any)["viewer"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: down))
    }

    private func launch(_ extra: [String]) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "media", "-PlainMessagesOpen", "conversation:0"] + extra
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["chat.messages"].firstMatch.waitForExistence(timeout: 30), "the conversation opens")
        let cancel = app.buttons["search.cancel"].firstMatch
        if cancel.waitForExistence(timeout: 3), cancel.isHittable { cancel.tap() }
        return app
    }

    private func shot(_ name: String) {
        for screen in XCUIScreen.screens {
            let image = screen.screenshot()
            let a = XCTAttachment(screenshot: image)
            a.name = XCUIScreen.screens.count > 1 ? "\(name)-\(Int(image.image.size.width))x\(Int(image.image.size.height))" : name
            a.lifetime = .keepAlways
            add(a)
        }
    }

    private func pause(_ s: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(s)) }
}
#endif
