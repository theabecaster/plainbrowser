import XCTest

/// Frame strips of every tab-close path for design review (docs/ui-motion.md §7: "30 fps strips
/// show no pop, no blank frame"): closing the page on screen from the tabs menu, closing a tab in
/// the strip (wide windows), closing a card in the switcher, and closing a row in the expanded
/// sidebar (wide windows). Each close's spring is 0.3-0.32 s; at `-PlainAnimationSpeed 0.05` it
/// runs ~6.4 s, so 10 shots 0.6 s apart cover the spring and its rest. XCUITest's tap waits for
/// the app to go idle (including slowed animations like menu dismissal), so `-PlainTabCloseAfter 10`
/// delays each close by 10 s in Debug builds; the test measures from the tap and pauses for the
/// remaining delay so the first shot lands just after the close starts. For design review, not a
/// test of behavior: skips itself unless `PLAIN_CAPTURE=1` reaches the runner
/// (`TEST_RUNNER_PLAIN_CAPTURE=1`). Run with:
/// `scripts/matrix.sh --rows 17,duo-inner,ipad-pro-land,17-motion -only-testing:PlainUITests/TabCloseCaptureTests`.
@MainActor
final class TabCloseCaptureTests: XCTestCase {
    private let closeDelay: TimeInterval = 10
    private var tag = "close"
    private var server: TestServer!

    override func setUp() async throws {
        continueAfterFailure = true
    }

    override func tearDown() async throws {
        server?.stop()
    }

    func testCaptureTabCloseStrips() throws {
        try captureCloses(private: false)
    }

    /// The same closes in private tabs, shot for shot (`<tag>-private-…`), with one regular tab
    /// open: the two strips side by side show the same motion on Night (owner, 2026-12-22).
    func testCapturePrivateTabCloseStrips() throws {
        try captureCloses(private: true)
    }

    private func captureCloses(private isPrivate: Bool) throws {
        // Up to four paths (10 s close delay + 10 shots 0.6 s apart each) plus a relaunch exceed 120 s.
        executionTimeAllowance = isPrivate ? 420 : 300
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        tag = (environment["PLAIN_CAPTURE_TAG"] ?? "close") + (isPrivate ? "-private" : "")
        server = try TestServer()
        try server.start()

        let openURLs = ["/a", "/b", "/c", "/long"].map { "http://" + server.address($0) }.joined(separator: ",")
        let baseArguments = ["-PlainAnimationSpeed", "0.05", "-PlainTabCloseAfter", String(Int(closeDelay))]
            + (isPrivate ? ["-PlainOpen", "http://" + server.address("/a"), "-PlainOpenPrivate", openURLs] : ["-PlainOpen", openURLs])

        var app = launch(baseArguments)
        // Let the four -PlainOpen pages settle before capturing. Five pages open one at a time, and
        // the slowed change into private (0.35 s, 7 s here) has to end too.
        let settling: TimeInterval = isPrivate ? 14 : 3
        pause(settling)
        var openTabs = 4

        let strip = app.otherElements["tabStrip"]
        let hasStrip = strip.exists

        // Path 1: closing the page on screen from the tabs menu (every screen).
        // The tabs menu's owner: Tabs, or More on the phone bar.
        let tabsButton = app.hasPhoneBar() ? app.buttons["more"].firstMatch : app.tabsButton
        if tabsButton.waitFor(timeout: 5) {
            longPress(tabsButton, in: app)
            let closeTab = app.buttons["menu.closeTab"].firstMatch
            if closeTab.waitFor(timeout: 5) {
                tapThenWaitForClose { tap(closeTab, in: app) }
                for f in 0..<10 { shot(String(format: "1-page-%02d", f), every: 0.6) }
                // Let the slowed close and toast settle.
                pause(4)
                openTabs -= 1
            } else {
                recordMissing("1-page-missing", detail: "menu.closeTab did not appear")
                app.tapOutsideOverlay()
            }
        } else {
            recordMissing("1-page-missing", detail: "tabs button did not appear")
        }

        // Path 2: closing a tab in the strip (wide windows only).
        if hasStrip {
            shot("2-strip-before")
            let stripTabClose = strip.descendants(matching: .any).matching(identifier: "stripTab")
                .buttons["Close Tab"].firstMatch
            let stripClose = stripTabClose.exists ? stripTabClose : strip.buttons["Close Tab"].firstMatch
            if stripClose.exists {
                tapThenWaitForClose { tap(stripClose, in: app) }
                for f in 0..<10 { shot(String(format: "2-strip-%02d", f), every: 0.6) }
                // Let the slowed strip close and width hold settle.
                pause(4)
                openTabs -= 1
            } else {
                // TabStripCell is an accessibility element, so XCUITest may not expose its close
                // button separately; fall back to the trailing close button of the selected tab.
                let stripTabs = strip.descendants(matching: .any).matching(identifier: "stripTab")
                let selected = stripTabs.matching(NSPredicate(format: "value == 'Selected'")).firstMatch
                let target = selected.exists ? selected : stripTabs.firstMatch
                if target.exists, app.showsInWindow(target) {
                    XCTContext.runActivity(named: "strip Close Tab button not exposed; tapping selected stripTab trailing close") { _ in }
                    tapThenWaitForClose { tapTrailingClose(of: target, insetFromRight: 22, in: app) }
                    for f in 0..<10 { shot(String(format: "2-strip-%02d", f), every: 0.6) }
                    pause(4)
                    openTabs -= 1
                } else {
                    recordMissing("2-strip-missing", detail: "strip Close Tab button and selected stripTab not found")
                }
            }
        }

        // Path 3: closing a card in the switcher (every screen).
        // Reopen tabs so at least 3 exist before entering the slowed switcher zoom.
        while openTabs < 3 {
            guard reopenTab(in: app, path: "/c", heading: "Page C", private: isPrivate) else { break }
            openTabs += 1
        }
        if tabsButton.waitFor(timeout: 5) {
            tap(tabsButton, in: app)
            // Wait for the slowed zoom into the switcher to settle.
            pause(8)
            shot("3-gallery-before")
            let cardCloses = app.buttons.matching(identifier: "closeTab")
            if cardCloses.firstMatch.waitFor(timeout: 5), let closeCard = firstTappable(in: cardCloses, of: app) {
                tapThenWaitForClose { tap(closeCard, in: app) }
                for f in 0..<10 { shot(String(format: "3-card-%02d", f), every: 0.6) }
                // Let the slowed card throw and reflow settle.
                pause(4)
            } else {
                recordMissing("3-card-missing", detail: "no hittable closeTab button in gallery")
            }
        } else {
            recordMissing("3-card-missing", detail: "tabs button did not appear for gallery")
        }

        // Path 4: closing the focused row in the expanded sidebar (wide windows only): the last
        // page opened, so the page on screen leaves with its row.
        if hasStrip {
            app.terminate()
            app = launch(baseArguments + ["-PlainTabLayout", "left", "-PlainSidebar", "expanded"])
            // Let the pages and expanded sidebar settle: a tap sent before they do waits for the
            // app to idle, and the close then lands after the last shot.
            pause(max(settling, 14))
            let sidebarCloses = app.buttons.matching(identifier: "sideTab.close")
            if sidebarCloses.firstMatch.waitFor(timeout: 3), let closeRow = lastTappable(in: sidebarCloses, of: app) {
                shot("4-sidebar-before")
                tapThenWaitForClose { tap(closeRow, in: app) }
                for f in 0..<10 { shot(String(format: "4-sidebar-%02d", f), every: 0.6) }
            } else {
                // SideTabCell is an accessibility element, so XCUITest may not expose sideTab.close
                // separately; fall back to the last visible row's trailing close button.
                let sideRows = app.otherElements["sideTabs"].descendants(matching: .any).matching(identifier: "sideTab")
                if sideRows.firstMatch.waitFor(timeout: 3), let row = lastTappable(in: sideRows, of: app) {
                    XCTContext.runActivity(named: "sideTab.close not exposed; tapping last sideTab trailing close") { _ in }
                    shot("4-sidebar-before")
                    tapThenWaitForClose { tapTrailingClose(of: row, insetFromRight: 26, in: app) }
                    for f in 0..<10 { shot(String(format: "4-sidebar-%02d", f), every: 0.6) }
                } else {
                    recordMissing("4-sidebar-missing", detail: "sideTab.close and sideTab row did not appear")
                }
            }
        }

        app.terminate()
    }

    private func launch(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += arguments
        app.launch()
        if ProcessInfo.processInfo.environment["PLAIN_MATRIX_ORIENTATION"] == "landscape" {
            XCUIDevice.shared.orientation = .landscapeLeft
        }
        XCTAssertTrue(app.waitForFirstScreen(timeout: 10))
        return app
    }

    @discardableResult
    private func reopenTab(in app: XCUIApplication, path: String, heading: String, private isPrivate: Bool) -> Bool {
        let tabs = app.hasPhoneBar() ? app.buttons["more"].firstMatch : app.tabsButton
        guard tabs.waitFor(timeout: 5) else {
            recordMissing("3-reopen-missing", detail: "tabs button missing when reopening tab")
            return false
        }
        longPress(tabs, in: app)
        let newTab = app.buttons[isPrivate ? "menu.newPrivateTab" : "menu.newTab"].firstMatch
        guard newTab.waitFor(timeout: 5) else {
            recordMissing("3-reopen-missing", detail: "menu.newTab missing when reopening tab")
            app.tapOutsideOverlay()
            return false
        }
        tap(newTab, in: app)
        let field = app.textFields["searchField"].firstMatch
        guard field.waitFor(timeout: 10) else {
            recordMissing("3-reopen-missing", detail: "searchField did not appear after menu.newTab")
            return false
        }
        field.typeText(server.address(path) + "\n")
        _ = app.webViews.staticTexts[heading].firstMatch.waitFor(timeout: 10)
        // Let the slowed search sheet dismissal finish before opening the switcher.
        pause(4)
        return true
    }

    private func firstTappable(in query: XCUIElementQuery, of app: XCUIApplication) -> XCUIElement? {
        let elements = query.allElementsBoundByIndex
        if let hittable = elements.first(where: { $0.exists && $0.isHittable }) {
            return hittable
        }
        return elements.first(where: { app.showsInWindow($0) })
    }

    private func lastTappable(in query: XCUIElementQuery, of app: XCUIApplication) -> XCUIElement? {
        let elements = query.allElementsBoundByIndex
        return elements.last { $0.exists && $0.isHittable } ?? elements.last { app.showsInWindow($0) }
    }

    private func tapThenWaitForClose(_ action: () -> Void) {
        let start = Date()
        action()
        let elapsed = Date().timeIntervalSince(start)
        if elapsed > closeDelay {
            XCTContext.runActivity(named: "close began during the tap's idle wait; strip may miss the start") { _ in }
        }
        let remaining = max(0, closeDelay - elapsed - 0.2)
        if remaining > 0 {
            pause(remaining)
        }
    }

    private func tap(_ element: XCUIElement, in app: XCUIApplication) {
        if element.isHittable {
            element.tap()
        } else {
            app.tapMiddle(of: element)
        }
    }

    private func longPress(_ element: XCUIElement, in app: XCUIApplication) {
        if element.isHittable {
            element.press(forDuration: 1.0)
        } else {
            app.point(in: element).press(forDuration: 1.0)
        }
    }

    private func tapTrailingClose(of cell: XCUIElement, insetFromRight: CGFloat, in app: XCUIApplication) {
        let window = app.windowFrame
        let frame = cell.frame
        app.windowPoint(.zero).withOffset(CGVector(
            dx: frame.maxX - insetFromRight - window.minX,
            dy: frame.midY - window.minY
        )).tap()
    }

    private func recordMissing(_ name: String, detail: String) {
        XCTContext.runActivity(named: "\(name): \(detail)") { _ in
            MainActor.assumeIsolated { shot(name) }
        }
    }

    private func shot(_ name: String, every interval: TimeInterval = 0) {
        attachEveryScreen("\(tag)-\(name)")
        if interval > 0 { pause(interval) }
    }
}
