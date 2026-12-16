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
        // Settings' own search finds the row wherever the list is scrolled (read only: typing in
        // the search field, a tap on the result, nothing switched).
        let search = settings.searchFields.firstMatch
        if search.waitFor(timeout: 10) {
            search.tap()
            search.typeText("Show Previews")
            settle(2)
            let result = settings.cells.containing(NSPredicate(format: "label CONTAINS[c] %@", "Show Previews")).firstMatch
            if result.waitFor(timeout: 5) {
                result.tap()
                settle(2)
                // Only the Notifications page: nothing of the account is captured.
                shot("settings-notifications")
                let row = settings.cells.containing(NSPredicate(format: "label CONTAINS[c] %@", "Show Previews")).firstMatch
                let labels = row.exists ? row.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " | ") : "not found"
                print("real-card: Show Previews \(labels) value=\(String(describing: row.value ?? ""))")
            } else {
                print("real-card: Show Previews not read (no search result)")
            }
        } else {
            print("real-card: Show Previews not read (no search field)")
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
