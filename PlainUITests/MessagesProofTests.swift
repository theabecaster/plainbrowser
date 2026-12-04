import XCTest

/// The Messages phase 0 proof harnesses (docs/research/messages-proofs.md), Debug builds only.
/// They run on request (`PLAIN_PROOFS=1`), not in every Smoke run: the zoom flow, and a simulator
/// pass over the embed and card proofs whose results the job pulls from the app's container.
/// `PLAIN_PROOF_CAPTURE=1` slows the zoom flow down and prints wall-clock marks for 30 fps strips.
@MainActor
final class MessagesProofTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_PROOFS"] == "1", "proofs run on request only")
        continueAfterFailure = false
    }

    private var capturing: Bool { ProcessInfo.processInfo.environment["PLAIN_PROOF_CAPTURE"] == "1" }

    private func launch(_ proof: String, reset: Bool) -> XCUIApplication {
        let app = XCUIApplication.isolated()
        app.launchArguments += [IsolatedApplication.testStoreArgument, "-PlainIntroSeen", "YES", "-PlainProofs", proof]
        if reset { app.launchArguments.append("-PlainResetStore") }
        app.launch()
        return app
    }

    /// A line with the wall-clock time, so a recording can be cut around each touch.
    private func mark(_ name: String) {
        print("PROOFMARK \(name) \(Date().timeIntervalSince1970)")
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func firstCard(_ app: XCUIApplication) -> XCUIElement {
        let cards = app.descendants(matching: .any).matching(identifier: "proofCard")
        for index in 0..<cards.count {
            let card = cards.element(boundBy: index)
            if card.isHittable { return card }
        }
        return cards.firstMatch
    }

    /// Card → tab → Back (button) → card; card → tab → edge swipe → card; card → tab, relaunch,
    /// Back → card; card → tab, the card deleted, Back → the page fades.
    func testCardToTabAndBack() throws {
        let app = launch("zoom", reset: true)
        let conversation = app.descendants(matching: .any)["proofConversation"]
        XCTAssertTrue(conversation.waitForExistence(timeout: 15))
        pause(capturing ? 1.5 : 0.5)
        let still = XCTAttachment(screenshot: app.screenshot())
        still.name = "zoom-conversation"
        still.lifetime = .keepAlways
        add(still)
        let back = app.buttons["back"]

        // 1. Back button.
        mark("open-1")
        firstCard(app).tap()
        XCTAssertTrue(back.waitForExistence(timeout: 10))
        XCTAssertFalse(conversation.exists)
        pause(capturing ? 2.5 : 1)
        mark("back-button")
        back.tap()
        XCTAssertTrue(conversation.waitForExistence(timeout: 5))
        pause(capturing ? 1.5 : 0.5)

        // 2. The edge swipe.
        mark("open-2")
        firstCard(app).tap()
        XCTAssertTrue(back.waitForExistence(timeout: 10))
        pause(capturing ? 2.5 : 1)
        mark("back-swipe")
        let edge = app.windowPoint(CGVector(dx: 0.005, dy: 0.5))
        edge.press(forDuration: 0.05, thenDragTo: app.windowPoint(CGVector(dx: 0.75, dy: 0.5)),
                   withVelocity: XCUIGestureVelocity(capturing ? 500 : 900), thenHoldForDuration: 0)
        XCTAssertTrue(conversation.waitForExistence(timeout: 5))
        pause(capturing ? 1.5 : 0.5)

        // 3. After a relaunch: the restored tab still goes back into its card.
        mark("open-3")
        firstCard(app).tap()
        XCTAssertTrue(back.waitForExistence(timeout: 10))
        pause(1.5)
        app.terminate()
        let relaunched = launch("hub", reset: false)
        let close = relaunched.buttons["proofHubClose"].firstMatch
        if close.waitForExistence(timeout: 10) { close.tap() }
        let backAgain = relaunched.buttons["back"]
        XCTAssertTrue(backAgain.waitForExistence(timeout: 15))
        pause(capturing ? 2 : 1)
        mark("back-relaunch")
        backAgain.tap()
        let conversationAgain = relaunched.descendants(matching: .any)["proofConversation"]
        XCTAssertTrue(conversationAgain.waitForExistence(timeout: 5))
        pause(capturing ? 1.5 : 0.5)

        // 4. The card deleted while its tab is open: Back fades. The conversation opens at its
        // newest message on each launch, so the same card is first both times.
        relaunched.terminate()
        let second = launch("zoom", reset: false)
        XCTAssertTrue(second.descendants(matching: .any)["proofConversation"].waitForExistence(timeout: 15))
        pause(1)
        mark("open-4")
        firstCard(second).tap()
        XCTAssertTrue(second.buttons["back"].waitForExistence(timeout: 10))
        pause(1.5)
        second.terminate()
        let third = launch("zoom", reset: false)
        let shown = third.descendants(matching: .any)["proofConversation"]
        XCTAssertTrue(shown.waitForExistence(timeout: 15))
        pause(1)
        firstCard(third).press(forDuration: 1.2)
        let delete = third.buttons["proofDeleteMessage"]
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        delete.tap()
        pause(1)
        third.buttons["proofConversationClose"].tap()
        let thirdBack = third.buttons["back"]
        XCTAssertTrue(thirdBack.waitForExistence(timeout: 10))
        pause(capturing ? 2 : 1)
        mark("back-deleted")
        thirdBack.tap()
        XCTAssertTrue(shown.waitForExistence(timeout: 5))
        pause(1.5)
        let shot = XCTAttachment(screenshot: third.screenshot())
        shot.name = "zoom-after-deleted"
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// Walks the embed corpus in the simulator: shows each link, taps the embed once (a real
    /// touch for WebKit), waits, and moves on. Verdicts stay empty: the screen's own suggestion
    /// and the screenshots are the simulator's evidence; the lead's verdicts come from the Duo.
    func testWalkEmbeds() throws {
        let app = launch("embeds", reset: true)
        let metrics = app.staticTexts["embedMetrics"]
        XCTAssertTrue(metrics.waitForExistence(timeout: 15))
        let count = Int(ProcessInfo.processInfo.environment["PLAIN_PROOF_EMBEDS"] ?? "") ?? 38
        for index in 0..<count {
            pause(7)
            let web = app.webViews.firstMatch
            if web.exists { web.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)).tap() }
            pause(6)
            print("EMBED \(index) \(metrics.label.replacingOccurrences(of: "\n", with: " | "))")
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "embed-\(index)"
            shot.lifetime = .keepAlways
            add(shot)
            app.buttons["embedNext"].tap()
        }
    }

    /// Runs the card proof once in the simulator.
    func testCardBuilds() throws {
        let app = launch("cards", reset: true)
        let run = app.buttons["cardRun"]
        XCTAssertTrue(run.waitForExistence(timeout: 15))
        run.tap()
        let done = NSPredicate(format: "label CONTAINS 'Facebook'")
        let prompt = app.staticTexts.containing(done).firstMatch
        XCTAssertTrue(prompt.waitForExistence(timeout: 240))
        print("CARDS \(prompt.label)")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "cards"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
