import XCTest

/// "Plain" in a real share sheet (docs/decisions.md, "Share sheet: a card sized to its content"):
/// Plain's own share sheet lists its share extension, so a page shared from Plain opens the real
/// extension, presented by the system. Proves what the hosted captures (`ShareSheetTests`) can't:
/// the system presents the extension over the full screen, so its card sits at the foot of the
/// screen over the dimmed host app, and a tap above the card closes it. Simulator only; runs on
/// request (`PLAIN_CAPTURE=1`, through scripts/matrix.sh with `-only-testing:` this class).
@MainActor
final class ShareExtensionLiveTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("simulator only")
        #endif
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
    }

    func testTheExtensionIsACardOverTheHostApp() throws {
        server = try startTestServer()
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore"]
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 10))
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        app.buttons["more"].firstMatch.tap()
        let share = app.buttons["menu.share"]
        XCTAssertTrue(share.waitFor(timeout: 5))
        share.tap()
        let copy = app.cells.matching(NSPredicate(format: "label == 'Copy'")).firstMatch
        XCTAssertTrue(copy.waitFor(timeout: 8), "the share sheet is up")
        pause(1.0)
        attachMainScreen("live-share-sheet")

        // The app row: Plain's own extension, by its display name ("Plain", "Plain Dev").
        let plain = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Plain' AND elementType IN {9, 75}")).firstMatch
        var tries = 0
        // An app the row always has: where the row is, to scroll it.
        let known = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label IN {'Reminders', 'Messages', 'Mail', 'Notes', 'Safari'}")).firstMatch
        while !(plain.exists && plain.isHittable), tries < 8, known.exists || plain.exists {
            // Past the first apps (at large text, past the first two): the row scrolls sideways.
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let width = app.windows.firstMatch.frame.width
            let row = plain.exists ? plain.frame.midY : known.frame.midY
            origin.withOffset(CGVector(dx: width * 0.85, dy: row))
                .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: width * 0.15, dy: row)))
            tries += 1
        }
        guard plain.waitFor(timeout: 5) else {
            attachMainScreen("live-no-plain-in-row")
            return XCTFail("Plain's extension is in its own share sheet's app row")
        }
        plain.tap()

        // The card: Cancel in its header, the link's two saves in its foot.
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitFor(timeout: 10), "the extension's card is up")
        let readLater = app.buttons["share.readLater"].firstMatch
        XCTAssertTrue(readLater.waitFor(timeout: 5))
        pause(1.0)
        attachMainScreen("live-card")
        let card = app.descendants(matching: .any)["share.card"].firstMatch
        XCTAssertTrue(card.exists, "the card is the extension's")
        let screen = app.windows.firstMatch.frame
        let frame = card.frame
        print("share live: card \(frame) on screen \(screen)")
        XCTAssertEqual(frame.maxY, screen.maxY, accuracy: 2, "the card sits on the screen's foot")
        XCTAssertLessThan(frame.height, screen.height * 0.75, "a short card: signed out, a link and its two saves")

        // A tap above the card is Cancel: the extension goes, the share sheet or the page is back.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap()
        pause(1.2)
        attachMainScreen("live-after-tap-outside")
        XCTAssertFalse(cancel.exists, "the card went")
        app.terminate()
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
