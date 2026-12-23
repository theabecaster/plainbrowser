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
        // The middle of the picture (the row is as wide as the chat; its own bubble trails).
        bubble.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.4)).withOffset(CGVector(dx: -140, dy: 0)).tap()
        XCTAssertTrue(app.buttons["viewer.close"].firstMatch.waitForExistence(timeout: 5), "the middle plays, it does not cancel")
        pause(2)
        shot("video-playing-1")
        // Past the moment its smaller file takes the picked one's place: it goes on.
        pause(5)
        shot("video-playing-2")
        XCTAssertFalse(app.buttons["viewer.play"].firstMatch.exists, "no failure brought Play back")
        let first = middle(), later: Data? = { pause(1); return middle() }()
        XCTAssertNotEqual(first, later, "the picture moves")
        // Turned on its side it goes on.
        XCUIDevice.shared.orientation = .landscapeLeft
        pause(1.5)
        shot("video-side")
        XCTAssertFalse(app.buttons["viewer.play"].firstMatch.exists, "a turn does not stop it")
        XCUIDevice.shared.orientation = .portrait
        pause(1.5)
        center(app).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.98)))
        XCTAssertTrue(app.buttons["viewer.close"].firstMatch.waitForNonExistence(timeout: 5))
        pause(6)
        shot("video-sent")
        XCTAssertTrue(bubble.exists, "it went")
        XCTAssertFalse(bubble.label.contains("Sending"), bubble.label)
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
            try XCTUnwrap(sent).coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.4)).withOffset(CGVector(dx: -110, dy: 0)).tap()
            let pausing = app.buttons["viewer.playPause"].firstMatch
            XCTAssertTrue(pausing.waitForExistence(timeout: 5))
            pausing.tap()
            for (name, side) in [("up", UIDeviceOrientation.portrait), ("side", .landscapeLeft)] {
                XCUIDevice.shared.orientation = side
                pause(1.5)
                shot("row-\(what)-\(name)-shown")
                assertOneClose(app, 1)
                XCTAssertTrue(app.sliders["viewer.timeline"].firstMatch.exists)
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

    /// The middle of the screen as it looks now (no clock in it).
    private func middle() -> Data? {
        guard let image = XCUIScreen.main.screenshot().image.cgImage else { return nil }
        let box = CGRect(x: 0, y: image.height * 2 / 5, width: image.width, height: image.height / 5)
        return image.cropping(to: box).flatMap { UIImage(cgImage: $0).pngData() }
    }

    private func center(_ app: XCUIApplication) -> XCUICoordinate { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)) }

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
