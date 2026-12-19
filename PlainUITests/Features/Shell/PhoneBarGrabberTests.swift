import XCTest

/// The phone bar's grabber (owner, 2026-12-11; lead, variant B; docs/state-rules.md, "The phone
/// bar"): the tabs slot drawn as a grabber inside the pill. It takes no touch: the swipe up from
/// the bar opens the switcher, More's hold the tabs menu, the page sheet's All Tabs the tap.
/// The swipe up's first points move the page before the pan begins, and every other touch ends
/// them (the bar log, `-PlainBarLog`: `lift`, `swipe`, `rest-<why>`). The taught swipe up shows at
/// most three times, once a launch, never after a swipe (`-PlainSwitcherHint` turns it on here).
/// The Duo's bars and the top bar keep the Tabs button: each test skips off the phone bar.
@MainActor
final class PhoneBarGrabberTests: XCTestCase {
    private var server: TestServer!
    private var app: XCUIApplication!

    /// `restores`: a relaunch on the test store, which shows the last tab instead of the field.
    private func launch(
        _ arguments: [String] = [], store: [String] = ["-PlainInMemoryStore"], restores: Bool = false
    ) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil { server = try startTestServer() }
        let app = XCUIApplication.isolated()
        app.launchArguments += store + ["-PlainBarLog"] + arguments
        app.launch()
        if !restores { XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5)) }
        self.app = app
        return app
    }

    private func open(_ app: XCUIApplication, _ path: String, _ heading: String) throws {
        app.submit(server.address(path))
        app.waitForPage(heading)
        try XCTSkipUnless(app.onPhoneBar, "the Duo's bars and the top bar keep the Tabs button")
    }

    private var gallery: XCUIElement { app.scrollViews["tabGallery"] }

    private func log(_ app: XCUIApplication) -> XCUIElement {
        let log = app.descendants(matching: .any).matching(identifier: "plainBarLog").firstMatch
        XCTAssertTrue(log.waitFor(timeout: 2), "the bar log is on")
        return log
    }

    /// The log's events since `count`.
    private func events(_ log: XCUIElement, since count: Int) -> [String] {
        let parts = (log.value as? String ?? "0").split(separator: " ", maxSplits: 1)
        let now = parts.first.flatMap { Int($0) } ?? 0
        let recent = parts.count > 1 ? parts[1].split(separator: ",").map(String.init) : []
        return Array(recent.suffix(max(0, min(now - count, recent.count))))
    }

    private func count(_ log: XCUIElement) -> Int {
        (log.value as? String ?? "0").split(separator: " ").first.flatMap { Int($0) } ?? 0
    }

    /// No first points left lifted: every `lift` is followed by its end (`swipe` or `rest-…`).
    private func assertNothingLeftLifted(_ events: [String], file: StaticString = #filePath, line: UInt = #line) {
        var lifted = false
        for event in events {
            if event == "lift" || event == "hint" { lifted = true }
            if event == "swipe" || event.hasPrefix("rest-") { lifted = false }
        }
        XCTAssertFalse(lifted, "the page was left lifted: \(events)", file: file, line: line)
    }

    private func backToThePage(_ app: XCUIApplication, heading: String) {
        let done = app.buttons["galleryDone"]
        if done.waitFor(timeout: 2) { done.tap() } else { app.tapOutsideOverlay() }
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 5))
        app.waitForPage(heading)
    }

    // MARK: The way in

    /// The grabber inside the pill takes no touch and has no element of its own: the address
    /// carries the tab count, as the Tabs button's value did, and Show All Tabs; no "tabs" button
    /// on the phone bar.
    func testTheAddressCarriesTheTabCount() throws {
        let app = try launch()
        try open(app, "/a", "Page A")
        let pill = app.buttons["addressPill"].firstMatch
        XCTAssertTrue(pill.waitFor(timeout: 3))
        XCTAssertTrue((pill.value as? String ?? "").hasSuffix("1 tab"), "the tab count: \(pill.value ?? "")")
        XCTAssertFalse(app.tabsButton.exists, "no tabs button on the phone bar")
    }

    /// A swipe up from the pill is the swipe up: the page follows from its first points, the
    /// swipe takes it over, the switcher opens.
    func testSwipeUpFromThePillOpensTheSwitcher() throws {
        let app = try launch()
        try open(app, "/a", "Page A")
        let pill = app.buttons["addressPill"].firstMatch, log = log(app)
        XCTAssertTrue(pill.waitForStableFrame(), "the bar settled")
        let before = count(log)
        let start = pill.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -320)), withVelocity: .slow, thenHoldForDuration: 0.2)
        XCTAssertTrue(gallery.waitFor(timeout: 5), "the switcher opens")
        let seen = events(log, since: before)
        XCTAssertTrue(seen.contains("lift"), "the page followed the first points: \(seen)")
        XCTAssertTrue(seen.contains("swipe"), "the swipe took them over: \(seen)")
        assertNothingLeftLifted(seen)
        backToThePage(app, heading: "Page A")
    }

    /// The page sheet's Show All Tabs is the tap into the switcher.
    func testThePageSheetShowsAllTabs() throws {
        let app = try launch()
        try open(app, "/a", "Page A")
        app.buttons["more"].firstMatch.tap()
        let chip = app.buttons["more.allTabs"]
        XCTAssertTrue(chip.waitFor(timeout: 3), "the sheet has Show All Tabs")
        XCTAssertEqual(chip.label, "Show All Tabs")
        let newTab = app.buttons["more.newTab"]
        XCTAssertTrue(newTab.exists)
        XCTAssertEqual(chip.frame.midY, newTab.frame.midY, accuracy: 2, "beside New Tab")
        XCTAssertLessThan(newTab.frame.maxY, app.buttons["menu.history"].frame.minY, "a tabs row above the places")
        chip.tap()
        XCTAssertTrue(gallery.waitFor(timeout: 5), "the switcher opens")
    }

    /// A hold on More opens the tabs menu, as Tabs' long press did; a tap on More is the page
    /// sheet as before.
    func testHoldingMoreOpensTheTabsMenu() throws {
        let app = try launch(["-PlainUITestNoMenuDrag"])
        try open(app, "/a", "Page A")
        app.buttons["more"].firstMatch.press(forDuration: 1.2)
        let newPrivate = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'New Private Tab'")).firstMatch
        XCTAssertTrue(newPrivate.waitFor(timeout: 3), "the tabs menu opens")
        XCTAssertFalse(app.otherElements["pageSheet"].exists, "a hold is not a tap")
    }

    /// Start joins (lead, 2026-12-11): with another tab, Start's address carries the tab count and
    /// More's hold is the tabs menu.
    func testStartWithAnotherTabHasTheTabsMenuOnMore() throws {
        let app = try launch(["-PlainUITestNoMenuDrag"])
        try open(app, "/a", "Page A")
        app.buttons["more"].firstMatch.press(forDuration: 1.2)
        let newTab = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'New Tab'")).firstMatch
        XCTAssertTrue(newTab.waitFor(timeout: 3), "the tabs menu opens")
        newTab.tap()
        app.closeSearchSheet()
        let pill = app.buttons["addressPill"].firstMatch
        XCTAssertTrue(waitUntil(timeout: 3) { (pill.value as? String ?? "").hasSuffix("2 tabs") }, "the tab count on Start")
        app.buttons["more"].firstMatch.press(forDuration: 1.2)
        let showAll = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Show All Tabs'")).firstMatch
        XCTAssertTrue(showAll.waitFor(timeout: 3), "the tabs menu opens on Start")
        showAll.tap()
        XCTAssertTrue(gallery.waitFor(timeout: 5), "the switcher opens from Start")
    }

    // MARK: The first points end cleanly

    /// A sideways swipe on the pill switches tabs: the swipe up's first points never start, and
    /// nothing is left lifted.
    func testASidewaysTabSwipeNeverLiftsThePage() throws {
        let app = try launch(["-PlainUITestNoMenuDrag"])
        try open(app, "/a", "Page A")
        openBInBackground(app)
        let log = log(app)
        let before = count(log)
        let pill = app.buttons["addressPill"].firstMatch
        let start = pill.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
        // Mostly sideways with a little upward: the page goes to the next tab, not up.
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: -220, dy: -12)), withVelocity: .default, thenHoldForDuration: 0.1)
        app.waitForPage("Page B")
        XCTAssertFalse(gallery.exists)
        let seen = events(log, since: before)
        XCTAssertFalse(seen.contains("lift"), "a sideways swipe never lifts: \(seen)")
        assertNothingLeftLifted(seen)
    }

    /// A tap on the pill opens the field: nothing lifts.
    func testAPillTapNeverLiftsThePage() throws {
        let app = try launch()
        try open(app, "/a", "Page A")
        let log = log(app)
        let before = count(log)
        app.buttons["addressPill"].firstMatch.tap()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 3), "the field opens")
        let seen = events(log, since: before)
        XCTAssertFalse(seen.contains("lift"), "a tap never lifts: \(seen)")
    }

    /// A finger that starts up the pill and then holds: the page lifted a few points, then the
    /// hold's page sheet takes the touch and the page settles back.
    func testAHoldAfterTheFirstPointsSettlesThePageBack() throws {
        let app = try launch()
        try open(app, "/a", "Page A")
        let log = log(app)
        let before = count(log)
        let pill = app.buttons["addressPill"].firstMatch
        let start = pill.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        // Up 7 pt, under the pan's own start (about 10 pt), then held past the long press.
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -7)), withVelocity: .slow, thenHoldForDuration: 1.5)
        XCTAssertTrue(app.buttons["more.newTab"].waitFor(timeout: 3) || app.buttons["menu.settings"].waitFor(timeout: 1), "the hold opened the page sheet")
        let seen = events(log, since: before)
        XCTAssertFalse(gallery.exists, "a hold is not the swipe up")
        if seen.contains("lift") {
            XCTAssertTrue(seen.contains { $0.hasPrefix("rest-") }, "the first points ended: \(seen)")
        }
        assertNothingLeftLifted(seen)
    }

    /// The small pill (the bar collapsed by a scroll) takes taps only: a drag up on it never
    /// lifts the page, as the first points never run while the bar is collapsing or collapsed.
    func testTheFirstPointsNeverRunOnACollapsedBar() throws {
        let app = try launch()
        try open(app, "/long", "Long Read")
        let webView = app.webViews.firstMatch
        func point(_ y: CGFloat) -> XCUICoordinate { webView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: y)) }
        point(0.7).press(forDuration: 0.05, thenDragTo: point(0.45), withVelocity: .slow, thenHoldForDuration: 0.4)
        let pill = app.buttons["addressPill"].firstMatch
        XCTAssertTrue(pill.waitForStableFrame(), "the bar settled")
        XCTAssertFalse(app.buttons["more"].firstMatch.isHittable, "the bar collapsed")
        let log = log(app)
        let before = count(log)
        let start = pill.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -8)), withVelocity: .slow, thenHoldForDuration: 0.2)
        let seen = events(log, since: before)
        XCTAssertFalse(seen.contains("lift"), "no first points on a collapsed bar: \(seen)")
    }

    // MARK: The taught swipe up

    /// It shows right after the person puts a tab behind the page: at most three times, once a
    /// launch. The test store keeps the count across relaunches, and the tabs a relaunch restores
    /// never start it (the next hold on a link still opens its menu).
    func testTheTaughtSwipeUpShowsAtMostThreeTimes() throws {
        var shown = 0
        for launchIndex in 0..<4 {
            let first = launchIndex == 0
            let store = first ? ["-PlainTestStore", "-PlainResetStore"] : ["-PlainTestStore"]
            let app = try launch(["-PlainSwitcherHint", "-PlainUITestNoMenuDrag"], store: store, restores: !first)
            if first {
                try open(app, "/a", "Page A")
            } else {
                // The relaunch shows Page A again: the tabs opened behind it stayed behind.
                app.waitForPage("Page A")
                // The last tab, not search over it: a search sheet would take every hold below.
                XCTAssertTrue(app.textFields["searchField"].waitForNonExistence(timeout: 2),
                              "launch \(launchIndex + 1) opened to the last tab, not to search")
            }
            let log = log(app)
            if !first {
                // Restored tabs are no act of the person's: nothing starts on its own.
                XCTAssertFalse(waitUntil(timeout: 3) { self.events(log, since: 0).contains("hint") },
                               "launch \(launchIndex + 1): restored tabs started it: \(events(log, since: 0))")
            }
            let before = count(log)
            openBInBackground(app)
            // The menu's dismissal, the settle (0.3 s) and the motion (about 0.65 s).
            let came = waitUntil(timeout: 5) { self.events(log, since: before).contains("rest-shown") }
            if came { shown += 1 }
            XCTAssertEqual(came, launchIndex < 3, "launch \(launchIndex + 1): \(events(log, since: before))")
            assertNothingLeftLifted(events(log, since: before))
            if launchIndex == 0 {
                // Once a launch: another background tab shows nothing more.
                let again = count(log)
                openBInBackground(app)
                XCTAssertFalse(waitUntil(timeout: 4) { self.events(log, since: again).contains("hint") }, "once a launch")
            }
            app.terminateKeepingLastTab()
        }
        XCTAssertEqual(shown, 3)
    }

    /// Once a swipe up has opened the switcher, it never shows again.
    func testTheTaughtSwipeUpNeverShowsAfterASwipe() throws {
        let app = try launch(["-PlainSwitcherHint", "-PlainUITestNoMenuDrag"])
        try open(app, "/a", "Page A")
        let pill = app.buttons["addressPill"].firstMatch
        let start = pill.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -340)), withVelocity: .slow, thenHoldForDuration: 0.2)
        XCTAssertTrue(gallery.waitFor(timeout: 5), "the swipe opened the switcher")
        backToThePage(app, heading: "Page A")
        let log = log(app)
        let before = count(log)
        openBInBackground(app)
        XCTAssertFalse(waitUntil(timeout: 4) { self.events(log, since: before).contains("hint") }, "retired by the swipe")
    }

    /// A link the person taps that opens a new tab is an act too: once the new tab's page has
    /// loaded and the screen is quiet, it shows there.
    func testALinksNewTabShowsItOnceLoaded() throws {
        let app = try launch(["-PlainSwitcherHint"])
        app.submit(server.address("/opener"))
        app.waitForPage("Opener Page")
        try XCTSkipUnless(app.onPhoneBar, "the Duo's bars and the top bar keep the Tabs button")
        let log = log(app)
        let before = count(log)
        app.webViews.links["Open B in a new tab"].tap()
        app.waitForPage("Page B")
        XCTAssertTrue(waitUntil(timeout: 7) { self.events(log, since: before).contains("rest-shown") },
                      "shown on the new tab: \(events(log, since: before))")
    }

    /// New Tab is an act that ends when the new tab shows its first page: the field, the typing
    /// and the go are part of it. Once the page has loaded and the screen is quiet, it shows.
    func testANewTabShowsItOnceItsFirstPageLoads() throws {
        let app = try launch(["-PlainSwitcherHint"])
        try open(app, "/a", "Page A")
        let log = log(app)
        let before = count(log)
        try app.typeKeyReachingPlain("t", modifierFlags: .command)
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5), "New Tab opened its field")
        app.submit(server.address("/b"))
        app.waitForPage("Page B")
        XCTAssertTrue(waitUntil(timeout: 7) { self.events(log, since: before).contains("rest-shown") },
                      "shown once the new tab's page loaded: \(events(log, since: before))")
        XCTAssertFalse(events(log, since: before).contains { $0.hasPrefix("hint-skip-") }, "the typing never skipped it")
    }

    /// A touch after the new tab's page has loaded and before the moment skips it, and it never
    /// starts later on its own. The settle is stretched to 3 s so the tap lands in it.
    func testATapRightAfterANewTabsPageLoadsSkipsIt() throws {
        let app = try launch(["-PlainSwitcherHint", "-PlainSwitcherHintSettle", "3"])
        try open(app, "/a", "Page A")
        let log = log(app)
        let before = count(log)
        try app.typeKeyReachingPlain("t", modifierFlags: .command)
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5), "New Tab opened its field")
        app.submit(server.address("/b"))
        app.waitForPage("Page B")
        app.webViews.staticTexts["Page B"].tap()
        XCTAssertTrue(waitUntil(timeout: 3) { self.events(log, since: before).contains("hint-skip-touch") },
                      "the tap skipped it: \(events(log, since: before))")
        XCTAssertFalse(waitUntil(timeout: 5) { self.events(log, since: before).contains("hint") },
                       "never later on its own: \(events(log, since: before))")
    }

    /// A touch between the act and its moment (here a drag on the page) skips it, and it never
    /// starts later on its own; the next tab the person opens is the next try. The settle is
    /// stretched to 3 s so the drag lands before the moment.
    func testATouchBeforeTheMomentSkipsItUntilTheNextTab() throws {
        let app = try launch(["-PlainSwitcherHint", "-PlainUITestNoMenuDrag", "-PlainSwitcherHintSettle", "3"])
        try open(app, "/a", "Page A")
        let log = log(app)
        let before = count(log)
        openBInBackground(app)
        app.webViews.firstMatch.swipeUp(velocity: .slow)
        XCTAssertTrue(waitUntil(timeout: 3) { self.events(log, since: before).contains("hint-skip-touch") },
                      "the touch skipped it: \(events(log, since: before))")
        app.webViews.firstMatch.swipeDown(velocity: .fast)
        XCTAssertFalse(waitUntil(timeout: 5) { self.events(log, since: before).contains("hint") },
                       "never later on its own: \(events(log, since: before))")
        let next = count(log)
        openBInBackground(app)
        XCTAssertTrue(waitUntil(timeout: 7) { self.events(log, since: next).contains("rest-shown") },
                      "the next tab is the next try: \(events(log, since: next))")
    }

    /// It never costs a touch: a hold on a link that lands early, midway or late in the motion's
    /// rise (`FixedChoices.switcherHintRise`, 0.32 s) is the page's, and opens the link's menu.
    /// The app logs where in the motion each touch landed (`hint-touch-<ms>`). A synthesized hold
    /// lands 0 to 300 ms later than asked (measured 2026-12-11 on se, 17 and Pro Max), so the test
    /// cannot place one to the millisecond: it aims each try at the band still missing, from the
    /// lateness seen so far, until a landing falls in each band: under 100 ms, 100 to 220 ms, 220
    /// to 400 ms. Every hold, in a band or not, must open the menu and leave nothing lifted.
    func testAHoldDuringTheTaughtMotionIsThePages() throws {
        // Up to fifteen launches, about 12 s each: more than the default 2 min.
        executionTimeAllowance = 300
        let bands: [(name: String, range: Range<Double>)] = [("early", 0..<100), ("midway", 100..<220), ("late", 220..<400)]
        var covered = Set<String>()
        var lateness: [Double] = []
        var landings: [String] = []
        for _ in 0..<15 {
            guard let band = bands.first(where: { !covered.contains($0.name) }) else { break }
            let mid = (band.range.lowerBound + band.range.upperBound) / 2
            // The motion starts about as the tap on Open in Background returns (its menu's fade and
            // the 1 s settle run during the tap): the wait is the band's middle less the lateness.
            let late = lateness.isEmpty ? 100 : lateness.reduce(0, +) / Double(lateness.count)
            let delay = max(0, (mid - late) / 1000)
            let app = try launch(["-PlainSwitcherHint", "-PlainUITestNoMenuDrag", "-PlainSwitcherHintSettle", "1"])
            try open(app, "/a", "Page A")
            let log = log(app)
            let link = app.webViews.links["Go to B"]
            XCTAssertTrue(link.waitFor(timeout: 5))
            let frame = link.frame
            let point = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY))
            let before = count(log)
            openBInBackground(app)
            // The sleep stays on purpose: the delay is what this test aims (a hold at a set
            // time into the motion), not a wait for something to happen.
            Thread.sleep(forTimeInterval: delay)
            point.press(forDuration: 1.2)
            let opened = app.buttons["linkMenu.openInBackground"].waitFor(timeout: 4)
            let seen = events(log, since: before)
            let landed = seen.compactMap { $0.hasPrefix("hint-touch-") ? Double($0.dropFirst("hint-touch-".count)) : nil }.first
            landings.append("aim \(band.name), waited \(Int(delay * 1000)) ms: \(landed.map { "landed \(Int($0)) ms" } ?? "no landing") \(seen)")
            print("HOLD AIM \(landings.last ?? "")")
            XCTAssertTrue(opened, "a hold on the link opens its menu (\(landings.last ?? ""))")
            assertNothingLeftLifted(seen)
            if let landed {
                lateness.append(landed - delay * 1000)
                if let hit = bands.first(where: { $0.range.contains(landed) }) { covered.insert(hit.name) }
            } else if seen.contains("rest-shown") {
                // The motion was over before the hold landed: it came later than thought.
                lateness.append(late + 300)
            } else {
                // No motion before the hold: it came earlier than thought.
                lateness.append(late - 200)
            }
            app.terminate()
        }
        XCTAssertEqual(covered.count, bands.count, "a hold in each band of the motion: \(landings)")
        let note = XCTAttachment(string: landings.joined(separator: "\n"))
        note.name = "holds during the taught motion"
        note.lifetime = .keepAlways
        add(note)
    }

    /// Page A's "Go to B" link, opened in the background: a second tab, the hint's moment.
    private func openBInBackground(_ app: XCUIApplication) {
        let link = app.webViews.links["Go to B"]
        XCTAssertTrue(link.waitFor(timeout: 5))
        let item = app.buttons["linkMenu.openInBackground"]
        // The synthesized long press misses now and then (IframeLinkMenuTests): one more try.
        for _ in 0..<2 {
            link.press(forDuration: 1.2)
            if item.waitFor(timeout: 6) { break }
        }
        // The bar's log since launch says what the page was doing when the hold missed (a taught
        // swipe up running over it, for one).
        XCTAssertTrue(item.exists, "the link menu offers Open in Background; the bar's log since launch: \(events(log(app), since: 0))")
        item.tap()
    }
}
