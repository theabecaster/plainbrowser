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

// MARK: - The switcher and the tabs menu

/// Every test reaches the switcher and the tabs menu through these, so a change to the bar's way in
/// touches this one place. The phone bar (every iPhone but the Duo, a compact iPad window) has no
/// Tabs button: the grabber in the pill stands for it and has no element of its own; its ways in
/// are the swipe up, the page sheet's Show All Tabs and More's hold (docs/state-rules.md).
@MainActor
extension XCUIApplication {
    /// The bar's Tabs button, where the bar has one (the Duo's screens, iPad, a wide window). For
    /// tests about the button itself; the way into the switcher or the menu is `openSwitcher` or
    /// `openTabsMenu`.
    var tabsButton: XCUIElement { buttons["tabs"].firstMatch }

    /// Whether the bar on screen is the phone bar: More shows and Tabs does not. It waits for the
    /// bar first (Tabs or More), so a bar still coming in is not taken for the phone bar.
    func hasPhoneBar(timeout: TimeInterval = 3) -> Bool {
        let tabs = tabsButton, more = buttons["more"].firstMatch
        waitUntil(timeout: timeout) { tabs.exists || more.exists }
        return !tabs.exists && more.exists
    }

    /// Opens the tab switcher the bar's own way: a tap on Tabs, or on the phone bar the page
    /// sheet's Show All Tabs (More, then the chip). The swipe up has its own tests
    /// (`PhoneBarGrabberTests`).
    func openSwitcher(file: StaticString = #filePath, line: UInt = #line) {
        if hasPhoneBar() {
            buttons["more"].firstMatch.tap()
            let chip = buttons["more.allTabs"]
            XCTAssertTrue(chip.waitFor(timeout: 3), "the page sheet has Show All Tabs", file: file, line: line)
            chip.tap()
        } else {
            let tabs = tabsButton
            XCTAssertTrue(tabs.waitFor(timeout: 3), "Tabs is on the bar", file: file, line: line)
            tabs.tap()
        }
    }

    /// Opens the switcher with nothing on the way: a tap on Tabs, or on the phone bar Show All
    /// Tabs' key (⇧⌘\), so the measured transition is the one Tabs' tap starts, with no sheet
    /// closing over it. For the perf runs; `phoneBar` is looked up once (`hasPhoneBar`) before the
    /// measured block, since every query costs the app's main thread.
    func openSwitcherDirectly(phoneBar: Bool) {
        if phoneBar {
            typeKey("\\", modifierFlags: [.command, .shift])
        } else {
            tabsButton.tap()
        }
    }

    /// Opens the tabs menu: a hold on Tabs, or on the phone bar a hold on More.
    func openTabsMenu(holdFor duration: TimeInterval = 1.0, file: StaticString = #filePath, line: UInt = #line) {
        let owner = hasPhoneBar() ? buttons["more"].firstMatch : tabsButton
        XCTAssertTrue(owner.waitFor(timeout: 3), "the tabs menu's button is on the bar", file: file, line: line)
        owner.press(forDuration: duration)
    }

    /// The tab count as the bar says it ("3 tabs", or "3 tabs, Work" with two profiles): Tabs'
    /// value, or on the phone bar the end of the address's value ("apple.com, 3 tabs").
    func barTabCount() -> String {
        if hasPhoneBar() {
            let value = buttons["addressPill"].firstMatch.value as? String ?? ""
            return value.range(of: #"\d+ tabs?(, [^,]+)?$"#, options: .regularExpression).map { String(value[$0]) } ?? ""
        }
        return tabsButton.value as? String ?? ""
    }
}

@MainActor
extension XCUIElement {
    /// The address the pill shows: its value without the tab count the phone bar's pill ends it
    /// with ("http://localhost:1234/a, 3 tabs" reads "http://localhost:1234/a"). Other bars' pills
    /// carry no count, so their value is the address as it is.
    var addressShown: String? {
        guard let value = value as? String else { return nil }
        guard let count = value.range(of: #", \d+ tabs?(, [^,]+)?$"#, options: .regularExpression) else { return value }
        return String(value[..<count.lowerBound])
    }
}

// MARK: - The tabs menu and Site Settings

@MainActor
extension XCUIApplication {
    /// Picks `identifier` in the tabs menu (a long press on Tabs): New Private Tab, Reopen Closed
    /// Tab and Archived Tabs live there and in the switcher, not in the page sheet
    /// (docs/decisions.md, "The page sheet, simplified").
    func pickInTabsMenu(_ identifier: String, file: StaticString = #filePath, line: UInt = #line) {
        openTabsMenu(file: file, line: line)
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
