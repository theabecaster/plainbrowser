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
    /// The page moves for all of its stay, and for its leaving.
    func testScrollThroughAWholeNotice() throws { try scroll(notice: true, flicks: 8) }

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
            "-PlainNoticeLog",
            "-PlainOpen", "http://" + server.address("/long"),
        ]
        app.launch()
        let page = app.webViews.firstMatch
        XCTAssertTrue(page.staticTexts["Long Read"].firstMatch.waitForExistence(timeout: 20), "the page")
        let card = app.descendants(matching: .any)["inAppNotice"].firstMatch

        let log = app.descendants(matching: .any)["plainNoticeLog"].firstMatch
        var read = 0

        let options = XCTMeasureOptions()
        options.iterationCount = 5
        options.invocationOptions = [.manuallyStop]
        measure(metrics: [XCTHitchMetric(application: app), XCTCPUMetric(application: app)], options: options) {
            // Half way into the first flick, off the thread the flick is made on.
            var said = ["pass begins \(Self.now)"]
            if notice { DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { Self.post(4) } }
            for n in 1...flicks {
                page.swipeUp(velocity: .fast)
                said.append("flick \(n) over \(Self.now)")
            }
            stopMeasuring()
            let isThere = card.exists
            said.append("looked \(Self.now): \(isThere ? "there" : "MISSING")")
            let all = (log.value as? String ?? "no log").components(separatedBy: "\n"), new = Array(all.dropFirst(read))
            read = all.count
            print("[notice-log] " + (said + new).joined(separator: "\n[notice-log]   "))
            // The app's own word: the flicks end about when its 6 s are over, so a look at the screen
            // then finds it or not by a few tenths of a second.
            XCTAssertEqual(new.contains { $0.contains("SHOWS") }, notice, "a notice was shown only when one was sent")
            Self.post(99)
            _ = card.waitForNonExistence(timeout: 3)
            for _ in 0..<flicks { page.swipeDown(velocity: .fast) }
        }
        #endif
    }

    /// The app's log has the same clock.
    private static var now: String { String(format: "%.2f", ProcessInfo.processInfo.systemUptime) }

    nonisolated private static func post(_ n: Int) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName("dev.plain.inAppNotice.\(n)" as CFString), nil, nil, true
        )
    }
}
#endif
