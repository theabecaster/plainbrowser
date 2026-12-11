#if DEBUG
import XCTest

/// A message just sent shows above the composer in a long, busy group (owner, 2026-12-10, the
/// TestFlight build: "the message I just sent would go under the text field"). The made-up long
/// group (`-PlainMessagesDesign scroll`): 3,000 messages read through the store's window of 60,
/// someone writing every 1.5 s. The keyboard is up, the person reads a little above the newest
/// message, and sends three in a row: each shows whole above the field. Debug builds. Each send's
/// shot is attached (`send-scroll-<n>`), for the matrix's contact sheets.
@MainActor
final class ChatSendScrollTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = true
    }

    func testSendsWhileReadingAboveShowAboveTheField() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "scroll", "-PlainMessagesOpen", "conversation:0"]
        app.launch()
        let history = app.descendants(matching: .any).matching(identifier: "chat.messages").firstMatch
        XCTAssertTrue(history.waitFor(timeout: 30), "the long group opens")
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 10))
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5), "the keyboard comes up")
        pause(1)
        for number in 1...3 {
            // A little above the newest message, as a person reading back a few lines.
            let top = history.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
            let lower = history.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
            top.press(forDuration: 0.05, thenDragTo: lower, withVelocity: .slow, thenHoldForDuration: 0.1)
            pause(0.6)
            let text = "Sent while reading \(number)"
            if !app.keyboards.firstMatch.exists { field.tap() }
            field.typeText(text)
            app.buttons["chat.composer.send"].firstMatch.tap()
            let bubble = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
            XCTAssertTrue(bubble.waitFor(timeout: 5), "\(text): its bubble is there")
            pause(0.8)
            shot("send-scroll-\(number)", app)
            let composerTop = field.frame.minY
            XCTAssertLessThanOrEqual(bubble.frame.maxY, composerTop, "\(text): whole above the field (\(bubble.frame), field at \(composerTop))")
            XCTAssertGreaterThan(bubble.frame.minY, history.frame.minY, "\(text): on screen (\(bubble.frame))")
        }
    }

    /// The frame strip of one send while reading a little above (`PLAIN_CAPTURE=1` only): the
    /// app's motion at a quarter speed, shot after shot from the tap on, with no query between
    /// shots. The bubble rises from the composer and the history goes to it, no pop, no jump.
    func testCaptureSendStrip() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "scroll", "-PlainMessagesOpen", "conversation:0", "-PlainAnimationSpeed", "0.25"]
        app.launch()
        let history = app.descendants(matching: .any).matching(identifier: "chat.messages").firstMatch
        XCTAssertTrue(history.waitFor(timeout: 30), "the long group opens")
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 10))
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 10), "the keyboard comes up")
        let top = history.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        top.press(forDuration: 0.05, thenDragTo: history.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55)), withVelocity: .slow, thenHoldForDuration: 0.1)
        if !app.keyboards.firstMatch.exists { field.tap() }
        field.typeText("On my way, five minutes")
        let send = app.buttons["chat.composer.send"].firstMatch
        let before = XCUIScreen.main.screenshot()
        send.tap()
        var shots = [before]
        let start = Date()
        while Date().timeIntervalSince(start) < 4, shots.count < 25 { shots.append(XCUIScreen.main.screenshot()) }
        for (index, image) in shots.enumerated() {
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = String(format: "send-strip-%02d", index)
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    private func shot(_ name: String, _ app: XCUIApplication) {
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
