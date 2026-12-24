#if DEBUG
import PerfSignposts
import XCTest

/// Hidden messages' moves on a 120 Hz phone (hidden-rework): Show All and Hide Again from the
/// header, and a tap on one cover then Hide Again, five times, with the hitch metric and the moves'
/// own intervals (`messages.hidden.revealMove`, `messages.hidden.coverMove`, layout to rest).
/// Measurement only: it skips unless `PLAIN_FEEL=1`, and the hitch metric reports nothing on a
/// simulator, so its numbers come from the device pass (build/hidden-rework-proof/HANDOFF.md,
/// "120 Hz check"). Debug build: `-PlainPrivateLockAnswer` answers the ask, as the phone's real
/// Face ID would stop the test.
@MainActor
final class HiddenMessagesFeelTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_FEEL"] == "1", "measurement runs on request only")
        continueAfterFailure = false
    }

    func testRevealAndHideAgainHitches() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainMessagesDesign", "hidden", "-PlainMessagesOpen", "conversation:0",
            "-PlainPrivateLock", "faceID", "-PlainPrivateLockAnswer", "unlock",
        ]
        app.launch()
        let cancel = app.buttons["search.cancel"].firstMatch
        if cancel.waitFor(timeout: 3), cancel.isHittable { cancel.tap() }
        XCTAssertTrue(app.descendants(matching: .any)["chat.messages"].firstMatch.waitFor(timeout: 30), "the conversation opens")
        let covers = app.descendants(matching: .any).matching(identifier: "chat.cover")
        XCTAssertTrue(covers.firstMatch.waitFor(timeout: 10), "covers")
        let showAll = app.buttons["chat.showAll"].firstMatch
        let again = app.buttons["chat.hideAgain"].firstMatch
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        let metrics: [any XCTMetric] = [
            XCTHitchMetric(application: app),
            XCTOSSignpostMetric(subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.messagesHiddenRevealMove)),
            XCTOSSignpostMetric(subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.messagesHiddenCoverMove)),
        ]
        measure(metrics: metrics, options: options) {
            // Show All from the header, then Hide Again.
            XCTAssertTrue(showAll.waitFor(timeout: 5), "Show All")
            showAll.tap()
            XCTAssertTrue(again.waitFor(timeout: 5), "Hide Again")
            XCTAssertTrue(covers.firstMatch.waitForNonExistence(timeout: 5), "everything shows")
            again.tap()
            XCTAssertTrue(showAll.waitFor(timeout: 5), "covered again")
            // One cover, then Hide Again.
            let cover = covers.allElementsBoundByIndex.first { $0.exists && $0.isHittable }
            XCTAssertNotNil(cover, "a cover on screen")
            cover?.tap()
            XCTAssertTrue(again.waitFor(timeout: 5), "one shown")
            again.tap()
            XCTAssertTrue(showAll.waitFor(timeout: 5), "covered again")
        }
    }
}
#endif
