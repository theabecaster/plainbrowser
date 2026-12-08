import XCTest

/// Messages in the side pane after a cold launch with the pane open (TestFlight 2612070846, owner
/// 2026-12-07: "I don't see messages tab at all in the side lane in the iPhone Duo"). The pane comes
/// back with the window before the app's Messages service exists (it is made after the first
/// frame); the picker read that once and left Messages out until the next launch without the pane.
/// Real Messages, no design fixtures: the fixtures make the model on first ask and hid the race.
/// Wide screens only (the Duo's inner screen, an iPad); elsewhere it skips.
/// Captures: `scripts/matrix.sh --rows duo-inner,duo-inner-dark -only-testing:PlainUITests/SidePaneMessagesLaunchTests`.
@MainActor
final class SidePaneMessagesLaunchTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        continueAfterFailure = false
        server = try TestServer()
        try server.start()
    }

    override func tearDown() async throws {
        server?.stop()
    }

    func testMessagesIsInThePickerAfterAColdLaunchWithThePaneOpen() throws {
        // A first run leaves the pane open on History.
        var app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestStore", "-PlainResetStore", "-PlainSidePane", "history"]
        app.launch()
        app.go(to: server.address("/long"), heading: "Long Read")
        guard app.descendants(matching: .any)["sidePane.picker"].firstMatch.waitFor(timeout: 20) else {
            app.terminate()
            throw XCTSkip("no side pane on this screen")
        }
        pause(1)
        XCUIApplication.leaveForAnotherApp()
        app.waitForBackground()
        app.terminate()

        // The cold launch: the pane comes back open, built before Messages' service.
        app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestStore"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["sidePane.picker"].firstMatch.waitFor(timeout: 15), "the pane comes back open")
        let messages = app.buttons["sidePane.section.messages"].firstMatch
        XCTAssertTrue(messages.waitFor(timeout: 10), "Messages is in the picker after a cold launch")
        XCTAssertTrue(app.buttons["sidePane.section.history"].firstMatch.isSelected, "History, the section left open, is still selected")
        pause(2)
        shot("pane-cold-launch")
        messages.tap()
        XCTAssertTrue(messagesContent(app).waitFor(timeout: 10), "Messages' content in the pane")
        pause(2)
        shot("pane-cold-launch-messages")
        XCUIApplication.leaveForAnotherApp()
        app.waitForBackground()
        app.terminate()

        // A cold launch with the pane on Messages: the section, shown before the service, fills
        // once it arrives.
        app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestStore"]
        app.launch()
        XCTAssertTrue(app.buttons["sidePane.section.messages"].firstMatch.waitFor(timeout: 15), "the pane comes back on Messages")
        XCTAssertTrue(messagesContent(app).waitFor(timeout: 10), "Messages' content fills after a cold launch on it")
        XCTAssertTrue(app.buttons["sidePane.section.messages"].firstMatch.isSelected)
        pause(2)
        shot("pane-cold-launch-on-messages")
        app.terminate()
    }

    /// Messages' interface in the pane (its list, or its own view while the account loads).
    private func messagesContent(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN %@", ["messages", "messages.list"])).firstMatch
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
