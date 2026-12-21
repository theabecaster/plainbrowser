#if DEBUG
import XCTest

/// Device probe verifying that a countdown Live Activity started through `SystemActivityKit`
/// survives the immediate verification update, stays live across backgrounding / 2+ minutes,
/// and ends cleanly both normally and as a cross-process orphan.
@MainActor
final class CountdownActivityProbeTests: XCTestCase {
    override func setUp() async throws {
        #if targetEnvironment(simulator)
        // A device probe: it waits past two minutes on the lock screen, longer than the UI plans'
        // per-test allowance, and a simulator's Live Activities prove nothing about the device.
        // Run it on the test iPhone with a longer allowance (build/countdown-activity-proof).
        throw XCTSkip("CountdownActivityProbeTests run on a device only")
        #endif
        continueAfterFailure = false
    }

    func testActivityStaysThenEnds() throws {
        // (a) start: expect verified=true and live=1
        let (_, startResult) = runPhase("start")
        XCTAssertTrue(
            startResult.contains("verified=true"),
            "expected start phase to verify stamp (verified=true), got '\(startResult)'"
        )
        XCTAssertTrue(
            startResult.contains("live=1"),
            "expected start phase to report live=1 probe activity, got '\(startResult)'"
        )

        // (b) wait 10 s then check: live=1
        boundedWait(seconds: 10, step: 5)
        let (_, check10sResult) = runPhase("check")
        XCTAssertTrue(
            check10sResult.contains("live=1"),
            "expected check after 10s to report live=1 probe activity, got '\(check10sResult)'"
        )

        // (c) Home, wait 130 s in bounded steps, capture Home / Dynamic Island, optionally lock & capture Lock Screen
        XCUIDevice.shared.press(.home)
        boundedWait(seconds: 130, step: 10)
        attachScreenshot(named: "activity-home-130s")

        var lockedWithPasscode = false
        let lockSelector = NSSelectorFromString("pressLockButton")
        if XCUIDevice.shared.responds(to: lockSelector) {
            _ = XCUIDevice.shared.perform(lockSelector)
            boundedWait(seconds: 2, step: 1)
            attachScreenshot(named: "activity-lockscreen-130s")
            XCUIDevice.shared.press(.home)
            boundedWait(seconds: 2, step: 1)
            lockedWithPasscode = isDeviceLockedOnPasscodeOrCoverSheet()
        }

        // (d) check: live=1 (still live after 2 min); skipped if device stayed locked behind passcode
        if !lockedWithPasscode {
            let (_, check130sResult) = runPhase("check")
            XCTAssertTrue(
                check130sResult.contains("live=1"),
                "expected check after 130s to report live=1 probe activity, got '\(check130sResult)'"
            )
        }

        // (e) end: live=0
        let (_, endResult) = runPhase("end")
        XCTAssertTrue(
            endResult.contains("live=0"),
            "expected end phase to report live=0 probe activities, got '\(endResult)'"
        )

        // (f) orphan: start again, terminate process so activity becomes an orphan, then end in fresh launch
        let (orphanApp, orphanStartResult) = runPhase("start")
        XCTAssertTrue(
            orphanStartResult.contains("verified=true"),
            "expected orphan start phase to verify stamp (verified=true), got '\(orphanStartResult)'"
        )
        XCTAssertTrue(
            orphanStartResult.contains("live=1"),
            "expected orphan start phase to report live=1 probe activity, got '\(orphanStartResult)'"
        )
        orphanApp.terminate()
        let (_, orphanEndResult) = runPhase("end")
        XCTAssertTrue(
            orphanEndResult.contains("live=0"),
            "expected fresh-launch end phase to clear orphan and report live=0, got '\(orphanEndResult)'"
        )
    }

    // MARK: Helpers

    private func runPhase(
        _ phase: String,
        timeout: TimeInterval = 30,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> (app: XCUIApplication, text: String) {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainActivityProbe", phase]
        app.launch()
        let label = app.staticTexts["activity.probe"].firstMatch
        XCTAssertTrue(
            label.waitFor(timeout: timeout),
            "expected activity.probe label to appear for phase=\(phase)",
            file: file,
            line: line
        )
        let done = NSPredicate { _, _ in label.exists && label.label.hasSuffix(" done") }
        let waitResult = XCTWaiter.wait(
            for: [XCTNSPredicateExpectation(predicate: done, object: nil)],
            timeout: timeout
        )
        let text = label.exists ? label.label : ""
        XCTAssertEqual(
            waitResult,
            .completed,
            "expected activity.probe label to end with ' done' for phase=\(phase), got '\(text)'",
            file: file,
            line: line
        )
        return (app, text)
    }

    private func boundedWait(seconds: TimeInterval, step: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            RunLoop.current.run(until: Date().addingTimeInterval(min(remaining, step)))
        }
    }

    private func attachScreenshot(named name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func isDeviceLockedOnPasscodeOrCoverSheet() -> Bool {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        return springboard.otherElements["PasscodeView"].exists
            || springboard.otherElements["CoverSheet"].exists
            || springboard.buttons["Passcode"].exists
    }
}
#endif
