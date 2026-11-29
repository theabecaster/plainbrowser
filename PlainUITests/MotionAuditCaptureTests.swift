import XCTest

/// Drives the motions the motion audit measures (docs/research/motion-audit.md), while a screen
/// recording runs beside the test (`simctl io recordVideo`). Each motion prints a `MOTIONMARK`
/// line with the wall-clock time just before its touch, so the recording can be cut around it.
/// Tabs are TestServer's `/tab<n>` pages (a strong color and a big number each), so every card
/// reads apart in a frame.
///
/// Runs on request only: `PLAIN_MOTION_AUDIT=1` (`TEST_RUNNER_PLAIN_MOTION_AUDIT=1` for
/// xcodebuild). The iOS references in the audit (the app switcher, Safari's tab overview) were
/// captured once the same way; driving other apps is left out here, since every UI test launches
/// only an isolated Plain (scripts/lib/check-isolation.zsh).
@MainActor
final class MotionAuditCaptureTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_MOTION_AUDIT"] == "1", "capture runs on request only")
        continueAfterFailure = true
    }

    func testPlainMotions() throws {
        server = try TestServer()
        try server.start()
        defer { server.stop() }
        // `PLAIN_MOTION_TABS` (default 8): how many tabs, to see the stack thin and full.
        let count = max(3, Int(ProcessInfo.processInfo.environment["PLAIN_MOTION_TABS"] ?? "") ?? 8)
        // Release build (the motion as shipped), so the tabs are opened through the UI: the
        // debug-only `-PlainOpen` is not there. Each tab gets its picture as it leaves the screen.
        let app = XCUIApplication.introSeen()
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText(server.address("/tab1") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Tab 1"].waitForExistence(timeout: 10))
        let plus = app.buttons["newTab"].firstMatch
        for n in 2...count {
            XCTAssertTrue(plus.waitForExistence(timeout: 3))
            plus.tap()
            XCTAssertTrue(field.waitForExistence(timeout: 3))
            field.typeText(server.address("/tab\(n)") + "\n")
            XCTAssertTrue(app.webViews.staticTexts["Tab \(n)"].waitForExistence(timeout: 10))
            pause(0.4)
        }
        // Back to the middle, so the switcher has cards on both sides.
        let pill = app.buttons["addressPill"]
        XCTAssertTrue(pill.waitForExistence(timeout: 5))
        for _ in 1...(count / 2) {
            pill.swipeRight(velocity: .fast)
            pause(0.9)
        }
        let gallery = app.scrollViews["tabGallery"]
        let done = app.buttons["galleryDone"]

        // The tab on screen, from its address (read while the pill shows).
        let address = pill.value as? String ?? ""
        let shown = address.split(separator: "/").last.flatMap { Int($0.dropFirst(3)) } ?? 4
        print("MOTIONNOTE shown \(shown)")

        // 1. Tabs button: open, then close into the same card.
        pause(1.5)
        mark("open-button")
        app.buttons["tabs"].tap()
        pause(1.6)
        XCTAssertTrue(gallery.exists)
        mark("close-card")
        card(gallery, shown).tap()
        pause(1.6)

        // 2. Swipe up from the bar (a flick), then Done.
        mark("open-swipe")
        let start = pill.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.02, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -320)),
                    withVelocity: XCUIGestureVelocity(1400), thenHoldForDuration: 0)
        pause(1.6)
        mark("close-done")
        if done.waitForExistence(timeout: 2) { done.tap() }
        pause(1.6)

        // 3. The swipe up held part way, then let go (the page follows the finger, then lands).
        mark("open-swipe-slow")
        start.press(forDuration: 0.02, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -260)),
                    withVelocity: XCUIGestureVelocity(400), thenHoldForDuration: 0.3)
        pause(1.6)

        // 4. Scrolling the switcher: a slow drag, a medium flick, a hard flick (toward the
        // older tabs, then back).
        let middle = gallery.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        mark("scroll-slow")
        middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 160, dy: 0)),
                     withVelocity: XCUIGestureVelocity(160), thenHoldForDuration: 0)
        pause(2.5)
        mark("scroll-medium")
        middle.press(forDuration: 0.02, thenDragTo: middle.withOffset(CGVector(dx: -200, dy: 0)),
                     withVelocity: XCUIGestureVelocity(1200), thenHoldForDuration: 0)
        pause(3)
        mark("scroll-hard")
        middle.press(forDuration: 0.02, thenDragTo: middle.withOffset(CGVector(dx: 260, dy: 0)),
                     withVelocity: XCUIGestureVelocity(4000), thenHoldForDuration: 0)
        pause(3.5)

        // 5. Flick a card away (its neighbours reflow; the Reopen toast shows).
        let front = gallery.descendants(matching: .any).matching(identifier: "tabCard").element(boundBy: 0)
        mark("card-flick")
        if front.exists { front.swipeUp(velocity: .fast) }
        pause(2)
        mark("close-done2")
        if done.exists { done.tap() }
        pause(1.6)

        // 6. Bar swipe to a neighbour.
        mark("bar-swipe")
        pill.swipeLeft(velocity: .fast)
        pause(1.5)

        // 7. A long press on the card that peeks from under the one in the middle: it comes to
        // the middle as its menu lifts. (The Duo simulator synthesizes no long press: nothing
        // happens there.)
        app.buttons["tabs"].tap()
        pause(1.6)
        guard gallery.exists else { return }
        let peek = gallery.coordinate(withNormalizedOffset: CGVector(dx: 0.11, dy: 0.45))
        mark("menu-covered")
        peek.press(forDuration: 1.3)
        pause(1.2)
        mark("menu-dismiss")
        app.tapOutsideOverlay()
        pause(1.5)
        if done.exists { done.tap() }
        pause(1)
    }

    private func card(_ gallery: XCUIElement, _ n: Int) -> XCUIElement {
        gallery.descendants(matching: .any).matching(identifier: "tabCard")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Tab \(n),")).firstMatch
    }

    /// A line in the test log with the time, so the recording can be cut around each touch.
    private func mark(_ name: String) {
        print("MOTIONMARK \(name) \(Date().timeIntervalSince1970)")
    }

    private func pause(_ seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }
}
