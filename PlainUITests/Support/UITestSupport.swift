import XCTest

// The UI tests' shared helpers: waits, pauses, screenshots, the test server and loading a page.
// One copy here instead of one per file. The app-side helpers (isolation, the window, keys,
// haptics) are in IsolatedApplication.swift beside this file.

// MARK: - Waits

/// How often the fast waits look again. XCTest's own waits (`waitForExistence`,
/// `XCTNSPredicateExpectation`) look about once a second, so they cost about 1 s even when the
/// element is already there (measured 2026-12-06: 31% of TabsTests' time).
let waitPollInterval: TimeInterval = 0.1

/// Waits until `condition` is true, looking at once and then every `waitPollInterval`, for at most
/// `timeout` seconds. Returns whether it became true (it is checked one last time at the deadline).
///
/// Between looks the main run loop runs, as it does in XCTest's own waits. XCTest brings some of
/// what a condition reads to the main queue (`XCUIApplication.state`), and with the main thread
/// asleep instead, that never arrived: a wait for Plain to leave the foreground timed out with
/// another app in front (`AppLinkTests`, 2026-12-07).
@MainActor
@discardableResult
func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
    if condition() { return true }
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(waitPollInterval))
        if condition() { return true }
    }
    return condition()
}

/// `XCTWaiter().wait(for:timeout:)` for predicate expectations, fast: each expectation's predicate
/// is evaluated on its object at once and then every `waitPollInterval` (XCTest looks about once a
/// second). `.completed` when all of them hold, `.timedOut` otherwise.
@MainActor
func fastWait(for expectations: [XCTNSPredicateExpectation], timeout: TimeInterval) -> XCTWaiter.Result {
    let met = waitUntil(timeout: timeout) {
        expectations.allSatisfy { $0.predicate.evaluate(with: $0.object) }
    }
    return met ? .completed : .timedOut
}

@MainActor
extension XCUIElement {
    /// `waitForExistence(timeout:)`, fast: true at once when the element is already there, else
    /// it looks every 0.1 s until `timeout`. Same result and the same longest wait.
    @discardableResult
    func waitFor(timeout: TimeInterval) -> Bool {
        waitUntil(timeout: timeout) { exists }
    }

    /// The other way: true at once when the element is not there, else true as soon as it has
    /// gone, false if it is still there after `timeout`.
    @discardableResult
    func waitForAbsence(timeout: TimeInterval) -> Bool {
        waitUntil(timeout: timeout) { !exists }
    }

    /// Waits until the element exists and its frame stays the same over two looks `interval`
    /// apart (an animation that moves it has ended). Returns whether it settled within `timeout`.
    /// For checks that read a frame after a spring or a sheet's slide.
    @discardableResult
    func waitForStableFrame(timeout: TimeInterval = 3, interval: TimeInterval = 0.15) -> Bool {
        var last: CGRect?
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if exists {
                let frame = self.frame
                if let last, last == frame { return true }
                last = frame
            } else {
                last = nil
            }
            Thread.sleep(forTimeInterval: interval)
        }
        return false
    }

    /// Deletes the text in a field (it taps the field first).
    func clearText() {
        guard let value = value as? String, !value.isEmpty else { return }
        tap()
        typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: value.count))
    }
}

// MARK: - Points, gestures and "on the screen", in the window's space

/// Every element frame XCUITest reports is in the app window's space. On the Duo's inner screen
/// (Device Hub, open) that is not the app element's: the device stays in portrait while the inner
/// panel shows the app sideways, so `app.frame` is the panel's upright 669 x 951 and the window and
/// everything in it are 951 x 669. XCUITest maps an element's or the window's own coordinates onto
/// the panel (an element's hit point comes out turned: the card's middle (475.5, 313) is panel
/// point (313, 475.5)), but `app.coordinate(...)` offsets and `app.swipeUp()` are taken on the
/// panel: a point taken in window space lands elsewhere, and a swipe "up" moves the list sideways
/// or pulls the sheet down (ship-gaps, 2026-12-10). So every point and drag is taken from the
/// window, never from the app element. On every other screen window and app are the same and
/// nothing changes.
@MainActor
extension XCUIApplication {
    /// The window whose space element frames are in.
    var frameWindow: XCUIElement { windows.firstMatch }

    /// `point`, in element-frame (window) space, as a coordinate to tap, press or drag.
    func coordinate(atWindowPoint point: CGPoint) -> XCUICoordinate {
        let window = frameWindow
        let origin = window.frame.origin
        return window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x - origin.x, dy: point.y - origin.y))
    }

    func tap(atWindowPoint point: CGPoint) {
        coordinate(atWindowPoint: point).tap()
    }

    /// A finger drag between two window points that ends at rest: slow, held at its end, so the
    /// list it moves does not coast past where the drag left it.
    func drag(fromWindowPoint start: CGPoint, to end: CGPoint) {
        coordinate(atWindowPoint: start).press(forDuration: 0.05, thenDragTo: coordinate(atWindowPoint: end), withVelocity: .slow, thenHoldForDuration: 0.15)
    }

    /// Beside the page (a wide window: the side pane) launch opens the address field's search,
    /// its keyboard over the pane, and the first tap anywhere else only ends it: Cancel first.
    /// Frames, not `isHittable`: on the Duo's inner screen and the iPad mini `isHittable` said no
    /// with Cancel in sight, the search stayed up and the captures showed the keyboard over the
    /// Messages list (ship-gaps, 2026-12-10). Nothing to do where launch opens no search.
    func endLaunchSearch() {
        let cancel = buttons["search.cancel"].firstMatch
        guard cancel.waitFor(timeout: 5), cancel.isWhollyVisible(in: frameWindow.frame) else { return }
        cancel.tap()
        XCTAssertTrue(waitUntil(timeout: 10) { !cancel.exists || !cancel.isWhollyVisible(in: frameWindow.frame) },
                      "the launch search did not end")
    }
}

@MainActor
extension XCUIElement {
    /// There and wholly inside `region` (window space): on the screen, to tap or to measure.
    /// `isHittable` does not say this: it said yes for the Passport's Delete Account below the
    /// iPhone 17's bottom edge (its hit point at y 933 of 874) and below the fold on the Duo's
    /// inner screen.
    func isWhollyVisible(in region: CGRect) -> Bool {
        guard exists else { return false }
        let frame = self.frame
        return !frame.isEmpty && region.insetBy(dx: -0.5, dy: -0.5).contains(frame)
    }

    /// The frame once it has stopped moving (two looks 0.15 s apart agree); nil when it is not
    /// there or still moved at `timeout`, so nothing is measured or tapped on the way.
    func settledFrame(timeout: TimeInterval = 3) -> CGRect? {
        guard waitForStableFrame(timeout: timeout), exists else { return nil }
        let frame = self.frame
        return frame.isEmpty ? nil : frame
    }
}

extension XCTestCase {
    /// Scrolls the list whose visible part is `region` (window space) with drags inside it until
    /// `element` is wholly in that part and still, and says whether it got there. Drags up (the
    /// list moves up) while the element is not there yet (a lazy list makes it as it comes) or is
    /// below, down while it is above. Each drag ends at rest, so the next look is not of a list
    /// still coasting. Never `app.swipeUp()` (wrong axis on the Duo's inner screen) and never a
    /// drag down from a list at its top (it would pull the sheet down).
    @MainActor
    @discardableResult
    func scroll(_ app: XCUIApplication, until element: XCUIElement, isWhollyVisibleIn region: CGRect, maxDrags: Int = 24) -> Bool {
        let x = region.midX
        let low = CGPoint(x: x, y: region.minY + region.height * 0.78)
        let high = CGPoint(x: x, y: region.minY + region.height * 0.32)
        for _ in 0..<maxDrags {
            if element.isWhollyVisible(in: region) {
                if element.settledFrame() != nil, element.isWhollyVisible(in: region) { return true }
                continue
            }
            if element.exists, element.frame.midY < region.midY, element.frame.minY < region.minY {
                app.drag(fromWindowPoint: high, to: low)
            } else {
                app.drag(fromWindowPoint: low, to: high)
            }
            if element.exists { _ = element.settledFrame(timeout: 2) }
        }
        return element.settledFrame() != nil && element.isWhollyVisible(in: region)
    }

    /// The text size the device is set to (the runner reads the same system setting as the app:
    /// `simctl ui content_size`, Settings).
    @MainActor
    var deviceTextSize: UIContentSizeCategory {
        UIApplication.shared.preferredContentSizeCategory
    }
}

/// A fixed wait, for where no state shows the thing waited for (proving that something does NOT
/// happen, a hold a gesture needs, a capture's pacing). Each call says why; anywhere a state can
/// be read, wait for that state instead (`waitFor`, `waitUntil`, `waitForStableFrame`).
func pause(_ seconds: TimeInterval) {
    Thread.sleep(forTimeInterval: seconds)
}

// MARK: - Screenshots

extension XCTestCase {
    /// Attaches every screen that is on, named `name` (with the screen's size where there are two:
    /// on the Duo `XCUIApplication.screenshot()` is the outer screen, dark while the phone is open).
    @MainActor
    func attachEveryScreen(_ name: String) {
        for screen in XCUIScreen.screens {
            let image = screen.screenshot()
            let size = image.image.size
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = XCUIScreen.screens.count > 1 ? "\(name)-\(Int(size.width))x\(Int(size.height))" : name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    /// Attaches the main screen (`XCUIScreen.main`), named `name`.
    @MainActor
    func attachMainScreen(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // MARK: - Wide windows

    /// Skips, before the app launches, a test that needs a wide window (the top bar, the strip,
    /// the sidebar, a split, the side pane), where this run can never have one: a phone with one
    /// screen (every iPhone but the Duo). The Duo (two screens) and an iPad launch, and the test's
    /// own width check after launch decides, as before (the Duo open is wide, closed is not).
    /// `PLAIN_WIDE` overrides: `1` never skips here, `0` skips on every phone (a runner that knows
    /// the Duo is closed, e.g. `TEST_RUNNER_PLAIN_WIDE=0`, saves the launch there too).
    /// Checking here instead of after `launch()` saves a launch (5-7 s) per test on an iPhone.
    @MainActor
    func skipUnlessAWideWindowIsPossible() throws {
        let override = ProcessInfo.processInfo.environment["PLAIN_WIDE"]
        if override == "1" { return }
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        try XCTSkipIf(override == "0" || XCUIScreen.screens.count < 2,
                      "needs a wide window: an iPad or the Duo open (Wide test plan)")
    }

    /// Skips, before the app launches, a test that runs only on an iPad.
    @MainActor
    func skipUnlessIPad(_ why: String = "iPad only") throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, why)
    }

    // MARK: - Test server

    /// A started local test server that stops when the test ends.
    func startTestServer() throws -> TestServer {
        let server = try TestServer()
        try server.start()
        addTeardownBlock { server.stop() }
        return server
    }
}

// MARK: - Loading a page

@MainActor
extension XCUIApplication {
    /// Waits until the app has left the foreground (after `leaveForAnotherApp()`): it has resigned
    /// active and its scene is in the background. Returns whether it did within `timeout`.
    @discardableResult
    func waitForBackground(timeout: TimeInterval = 5) -> Bool {
        waitUntil(timeout: timeout) { state == .runningBackground || state == .runningBackgroundSuspended }
    }

    /// Opens the address field (a tap on the pill, unless the field is already focused) and submits
    /// `address`.
    func submit(_ address: String, file: StaticString = #filePath, line: UInt = #line) {
        let field = textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            buttons["addressPill"].firstMatch.tap()
            XCTAssertTrue(field.waitFor(timeout: 2), file: file, line: line)
        }
        field.typeText(address + "\n")
    }

    /// Submits `address` (`submit`) and waits for the page's `heading` to show.
    func go(to address: String, heading: String, timeout: TimeInterval = 10,
            file: StaticString = #filePath, line: UInt = #line) {
        submit(address, file: file, line: line)
        waitForPage(heading, timeout: timeout, file: file, line: line)
    }

    /// Fails unless a page whose text has `heading` shows within `timeout`.
    func waitForPage(_ heading: String, timeout: TimeInterval = 10,
                     file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(webViews.staticTexts[heading].firstMatch.waitFor(timeout: timeout),
                      "page \"\(heading)\" did not show", file: file, line: line)
    }
}

// MARK: - The tabs menu and Site Settings

@MainActor
extension XCUIApplication {
    /// Picks `identifier` in the tabs menu (a long press on Tabs): New Private Tab, Reopen Closed
    /// Tab and Archived Tabs live there and in the switcher, not in the page sheet
    /// (docs/decisions.md, "The page sheet, simplified").
    func pickInTabsMenu(_ identifier: String, file: StaticString = #filePath, line: UInt = #line) {
        let tabs = buttons["tabs"].firstMatch
        XCTAssertTrue(tabs.waitFor(timeout: 3), "Tabs is on the bar", file: file, line: line)
        tabs.press(forDuration: 1.0)
        let item = buttons[identifier].firstMatch
        XCTAssertTrue(item.waitFor(timeout: 3), "\"\(identifier)\" is in the tabs menu", file: file, line: line)
        item.tap()
    }

    /// Opens the page sheet's Site Settings (More, then Site Settings): Zoom, Hide Distracting
    /// Items and the site's other remembered choices are in it.
    func openSiteSettings(file: StaticString = #filePath, line: UInt = #line) {
        let row = buttons["menu.siteSettings"].firstMatch
        if !row.exists {
            let more = buttons["more"].firstMatch
            XCTAssertTrue(more.waitFor(timeout: 3), "More is on the bar", file: file, line: line)
            more.tap()
        }
        XCTAssertTrue(row.waitFor(timeout: 3), "Site Settings is in the page sheet", file: file, line: line)
        row.tap()
    }
}
