#if DEBUG
import XCTest

/// Films the in-app notice's card (docs/research/in-app-notices.md) with real touches, for
/// `scripts/matrix.sh --record`: it comes and goes, is tapped, thrown away, held into its chat, and
/// several come in a row. Prints each step's time, to cut the film by. Skips itself unless
/// `PLAIN_CAPTURE=1` reaches the runner.
@MainActor
final class InAppNoticeCaptureTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        executionTimeAllowance = 900
    }

    func testCapturePaperLight() throws { try film("paper", .light) }
    func testCapturePaperDark() throws { try film("paper", .dark) }
    func testCapturePaperPrivate() throws { try film("paper", .light, isPrivate: true) }
    func testCaptureGlassLight() throws { try film("glass", .light) }
    func testCaptureFoldLight() throws { try film("fold", .light) }

    private func film(_ look: String, _ appearance: XCUIDevice.Appearance, isPrivate: Bool = false) throws {
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        XCUIDevice.shared.appearance = appearance
        defer { XCUIDevice.shared.appearance = .light }
        let name = "\(look)-\(isPrivate ? "private" : appearance == .dark ? "dark" : "light")"
        let app = XCUIApplication.introSeen()
        let page = "http://" + server.address("/article")
        app.launchArguments += [
            "-PlainNoLaunchSearch", "-PlainMessagesDesign", "standard", "-PlainInAppNotices", look, "-PlainHapticLog",
        ] + (isPrivate ? ["-PlainOpenPrivate", page] : ["-PlainOpen", page])
        app.launch()
        pause(6)
        let card = app.descendants(matching: .any)["inAppNotice"].firstMatch

        step(name, "arrive")
        arrive(1)
        XCTAssertTrue(card.waitForExistence(timeout: 5), "the card came")
        attach(name + "-card")
        XCTAssertTrue(card.waitForNonExistence(timeout: 12), "it left by itself")
        pause(1)

        step(name, "throw")
        arrive(2)
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        let middle = card.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.6))
        middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: -110)), withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(card.waitForNonExistence(timeout: 3), "thrown away")
        pause(1)

        step(name, "row")
        for n in [1, 2, 3] { arrive(n) }
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        pause(10)
        XCTAssertTrue(card.waitForNonExistence(timeout: 8))

        step(name, "hold")
        arrive(1)
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        card.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.7)).press(forDuration: 0.7)
        let held = app.descendants(matching: .any)["inAppNotice.held"].firstMatch
        XCTAssertTrue(held.waitForExistence(timeout: 5), "the hold opened the chat")
        pause(1.5)
        attach(name + "-held")
        XCTAssertTrue(app.buttons["inAppNotice.mute"].exists)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.97)).tap()
        XCTAssertTrue(held.waitForNonExistence(timeout: 5), "a tap outside closed it")
        pause(1)

        step(name, "tap")
        arrive(1)
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        card.tap()
        XCTAssertTrue(app.descendants(matching: .any)["messages"].firstMatch.waitForExistence(timeout: 5), "the tap opened Messages")
        pause(1.5)
        attach(name + "-opened")
        step(name, "end")
        app.terminate()
    }

    private func arrive(_ n: Int) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName("dev.plain.inAppNotice.\(n)" as CFString), nil, nil, true
        )
    }

    private func step(_ film: String, _ name: String) {
        print("[in-app-notice] \(film) \(name) \(Date().timeIntervalSince1970)")
    }

    private func pause(_ seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }

    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
#endif
