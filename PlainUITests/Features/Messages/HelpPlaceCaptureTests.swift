import XCTest

/// Captures of Plain Team's place marks (docs/research/team-friend-design.md §6.3) for design
/// review: a marked Settings row and a marked page sheet tile, and frame strips of a place opening
/// with its mark (`-PlainAnimationSpeed`: the window's animations, the marks and the waits between
/// steps run that much slower). It skips itself unless `PLAIN_CAPTURE=1` reaches the runner. Run
/// it through `scripts/matrix.sh --rows 17,17-motion -only-testing:PlainUITests/HelpPlaceCaptureTests`.
@MainActor
final class HelpPlaceCaptureTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        executionTimeAllowance = 900
        server = try startTestServer()
    }

    /// The mark at its height: Settings scrolled to AutoFill, More with Find on Page.
    func testCaptureMarks() {
        shotAtMark("settings.autofill", name: "help-mark-settings")
        shotAtMark("page.find", name: "help-mark-sheet", pages: ["/article"])
    }

    /// Frame strips: AutoFill in Settings (Settings rising over Messages, the row scrolled to and
    /// pulsing) and Content Blocking (Messages going, the page sheet, Site Settings' menu with the
    /// item marked). On the `17-motion` row they are the Reduce Motion form.
    func testCaptureStrips() {
        strip("settings.autofill", name: "settings")
        strip("page.contentBlocking", name: "blocking", pages: ["/article"])
    }

    // MARK: Pieces

    private func launch(_ id: String, pages: [String], speed: String) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainMessagesDesign", "standard", "-PlainPassport", "installed", "-PlainHelpPlace", id, "-PlainAnimationSpeed", speed,
        ]
        if !pages.isEmpty { app.launchArguments += ["-PlainOpen", pages.map { "http://" + server.address($0) }.joined(separator: ",")] }
        app.launch()
        return app
    }

    private func probe(_ app: XCUIApplication, _ id: String) -> Bool {
        let probes = app.descendants(matching: .any).matching(identifier: "helpPlace.mark")
        return (0..<probes.count).contains { HelpPlaceDriver.probedPlace(probes.element(boundBy: $0)) == id }
    }

    /// The window at the mark's height: slowed to a quarter, the shot comes as the probe shows.
    private func shotAtMark(_ id: String, name: String, pages: [String] = []) {
        let app = launch(id, pages: pages, speed: "0.25")
        XCTAssertTrue(waitUntil(timeout: 60) { probe(app, id) }, "\(id) marked")
        attachEveryScreen(name)
        app.terminate()
    }

    /// From Messages on screen to well after the mark: every frame the runner can take.
    private func strip(_ id: String, name: String, pages: [String] = []) {
        let app = launch(id, pages: pages, speed: "0.2")
        // A page's place can leave Messages before the first poll on a fast simulator: the strip
        // starts at Messages or, failing that, already on the way to the place.
        let messages = app.descendants(matching: .any)["messages"].firstMatch
        XCTAssertTrue(waitUntil(timeout: 60) { messages.exists || probe(app, id) }, "Messages or the place shows")
        let start = Date()
        var frame = 0
        var markedAt: Date?
        while Date().timeIntervalSince(start) < 60, frame < 160 {
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = String(format: "strip-\(name)-%03d", frame)
            attachment.lifetime = .keepAlways
            add(attachment)
            frame += 1
            if markedAt == nil, frame % 4 == 0, probe(app, id) { markedAt = Date() }
            if let markedAt, Date().timeIntervalSince(markedAt) > 3.5 { break }
        }
        XCTAssertNotNil(markedAt, "\(id) marked")
        app.terminate()
    }
}
