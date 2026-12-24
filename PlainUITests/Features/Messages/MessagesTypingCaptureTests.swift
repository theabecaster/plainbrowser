import XCTest

/// Captures of the typing bubble on made-up data (`-PlainMessagesDesign typing`): the list's rows,
/// and a DM and a group whose bubbles play through their states (there at the open, a message
/// taking its place, arriving, a second person joining, leaving). It skips itself unless
/// `PLAIN_CAPTURE=1` reaches the runner. The walks run at a quarter speed
/// (`-PlainAnimationSpeed 0.25`) and mark `/tmp/plain-typing-walk.flag` while they play, for a
/// screen recording on the test Mac: its frames are the strips.
///
/// The walks ask the app nothing: the bubble's dots are a loop, and a query would wait for it.
@MainActor
final class MessagesTypingCaptureTests: XCTestCase {
    private static let flag = "/tmp/plain-typing-walk.flag"

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
    }

    /// The list: a pinned person, a row and a group say who is typing.
    func testCapture1List() throws {
        let app = launch(["-PlainMessagesOpen", "list"])
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30), "Messages opens on its list")
        pause(2)
        shot("typing-list")
        app.terminate()
    }

    /// Ana's DM: the bubble is there, her message takes its place, it arrives again, it leaves.
    func testCapture2DirectMessage() throws {
        walk("dm", conversation: 0, seconds: 16)
    }

    /// Run club: Sam, then Ivy too, Sam's message while Ivy still writes, Ivy stops, both again.
    func testCapture3Group() throws {
        walk("group", conversation: 1, seconds: 20)
    }

    private func walk(_ name: String, conversation: Int, seconds: Double) {
        FileManager.default.createFile(atPath: Self.flag, contents: Data())
        defer { try? FileManager.default.removeItem(atPath: Self.flag) }
        let app = launch(["-PlainMessagesOpen", "conversation:\(conversation)", "-PlainAnimationSpeed", "0.25"])
        let start = Date()
        var index = 0
        while Date().timeIntervalSince(start) < seconds + 8 {
            shot(String(format: "typing-\(name)-%02d", index))
            index += 1
            Thread.sleep(forTimeInterval: 0.4)
        }
        app.terminate()
    }

    private func launch(_ extra: [String]) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "typing"] + extra
        app.launch()
        return app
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
