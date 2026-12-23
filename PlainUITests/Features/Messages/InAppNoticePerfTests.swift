#if DEBUG
import XCTest

/// A message that arrives while a page is scrolled drops no frame of the scroll
/// (docs/research/in-app-notices.md): the same flicks without a notice and with one that comes, is
/// smoothed on and stays while they go on. Compare the two in one run. A phone only: the hitch
/// metric reports nothing on a simulator.
@MainActor
final class InAppNoticePerfTests: XCTestCase {
    func testScrollWithoutNotice() throws { try scroll(notice: false) }
    func testScrollWithNotice() throws { try scroll(notice: true) }
    /// Long enough for all of it: it comes, dries, its glue fails and it falls while the page moves.
    func testScrollWhileItLeaves() throws { try scroll(notice: true, flicks: 8) }

    private func scroll(notice: Bool, flicks: Int = 2) throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("hitches are measured on a phone only")
        #else
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainNoLaunchSearch", "-PlainMessagesDesign", "standard", "-PlainInAppNotices", "-PlainStickerSeed", "11", "-PlainStickerProbe",
            "-PlainOpen", "http://" + server.address("/long"),
        ]
        app.launch()
        let page = app.webViews.firstMatch
        XCTAssertTrue(page.staticTexts["Long Read"].firstMatch.waitForExistence(timeout: 20), "the page")
        let card = app.descendants(matching: .any)["inAppNotice"].firstMatch

        // A launch hears no notice until Messages has started: the first is asked for until it comes.
        if notice {
            for _ in 0..<20 where !card.exists {
                Self.post(4)
                _ = card.waitForExistence(timeout: 1)
            }
            XCTAssertTrue(card.exists, "the first notice")
            Self.post(99)
            XCTAssertTrue(card.waitForNonExistence(timeout: 5))
        }

        let options = XCTMeasureOptions()
        options.iterationCount = 5
        options.invocationOptions = [.manuallyStop]
        measure(metrics: [XCTHitchMetric(application: app), XCTCPUMetric(application: app)], options: options) {
            // Half way into the first flick, off the thread the flick is made on.
            if notice { DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { Self.post(4) } }
            for _ in 0..<flicks { page.swipeUp(velocity: .fast) }
            stopMeasuring()
            if flicks == 2 { XCTAssertEqual(card.exists, notice, "the notice is there only when one was sent") }
            Self.post(99)
            _ = card.waitForNonExistence(timeout: 3)
            for _ in 0..<flicks { page.swipeDown(velocity: .fast) }
        }
        #endif
    }

    nonisolated private static func post(_ n: Int) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName("dev.plain.inAppNotice.\(n)" as CFString), nil, nil, true
        )
    }
}
#endif
