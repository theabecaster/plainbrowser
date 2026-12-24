import XCTest

/// Frame strips of the top bar's motion on the inner screen (owner, 2026-12-07: after Go the
/// host's text "looks stretched weird for a slight second", and the sidebar toggle's transition
/// "stutters"): Go from the open field back to the resting pill, then the sidebar shown and
/// hidden, for the default layout and Tab Layout Left, animations at 12% speed. Skips itself
/// unless `PLAIN_CAPTURE=1` reaches the runner. Run it through
/// `scripts/matrix.sh --rows duo-inner-portrait -only-testing:PlainUITests/PillMotionCaptureTests`.
@MainActor
final class PillMotionCaptureTests: XCTestCase {
    private var server: TestServer!
    /// The inner screen: the largest (on a Duo the main screen is the outer one, off when open).
    private lazy var innerScreen: XCUIScreen? = XCUIScreen.screens.max { a, b in
        let x = a.screenshot().image.size, y = b.screenshot().image.size
        return x.width * x.height < y.width * y.height
    }

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        server = try TestServer()
        try server.start()
    }

    override func tearDown() async throws {
        server?.stop()
    }

    func testCapture1Go() throws {
        for layout in ["default", "left"] {
            // Go: the open field back to the resting pill. The app goes 3 s after Return
            // (`-PlainGoAfter`), so the screenshots are already running when the motion starts.
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainAnimationSpeed", "0.1", "-PlainGoAfter", "3"]
                + (layout == "default" ? [] : ["-PlainTabLayout", layout])
            app.launch()
            app.submit(server.address("/a"))
            app.waitForPage("Page A", timeout: 40)
            pause(4)
            shot("\(layout)-resting")
            app.buttons["addressPill"].firstMatch.tap()
            let field = app.textFields["searchField"]
            _ = field.waitFor(timeout: 10)
            pause(4)
            shot("\(layout)-editing")
            _ = innerScreen
            // A host of another length, so the resting label's width changes with the text.
            field.typeText("http://a-longer-host-name.127.0.0.1.nip.io:\(server.port)/b\n")
            burst("\(layout)-go", seconds: 8)
            app.terminate()
        }
    }

    /// The sidebar's toggle, pressed by the app itself at 10 s and 16 s
    /// (`-PlainSidebarToggleAfter`), on the start screen, the window slowed.
    func testCapture2Toggle() throws {
        for layout in ["left", "right"] {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainAnimationSpeed", "0.1", "-PlainTabLayout", layout, "-PlainSidebarToggleAfter", "10"]
            app.launch()
            _ = app.buttons["addressPill"].firstMatch.waitFor(timeout: 10)
            _ = innerScreen
            burst("\(layout)-toggle", seconds: 24)
            app.terminate()
        }
    }

    /// The pill's Messages glyph opening the side pane on Messages (signed in: the design
    /// fixtures) and closing it, pressed by the app itself at 25 s and 31 s
    /// (`-PlainMessagesGlyphAfter`), on a page, the window slowed.
    func testCapture3MessagesPane() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainAnimationSpeed", "0.1", "-PlainMessagesGlyphAfter", "25"]
        app.launch()
        let started = Date()
        app.submit(server.address("/a"))
        app.waitForPage("Page A", timeout: 20)
        _ = innerScreen
        // Up to the first press, then through both.
        let wait = 23 - Date().timeIntervalSince(started)
        if wait > 0 { pause(wait) }
        burst("default-pane", seconds: 16)
        app.terminate()
    }

    /// Screenshots back to back for `seconds`, numbered.
    private func burst(_ name: String, seconds: TimeInterval) {
        let screen = innerScreen ?? XCUIScreen.main
        let end = Date().addingTimeInterval(seconds)
        var frame = 0
        while Date() < end {
            let image = screen.screenshot()
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = String(format: "\(name)-%02d", frame)
            attachment.lifetime = .keepAlways
            add(attachment)
            frame += 1
        }
    }

    private func shot(_ name: String) { attachEveryScreen(name) }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
