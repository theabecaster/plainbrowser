#if DEBUG
import XCTest

/// The countdown card through the real path on a device (countdown-card-person): Plain Dev as it
/// is on the test iPhone (its own account, no isolated store, no probe record), a countdown sent
/// from another account while it is open, then the compact island, the expanded island and the
/// Lock Screen's card. First it reads, without changing anything, which Show Previews the phone
/// has (Settings > Notifications). Runs only on request (`PLAIN_REAL_CARD=1`) from
/// build/countdown-card-person-proof/real-card.sh, which sends the countdown once Plain is open.
@MainActor
final class CountdownRealCardDeviceTests: XCTestCase {
    func testTheRealCardShowsWhoAndWhat() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_REAL_CARD"] == "1", "device run on request only")
        executionTimeAllowance = 600
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

        // Which Show Previews this phone has: read only.
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.launch()
        let notifications = settings.descendants(matching: .any).matching(identifier: "Notifications").firstMatch
        _ = notifications.waitFor(timeout: 10)
        // The root list may need scrolling to reach the row (read only: swipes, no switch).
        for _ in 0..<4 where notifications.exists && !notifications.isHittable { settings.swipeUp() }
        if notifications.exists, notifications.isHittable {
            notifications.tap()
            settle(2)
            // Only the Notifications page: nothing of the account is captured.
            shot("settings-notifications")
            let row = settings.descendants(matching: .any).matching(identifier: "Show Previews").firstMatch
            let value = row.exists ? "\(row.label) = \(String(describing: row.value ?? ""))" : "not found"
            add(XCTAttachment(string: "Show Previews: \(value)"))
            print("real-card: Show Previews \(value)")
        } else {
            print("real-card: Show Previews not read (no Notifications row)")
        }
        settings.terminate()

        // Plain Dev as it is, open while the countdown comes in, so Plain writes the card's record.
        let app = XCUIApplication()
        app.launch()
        print("real-card: plain open")
        settle(50)
        shot("in-plain")
        XCUIDevice.shared.press(.home)
        settle(4)
        shot("compact")
        springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.03)).press(forDuration: 1.2)
        settle(1.5)
        shot("expanded")
        XCUIDevice.shared.press(.home)
        settle(1)
        let top = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.002))
        top.press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.7)))
        settle(5)
        shot("lock")
        let bottom = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.995))
        bottom.press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)))
        settle(1)
    }

    private func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
#endif
