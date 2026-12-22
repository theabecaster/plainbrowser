#if DEBUG
import XCTest

/// The swipes back slowly, for frame strips (docs/research/gestures-audit.md): a conversation's
/// edge swipe back to the list, Info's swipe down, Add Friends' edge swipe back to the Passport,
/// and Reader slid off its page. Each drag is slow and its start and end times are attached (`mark-…`, seconds since
/// 1970), so a screen recording made beside the run can be cut to them. Skips itself unless
/// `PLAIN_CAPTURE=1` reaches the runner.
@MainActor
final class SwipeBackCaptureTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        executionTimeAllowance = 600
    }

    func testCaptureSwipesBack() throws {
        // A conversation, back to the list by the edge.
        var app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "conversation:0"]
        app.launch()
        endLaunchSearch(app)
        let conversation = app.descendants(matching: .any).matching(identifier: "chat.conversation")
        XCTAssertTrue(conversation.firstMatch.waitFor(timeout: 20))
        pause(2)
        slowDrag(app, "conversation", from: CGVector(dx: 0, dy: 0.45), to: CGVector(dx: 0.9, dy: 0.45), edge: true)
        pause(1.5)
        // Info, down by its header.
        if let row = app.descendants(matching: .any).matching(identifier: "messages.row").allElementsBoundByIndex.first(where: { $0.isHittable }) {
            row.tap()
            pause(1.5)
            app.descendants(matching: .any).matching(identifier: "chat.title").allElementsBoundByIndex.first { $0.isHittable }?.tap()
            // Info's bar has no title at rest (chat-details-design): its middle, on Done's line.
            XCTAssertTrue(app.descendants(matching: .any)["chat.info.list"].firstMatch.waitFor(timeout: 5), "Info opened")
            pause(1.5)
            let title = app.buttons["Done"].firstMatch.frame
            let window = app.windows.firstMatch.frame
            slowDrag(app, "info", from: CGVector(dx: 0.5, dy: title.midY / window.height), to: CGVector(dx: 0.5, dy: 0.98), edge: false)
            pause(1.5)
        }
        app.terminate()

        // Add Friends on the Passport, back by the edge.
        app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", "add-pushed"]
        app.launch()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label == %@", L("Back"))).firstMatch.waitFor(timeout: 25), "Add Friends shows")
        pause(2)
        // From the sheet's own edge (centered beside the page on a wide screen).
        let window = app.windows.firstMatch.frame
        let sheet = app.descendants(matching: .any)["passport"].firstMatch.frame
        let left = sheet.isEmpty ? 0 : (sheet.minX - window.minX) / window.width
        let right = sheet.isEmpty ? 0.9 : (sheet.minX + sheet.width * 0.9 - window.minX) / window.width
        slowDrag(app, "addfriends", from: CGVector(dx: left, dy: 0.5), to: CGVector(dx: right, dy: 0.5), edge: true)
        pause(1.5)
        app.terminate()

        // Reader over an article, slid off by the edge to the page under it.
        let server = try startTestServer()
        defer { server.stop() }
        app = XCUIApplication.introSeen()
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen(timeout: 15))
        app.go(to: server.address("/pinch-article"), heading: "Pinch Article", timeout: 30)
        pause(1.5)
        app.buttons["more"].firstMatch.tap()
        let showReader = app.buttons["menu.reader"]
        XCTAssertTrue(showReader.waitFor(timeout: 3), "Show Reader is in the page menu")
        showReader.tap()
        XCTAssertTrue(app.webViews["readerView"].waitFor(timeout: 10), "the reader opened")
        pause(2)
        slowDrag(app, "reader", from: CGVector(dx: 0, dy: 0.5), to: CGVector(dx: 0.9, dy: 0.5), edge: true)
        pause(1.5)
        app.terminate()
    }

    // MARK: Pieces

    /// A drag at a walking pace, its start and end times attached as `mark-<name>-start/-end`.
    private func slowDrag(_ app: XCUIApplication, _ name: String, from: CGVector, to: CGVector, edge: Bool) {
        let window = app.windows.firstMatch
        var start = window.coordinate(withNormalizedOffset: from)
        if edge { start = start.withOffset(CGVector(dx: 1, dy: 0)) }
        mark("\(name)-start")
        start.press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: to),
                    withVelocity: XCUIGestureVelocity(260), thenHoldForDuration: 0.05)
        mark("\(name)-end")
    }

    private func mark(_ name: String) {
        let attachment = XCTAttachment(string: String(Date().timeIntervalSince1970))
        attachment.name = "mark-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func endLaunchSearch(_ app: XCUIApplication) {
        let cancel = app.buttons["search.cancel"].firstMatch
        guard cancel.waitFor(timeout: 3) else { return }
        // On the Duo's inner screen the button can read as not hittable while it is on screen:
        // by its place, then.
        if cancel.isHittable { cancel.tap() } else { cancel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
        pause(1)
    }
}
#endif
