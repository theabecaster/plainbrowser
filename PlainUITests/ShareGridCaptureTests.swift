import XCTest

/// Captures of Send in Plain's people grid (owner feedback, 2026-12-07) on made-up friends
/// (`-PlainMessagesDesign crowd`): many friends, picks with a note (keyboard up), a live search
/// (keyboard up), a search that finds nobody, and the same at the largest text size. Skips itself
/// unless `PLAIN_CAPTURE=1` reaches the runner. Run it through
/// `scripts/matrix.sh --rows se,17,duo-inner,17-dark -only-testing:PlainUITests/ShareGridCaptureTests`.
@MainActor
final class ShareGridCaptureTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        server = try TestServer()
        try server.start()
    }

    override func tearDown() async throws {
        server?.stop()
    }

    func testCaptureSendInPlainGrid() throws {
        try capture(prefix: "sip", extraArguments: [])
    }

    func testCaptureSendInPlainGridLargestText() throws {
        try capture(prefix: "sip-ax5", extraArguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
    }

    private func capture(prefix: String, extraArguments: [String]) throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "crowd"] + extraArguments
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitForExistence(timeout: 20))
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitForExistence(timeout: 30))
        let more = app.buttons["more"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 10))
        more.tap()
        let send = app.buttons["menu.sendInPlain"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 10), "a page with someone to send to has Send in Plain")
        send.tap()
        let people = app.descendants(matching: .any).matching(identifier: "sendPage.person")
        XCTAssertTrue(people.firstMatch.waitForExistence(timeout: 10))
        pause(1.2)
        shot("\(prefix)-many")

        // Three picks, then a note: the composer rises with the keyboard.
        for index in [0, 2, 4] where people.element(boundBy: index).isHittable {
            people.element(boundBy: index).tap()
            pause(0.3)
        }
        pause(0.6)
        shot("\(prefix)-picked")
        let message = app.descendants(matching: .any).matching(identifier: "sendPage.message").firstMatch
        if message.waitForExistence(timeout: 5) {
            message.tap()
            message.typeText("Saturday, 10 am?")
            if !app.keyboards.firstMatch.exists { message.tap() }
            pause(0.8)
            shot("\(prefix)-picked-note")
        }

        // A live search with the keyboard up, then one that finds nobody.
        let search = app.descendants(matching: .any).matching(identifier: "sendPage.search").firstMatch
        if search.waitForExistence(timeout: 5) {
            search.tap()
            search.typeText("an")
            if !app.keyboards.firstMatch.exists { search.tap() }
            pause(0.8)
            shot("\(prefix)-search")
            search.typeText("zzq")
            pause(0.8)
            shot("\(prefix)-search-none")
        }
        app.terminate()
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
