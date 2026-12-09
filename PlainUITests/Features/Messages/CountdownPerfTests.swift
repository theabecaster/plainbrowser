#if DEBUG
import PerfSignposts
import XCTest

/// Countdowns stay smooth (docs/research/chat-timer-plan.md §5.2; ui-motion §5): a group with
/// three countdowns on screen (two counting, one at "Now"), scrolled, while the visible times tick
/// once a second; and the hold on Send opening its presets. It measures the hitch ratio (device
/// only: the simulator reports none), the tick's main-thread cost (`messages.countdown.tick`) and
/// the scroll. Not in the perf gate's plan (no budget yet): run it by name.
@MainActor
final class CountdownPerfTests: XCTestCase {
    private func openGameNight() -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "countdown", "-PlainMessagesOpen", "list"]
        app.launch()
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        XCTAssertTrue(list.waitFor(timeout: 30))
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        let match = NSPredicate(format: "label BEGINSWITH %@", "Game night")
        let pinned = app.descendants(matching: .any).matching(identifier: "messages.pinned").matching(match).firstMatch
        let row = app.descendants(matching: .any).matching(identifier: "messages.row").matching(match).firstMatch
        if pinned.exists, pinned.isHittable { pinned.tap() } else { row.tap() }
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 10))
        return app
    }

    func testChatWithLiveRings() throws {
        let app = openGameNight()
        let history = app.descendants(matching: .any).matching(identifier: "chat.messages").firstMatch
        XCTAssertTrue(history.waitFor(timeout: 10))
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        let metrics: [any XCTMetric] = [
            XCTHitchMetric(application: app), XCTOSSignpostMetric.scrollingAndDecelerationMetric,
            XCTOSSignpostMetric(subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.messagesCountdownTick)),
        ]
        measure(metrics: metrics, options: options) {
            history.swipeDown(velocity: .fast)
            history.swipeUp(velocity: .fast)
            RunLoop.current.run(until: Date().addingTimeInterval(2.2))
        }
    }

    func testHoldSendMenu() throws {
        let app = openGameNight()
        let field = app.textViews["chat.composer.field"]
        XCTAssertTrue(field.waitFor(timeout: 10))
        field.tap()
        field.typeText("on")
        let send = app.buttons["chat.composer.send"]
        XCTAssertTrue(send.waitFor(timeout: 5))
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        measure(metrics: [XCTHitchMetric(application: app)], options: options) {
            send.press(forDuration: 0.8)
            XCTAssertTrue(app.buttons["chat.countdown.preset.600"].firstMatch.waitFor(timeout: 5))
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
            RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        }
    }
}
#endif
