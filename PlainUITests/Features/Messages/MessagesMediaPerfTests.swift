import PerfSignposts
import XCTest

/// Chat scroll with many photos stays smooth (media-ui lane, 2026-12-07): forty photo messages
/// (stacks, single photos, videos) on the made-up data, flicked through. It measures the hitch
/// ratio and the conversation's own scroll interval (`messages.mediaScroll`); pictures decode off
/// the main thread, so a regression shows here first. Not in the perf gate's plan yet (no budget):
/// run it by name, on a device for numbers that mean something. Simulator reference
/// (media-polish, 2026-12-07, iPhone 17 simulator on a test Mac): `messages.mediaScroll` 2.573 s
/// for two fast flicks with their deceleration, RSD 0.5%; the hitch metric reports nothing on a
/// simulator. perf/budgets.json holds device budgets only, so it gets one at the device pass.
@MainActor
final class MessagesMediaPerfTests: XCTestCase {
    func testChatMediaScroll() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "media", "-PlainMessagesOpen", "conversation:1"]
        app.launch()
        let history = app.descendants(matching: .any).matching(identifier: "chat.messages").firstMatch
        XCTAssertTrue(history.waitFor(timeout: 30), "the photo conversation opens")
        // The made-up photos are written once; then the scroll is what is measured.
        RunLoop.current.run(until: Date().addingTimeInterval(3))
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        options.invocationOptions = [.manuallyStop]
        let metrics: [any XCTMetric] = [
            XCTHitchMetric(application: app), XCTOSSignpostMetric.scrollingAndDecelerationMetric,
            XCTOSSignpostMetric(subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.messagesMediaScroll)),
        ]
        measure(metrics: metrics, options: options) {
            history.swipeDown(velocity: .fast)
            history.swipeDown(velocity: .fast)
            stopMeasuring()
            history.swipeUp(velocity: .fast)
            history.swipeUp(velocity: .fast)
        }
    }
}
