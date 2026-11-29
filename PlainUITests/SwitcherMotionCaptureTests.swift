import XCTest

/// Frames of the tab switcher's open and close (docs/research/switcher-open-motion.md): a screen
/// recording runs beside this test (`simctl io recordVideo`), which only drives the app. Tabs are
/// local pages in strong colors with big numbers, so every card reads apart in a frame.
///
/// Runs on request only: `PLAIN_MOTION=1` (`TEST_RUNNER_PLAIN_MOTION=1` for xcodebuild).
/// `PLAIN_MOTION_TABS` (default 6),
/// `PLAIN_MOTION_SLOW` (longer pauses, for a loaded machine; default 1), `PLAIN_MOTION_PRIVATE=1` (three private tabs as well, captured in the private list).
@MainActor
final class SwitcherMotionCaptureTests: XCTestCase {
    private var server: TestServer!

    func testCaptureSwitcherOpenAndClose() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["PLAIN_MOTION"] == "1", "capture runs on request only")
        continueAfterFailure = true
        let count = max(1, Int(environment["PLAIN_MOTION_TABS"] ?? "") ?? 6)
        let slow = max(1, Double(environment["PLAIN_MOTION_SLOW"] ?? "") ?? 1)
        let isPrivate = environment["PLAIN_MOTION_PRIVATE"] == "1"
        server = try TestServer()
        try server.start()
        defer { server.stop() }

        let pages = (1...count).map { "http://" + server.address("/tab\($0)") }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainOpen", pages.joined(separator: ",")]
        app.launch()
        XCTAssertTrue(app.webViews.staticTexts["Tab \(count)"].waitForExistence(timeout: 20), "the last seeded page shows")

        // Each tab gets its thumbnail as it leaves the screen: visit them all with the bar swipe,
        // then come back to the middle one, so the open has cards on both sides.
        let pill = app.buttons["addressPill"]
        XCTAssertTrue(pill.waitForExistence(timeout: 5))
        for _ in 1..<count {
            pill.swipeRight(velocity: .fast)
            pause(0.9 * slow)
        }
        let middle = (count + 1) / 2
        for _ in 1..<middle {
            pill.swipeLeft(velocity: .fast)
            pause(0.9 * slow)
        }

        if isPrivate {
            // Three private tabs, from the Tabs button's menu (as TabsTests makes them).
            for n in 101...103 {
                app.buttons["tabs"].press(forDuration: 1.0)
                let item = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "New Private Tab")).firstMatch
                XCTAssertTrue(item.waitForExistence(timeout: 3))
                item.tap()
                let field = app.textFields["searchField"]
                if !(field.waitForExistence(timeout: 3) && field.hasKeyboardFocus) {
                    pill.tap()
                    XCTAssertTrue(field.waitForExistence(timeout: 3))
                }
                field.typeText(server.address("/tab\(n)") + "\n")
                XCTAssertTrue(app.webViews.staticTexts["Tab \(n)"].waitForExistence(timeout: 10))
                pause(1)
            }
            // The middle private tab on screen.
            pill.swipeRight(velocity: .fast)
            pause(0.9 * slow)
        }
        // The tab on screen, from its address (a bar swipe can fall short on a loaded machine).
        let address = pill.value as? String ?? ""
        let shown = address.split(separator: "/").last.flatMap { Int($0.dropFirst(3)) } ?? (isPrivate ? 102 : middle)
        print("MOTIONSHOWN \(shown)")
        let gallery = app.scrollViews["tabGallery"]
        let settle = 1.2 + 1.2 * slow

        // 1. Open from the tabs button, close back into the same tab.
        pause(1.5)
        mark("open1")
        app.buttons["tabs"].tap()
        pause(settle)
        XCTAssertTrue(gallery.exists)
        let same = card(gallery, shown)
        mark("close1")
        same.tap()
        pause(settle)
        // 2. Open again and close into the neighbour on the left.
        mark("open2")
        app.buttons["tabs"].tap()
        pause(settle)
        let neighbour = shown - 1 >= (isPrivate ? 101 : 1) ? shown - 1 : shown + 1
        let other = card(gallery, neighbour)
        let target = other.exists ? other : card(gallery, shown)
        mark("close2")
        target.tap()
        pause(settle)
    }

    /// The switcher with a few tabs and with many, for the device matrix (`PLAIN_CAPTURE=1`): a
    /// wide screen's sparse grid, the grid's page dots (the Duo's inner screen has a second page
    /// with seven tabs), the cascade under the outer screen's camera.
    func testCaptureGalleryPages() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        server = try TestServer()
        try server.start()
        defer { server.stop() }
        for (name, count) in [("few", 3), ("many", 7)] {
            let pages = (1...count).map { "http://" + server.address("/tab\($0)") }
            let app = XCUIApplication.isolated()
            app.launchArguments += ["-PlainInMemoryStore", "-PlainOpen", pages.joined(separator: ",")]
            app.launch()
            XCTAssertTrue(app.webViews.staticTexts["Tab \(count)"].waitForExistence(timeout: 20), "the last seeded page shows")
            pause(1)
            app.buttons["tabs"].firstMatch.tap()
            let gallery = app.scrollViews["tabGallery"]
            XCTAssertTrue(gallery.waitForExistence(timeout: 5))
            pause(1.5)
            shot("gp-gallery-\(name)")
            if count > 4 {
                gallery.swipeRight(velocity: .fast)
                pause(1.2)
                shot("gp-gallery-\(name)-back")
            }
            app.terminate()
        }
    }

    /// Every screen, named `<name>-<width>x<height>` when there is more than one (the Duo).
    private func shot(_ name: String) {
        let screens = XCUIScreen.screens
        for screen in screens {
            let image = screen.screenshot()
            let size = image.image.size
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = screens.count > 1 ? "\(name)-\(Int(size.width))x\(Int(size.height))" : name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    private func card(_ gallery: XCUIElement, _ n: Int) -> XCUIElement {
        gallery.descendants(matching: .any).matching(identifier: "tabCard")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Tab \(n),")).firstMatch
    }

    /// A line in the test log with the time, so the recording can be cut around each tap.
    private func mark(_ name: String) {
        print("MOTIONMARK \(name) \(Date().timeIntervalSince1970)")
    }

    private func pause(_ seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }
}
