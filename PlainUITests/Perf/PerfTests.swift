import PerfSignposts
import XCTest

/// The perf gate's measurements (perf/budgets.json). They mean something only on the device, in a
/// Release build: scripts/perf-gate.sh runs them that way through Perf.xctestplan.
@MainActor
final class PerfTests: XCTestCase {
    private static let iterations = 5
    /// For the bar swipe's spring (`Motion.tabSwitchSpring`, 0.35 s), with a wide margin for a
    /// loaded simulator.
    private static let swipeSettleWait: TimeInterval = 2
    /// For the gallery's zoom (`Motion.galleryZoom`, 0.3 s; Core Animation settles it near 1 s) to
    /// bring the gallery's bar in.
    private static let galleryZoomWait: TimeInterval = 1.5
    /// For a card's flight (0.3 s) and the reflow on a loaded simulator. A fixed wait, because a
    /// query during the motion costs the app's main thread.
    private static let closeMotionWait: TimeInterval = 1.5

    /// For the keyboard's rise (0.3 to 0.5 s), so `keyboardDidShow` ends the interval inside the
    /// measured block. The app is not queried meanwhile.
    private static let keyboardWait: TimeInterval = 1.5
    /// For the local suggestions (a database read) to reach the screen.
    private static let suggestionsWait: TimeInterval = 1

    private struct SetupFailed: Error {}

    private var options: XCTMeasureOptions {
        let options = XCTMeasureOptions()
        options.iterationCount = Self.iterations
        return options
    }

    /// From `main` to the first display-link callback after the window is visible
    /// (`launch.firstFrame`), no tab. Not XCTApplicationLaunchMetric: on iOS 27 it records nothing
    /// for Plain on the device and only in some runs on a simulator.
    func testLaunch() {
        let metric = XCTOSSignpostMetric(
            subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.launchFirstFrame)
        )
        prepareLaunchStore()
        measure(metrics: [metric], options: options) {
            Self.launchOnDiskStore().launch()
        }
    }

    /// The `launch` interval, no tab.
    func testLaunchToSearchFieldReady() {
        let metric = XCTOSSignpostMetric(
            subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.launch)
        )
        prepareLaunchStore()
        measure(metrics: [metric], options: options) {
            Self.launchOnDiskStore().launch()
        }
    }

    // MARK: The reference (not budgeted)

    /// The first frame, the splash and the step changes with the music on (the whole engine, output
    /// at zero) and the haptic companion. Not in the gate's plan: the intro shows by argument in
    /// Debug builds only. Run by hand for an A/B against a build without the soundtrack.
    func testIntroWithSoundtrack() throws {
        let names = [Signposts.launchFirstFrame, Signposts.introSplash, Signposts.introStep]
        let metrics = names.map {
            XCTOSSignpostMetric(subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name($0))
        }
        measure(metrics: metrics, options: options) {
            let app = XCUIApplication.isolated()
            // A recorder stands in for the Taptic Engine (the simulator has none).
            app.launchArguments += ["-PlainShowIntro", "-PlainAlternateIcons", "on", "-PlainSoundtrack", "silent", "-PlainIntroHaptics", "fake"]
            app.launch()
            for step in ["inside", "icon"] {
                let next = app.buttons["introNext"]
                XCTAssertTrue(next.waitForExistence(timeout: 10), "the intro did not show")
                next.tap()
                XCTAssertTrue(app.otherElements["intro.\(step)"].waitForExistence(timeout: 5), "no \(step) step")
            }
            // The last step's interval ends when its parts have settled.
            Thread.sleep(forTimeInterval: 1.2)
        }
    }

    /// Runs only when asked (`TEST_RUNNER_PLAIN_PERF_REFERENCE=1`): it measures UIKit's floor on
    /// the device, not Plain.
    private func requireReference() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["PLAIN_PERF_REFERENCE"] == "1", "the perf reference runs only when asked"
        )
    }

    /// The bare UIKit screen (`-PlainPerfReference`), with the same intervals as `testLaunch` and
    /// `testLaunchToSearchFieldReady`.
    func testReferenceLaunch() throws {
        try requireReference()
        measureReferenceLaunch([])
    }

    /// No keyboard at launch: `testLaunchToLastTab`'s floor.
    func testReferenceLaunchUnfocused() throws {
        try requireReference()
        measureReferenceLaunch(["-PlainPerfReferenceUnfocused"])
    }

    private func measureReferenceLaunch(_ extra: [String]) {
        let names = [Signposts.launchFirstFrame, Signposts.launch]
        let metrics = names.map {
            XCTOSSignpostMetric(subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name($0))
        }
        measure(metrics: metrics, options: options) {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainPerfReference"] + extra
            app.launch()
        }
    }

    /// With its keyboard up, read as `testMemoryWithTenTabs` reads Plain's: what UIKit, the
    /// keyboard and the test runner's accessibility hold before an app adds anything.
    func testReferenceMemory() throws {
        try requireReference()
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPerfReference"]
        app.launch()
        let focus = app.buttons["referenceFocus"]
        let done = app.buttons["referenceDone"]
        XCTAssertTrue(focus.waitFor(timeout: 5))
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "keyboard up")], timeout: Self.keyboardWait)
        measure(metrics: [XCTMemoryMetric(application: app)], options: options) {
            done.tap()
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "keyboard down")], timeout: Self.keyboardWait)
            focus.tap()
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "keyboard up")], timeout: Self.keyboardWait)
        }
    }

    /// `testMemoryWithTenTabs` with the address field's prediction traits off
    /// (`-PlainPerfLeanField`, AddressPill): what they hold in the keyboard. Runs with the
    /// reference.
    func testMemoryWithTenTabsLeanField() throws {
        try requireReference()
        try measureMemoryWithTenTabs(extraArguments: ["-PlainPerfLeanField"])
    }

    /// Typed as `testKeystrokeToSuggestions` types: its floor (`reference.keystroke`).
    func testReferenceKeystroke() throws {
        try requireReference()
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPerfReference"]
        app.launch()
        let field = app.textFields["referenceField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "keyboard up")], timeout: Self.keyboardWait)
        field.typeText("Plain Tes")
        let metric = XCTOSSignpostMetric(
            subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.referenceKeystroke)
        )
        let options = self.options
        options.invocationOptions = [.manuallyStop]
        measure(metrics: [metric], options: options) {
            field.typeText("t")
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "keystroke handled")], timeout: Self.suggestionsWait)
            stopMeasuring()
            field.typeText(XCUIKeyboardKey.delete.rawValue)
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "keystroke handled")], timeout: Self.suggestionsWait)
        }
    }

    /// To the keyboard at rest (`reference.ready`) and to its start (`reference.keyboardStart`):
    /// `testAddressBarFocus`'s floor.
    func testReferenceFocus() throws {
        try requireReference()
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPerfReference"]
        app.launch()
        let focus = app.buttons["referenceFocus"]
        let done = app.buttons["referenceDone"]
        XCTAssertTrue(focus.waitFor(timeout: 5))
        done.tap()
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "keyboard down")], timeout: Self.keyboardWait)
        let metrics = [Signposts.referenceReady, Signposts.referenceKeyboardStart].map {
            XCTOSSignpostMetric(subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name($0))
        }
        measure(metrics: metrics, options: options) {
            focus.tap()
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "keyboard up")], timeout: Self.keyboardWait)
            done.tap()
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "keyboard down")], timeout: Self.keyboardWait)
        }
    }

    private static func emptyStoreApp() -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestStore", "-PlainResetStore"]
        return app
    }

    /// From `main` to the first frame with the tab's picture and the resting bar on it
    /// (`launch.firstFrame`; the picture's decode, and any wait for it, is inside). The tab is left
    /// once in a fresh test store; each iteration relaunches into it.
    func testLaunchToLastTab() throws {
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let setup = Self.emptyStoreApp()
        setup.launch()
        let field = setup.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(setup.webViews.staticTexts["Long Read"].waitFor(timeout: 10))
        // Leaving the app keeps the page and its picture for the next launch.
        XCUIApplication.leaveForAnotherApp()
        Thread.sleep(forTimeInterval: 3)
        setup.terminate()

        let metric = XCTOSSignpostMetric(
            subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.launchFirstFrame)
        )
        measure(metrics: [metric], options: options) {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainTestStore", Self.splashArgument]
            app.launch()
        }
    }

    /// The measured launches play the launch splash, as a user's cold launch does (an isolated run
    /// has none unless it asks).
    private static let splashArgument = "-PlainSplash"

    /// A database on disk like a real launch, not the in-memory one: emptied and migrated once
    /// here, then reopened by every measured launch.
    private func prepareLaunchStore() {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestStore", "-PlainResetStore"]
        app.launch()
        // The search field shows before the database opens, so the isolation marker says when it is
        // ready.
        XCTAssertTrue(app.waitForStoreReady(), "the test store did not open")
        app.terminate()
    }

    private static func launchOnDiskStore() -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestStore", splashArgument]
        return app
    }

    /// Side by side and both live, with the search sheet closed. The store starts empty each launch
    /// (`-PlainTestStore -PlainResetStore`, honored in Release), so tabs left by earlier runs are
    /// never restored, archived at launch or made neighbours.
    private func launchWithTwoTabs(_ server: TestServer) throws -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestStore", "-PlainResetStore"]
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.typeText(server.address("/a") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 10))
        // New Tab by identifier: a label match could find another "New Tab".
        app.openTabsMenu()
        let newTab = app.buttons["menu.newTab"]
        XCTAssertTrue(newTab.waitFor(timeout: 3))
        newTab.tap()
        XCTAssertTrue(field.waitFor(timeout: 2))
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 10))
        // The phone bar has no Tabs button; its address carries the count.
        let tabs = app.tabsButton
        let twoTabs = app.hasPhoneBar() ? app.barTabCount() == "2 tabs" : tabs.waitFor(timeout: 3) && tabs.label == "Tabs"
        guard twoTabs else {
            XCTFail("setup did not reach two tabs; the bar reads \(app.barTabCount())")
            throw SetupFailed()
        }
        return app
    }

    /// The tabs button to the page at rest on its card (`gallery.show`).
    func testGalleryOpen() throws {
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = try launchWithTwoTabs(server)
        let metric = XCTOSSignpostMetric(
            subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.galleryShow)
        )
        // The dead time before the page moves, inside it (reported, not budgeted).
        let firstFrame = XCTOSSignpostMetric(
            subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.galleryShowFirstFrame)
        )
        let gallery = app.scrollViews["tabGallery"]
        let done = app.buttons["galleryDone"]
        let phoneBar = app.hasPhoneBar()
        measure(metrics: [metric, firstFrame], options: options) {
            app.openSwitcherDirectly(phoneBar: phoneBar)
            // The cards' scroll view exists from the first frame, but Done fades in over the zoom's
            // second half, and a tap before then finds no match. Wait out the zoom without querying
            // the app (a query costs its main thread mid-interval), then wait for Done.
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "gallery settles")], timeout: Self.galleryZoomWait)
            XCTAssertTrue(done.waitForExistence(timeout: 3), "the gallery did not open")
            done.tap()
            XCTAssertTrue(gallery.waitForNonExistence(timeout: 3))
        }
    }

    /// From the finger lifting until the page settles (`tab.swipeSettle`). Alternates direction, so
    /// each iteration has a neighbour.
    func testBarSwipe() throws {
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = try launchWithTwoTabs(server)
        let metric = XCTOSSignpostMetric(
            subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.tabSwipeSettle)
        )
        let pill = app.buttons["addressPill"]
        var toPrevious = true
        let handoff = XCTOSSignpostMetric(
            subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.tabSwipeHandoff)
        )
        measure(metrics: [metric, handoff], options: options) {
            if toPrevious { pill.swipeRight(velocity: .fast) } else { pill.swipeLeft(velocity: .fast) }
            // The swipe call returns when the finger lifts, while the page still springs, and the
            // metric only counts an interval that ends inside this block. No query meanwhile: it
            // costs the app's main thread mid-interval.
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "page settles")], timeout: Self.swipeSettleWait)
            // Then check the swipe really switched: the page it left is out of the window.
            let left = toPrevious ? "Long Read" : "Page A"
            XCTAssertFalse(app.webViews.staticTexts[left].exists, "the bar swipe did not switch tabs")
            toPrevious.toggle()
        }
    }

    // MARK: Interactions after launch

    /// In an isolated in-memory store.
    private func launchOnPage(
        _ server: TestServer, _ path: String, heading: String, extraArguments: [String] = []
    ) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += extraArguments
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.typeText(server.address(path) + "\n")
        XCTAssertTrue(app.webViews.staticTexts[heading].waitFor(timeout: 20), "page \"\(heading)\" did not show")
        return app
    }

    /// Settings, from the page sheet's Settings until its sheet is on screen and settled
    /// (`settings.show`). Not in the Perf plan: run it by name to compare two builds on one host.
    func testSettingsOpen() throws {
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = launchOnPage(server, "/a", heading: "Page A")
        let metric = XCTOSSignpostMetric(
            subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.settingsShow)
        )
        let sheet = app.otherElements["settingsSheet"]
        measure(metrics: [metric], options: options) {
            app.buttons["more"].tap()
            XCTAssertTrue(app.buttons["menu.settings"].waitForExistence(timeout: 3))
            app.buttons["menu.settings"].tap()
            // The sheet rises; `settings.show` ends inside this wait. No query meanwhile.
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "sheet up")], timeout: 1.2)
            XCTAssertTrue(sheet.waitForExistence(timeout: 3), "Settings did not open")
            app.buttons["Done"].firstMatch.tap()
            XCTAssertTrue(sheet.waitForNonExistence(timeout: 3))
        }
    }

    func testAddressBarFocus() throws {
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = launchOnPage(server, "/a", heading: "Page A")
        let pill = app.buttons["addressPill"]
        let field = app.textFields["searchField"]
        let metric = XCTOSSignpostMetric(
            subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.urlBarReady)
        )
        // Its part before the keyboard starts rising, for the breakdown (not budgeted).
        let start = XCTOSSignpostMetric(
            subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.urlBarKeyboardStart)
        )
        // Return until the main thread is free of it: the load handed over, the sheet on its way, the
        // keyboard let go (not budgeted; docs/perf-log.md, "Return and the start screen's card").
        let submit = XCTOSSignpostMetric(
            subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.addressSubmit)
        )
        var toB = true
        measure(metrics: [metric, start, submit], options: options) {
            XCTAssertTrue(pill.waitForExistence(timeout: 3))
            pill.tap()
            // The keyboard rises; `urlBar.ready` ends inside this wait. No query meanwhile.
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "keyboard up")], timeout: Self.keyboardWait)
            XCTAssertTrue(field.hasKeyboardFocus, "the tap did not focus the field")
            field.typeText(server.address(toB ? "/b" : "/a") + "\n")
            XCTAssertTrue(app.webViews.staticTexts[toB ? "Page B" : "Page A"].waitForExistence(timeout: 10))
            toB.toggle()
        }
    }

    /// One keystroke until its history rows are on screen (`search.suggestions`). With "Plain Tes"
    /// typed, each iteration types the next letter and stops measuring before deleting it. Before
    /// each measured keystroke, outside the measured span, the field is found again, and the search
    /// reopened and the text retyped when it went away.
    func testKeystrokeToSuggestions() throws {
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = launchOnPage(server, "/a", heading: "Page A")
        let field = app.textFields["searchField"]
        app.buttons["addressPill"].tap()
        XCTAssertTrue(field.waitFor(timeout: 3))
        field.typeText(server.address("/b") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 10))
        // History is written in batches (FixedChoices.historyFlushInterval, 2 s).
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "history written")], timeout: 2.5)
        let metric = XCTOSSignpostMetric(
            subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.suggestionsShown)
        )
        let options = self.options
        options.invocationOptions = [.manuallyStart, .manuallyStop]
        measure(metrics: [metric], options: options) {
            guard let field = readyKeystrokeQuery(app) else {
                XCTFail("the search field or its history suggestion did not come back")
                startMeasuring()
                stopMeasuring()
                return
            }
            startMeasuring()
            field.typeText("t")
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "suggestions shown")], timeout: Self.suggestionsWait)
            stopMeasuring()
            field.typeText(XCUIKeyboardKey.delete.rawValue)
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "suggestions shown")], timeout: Self.suggestionsWait)
        }
    }

    /// It finds the visited pages ("Plain Test A", "Plain Test B").
    private static let keystrokeQuery = "Plain Tes"

    /// Focused, with `keystrokeQuery` in it and page A's history row on screen, found afresh and
    /// repaired when the field, its focus or its text is gone. Nil when that fails.
    private func readyKeystrokeQuery(_ app: XCUIApplication) -> XCUIElement? {
        let field = app.textFields["searchField"]
        if !field.exists {
            let pill = app.buttons["addressPill"]
            guard pill.waitForExistence(timeout: 3) else { return nil }
            pill.tap()
            guard field.waitForExistence(timeout: 3) else { return nil }
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "keyboard up")], timeout: Self.keyboardWait)
        } else if !field.hasKeyboardFocus {
            field.tap()
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "keyboard up")], timeout: Self.keyboardWait)
        }
        if field.value as? String != Self.keystrokeQuery {
            let clear = field.buttons["Clear text"]
            if clear.exists { clear.tap() }
            field.typeText(Self.keystrokeQuery)
        }
        guard app.buttons["Plain Test A"].waitForExistence(timeout: 5) else { return nil }
        return field
    }

    /// As the pages measure it (TestServer `/paint-start`, `/paint-target`): the start page notes
    /// the finger lifting, the target reports its Paint Timing entry.
    func testLinkTapToFirstPaint() throws {
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = launchOnPage(server, "/paint-start", heading: "Paint Start")
        let metric = PageReportedMetric(identifier: "dev.plain.linkPaint", displayName: "Link tap to first paint")
        var previous = ""
        measure(metrics: [metric], options: options) {
            let link = app.webViews.links["Open Paint Target"]
            XCTAssertTrue(link.waitForExistence(timeout: 5))
            link.tap()
            // "Paint <ms> <how> <tap>": the tap's time makes each report new, so a page kept from
            // the iteration before can't answer for this one.
            // Only Paint Timing's own entry counts ("fcp"); the page's animation-frame stand-in
            // ("raf") measures something else, and leaves the iteration without a value.
            let painted = NSPredicate(format: "label MATCHES %@ AND label != %@", "Paint [0-9.]+ [a-z]+ [0-9]+", previous)
            let report = app.webViews.staticTexts.matching(painted).firstMatch
            XCTAssertTrue(report.waitForExistence(timeout: 10), "the target page reported no paint")
            previous = report.label
            let words = previous.split(separator: " ")
            XCTAssertEqual(words.count == 4 ? words[2] : "", "fcp", "no first contentful paint entry: \(previous)")
            metric.record(words.count == 4 && words[2] == "fcp" ? Double(words[1]) : nil)
            let back = app.webViews.links["Back to Paint Start"]
            XCTAssertTrue(back.waitForExistence(timeout: 5))
            back.tap()
            XCTAssertTrue(app.webViews.staticTexts["Paint Start"].waitForExistence(timeout: 10))
        }
    }

    /// Until the page is visibly at rest (`gallery.openTab`). Alternates between the two tabs.
    func testGalleryTabOpen() throws {
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = try launchWithTwoTabs(server)
        let metric = XCTOSSignpostMetric(
            subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.galleryOpenTab)
        )
        // The dead time before the card moves, inside it (reported, not budgeted).
        let firstFrame = XCTOSSignpostMetric(
            subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.galleryOpenTabFirstFrame)
        )
        let gallery = app.scrollViews["tabGallery"]
        var target = (card: "Plain Test A", heading: "Page A")
        let phoneBar = app.hasPhoneBar()
        measure(metrics: [metric, firstFrame], options: options) {
            app.openSwitcherDirectly(phoneBar: phoneBar)
            // The cards move until the zoom settles: a tap before then can land on the wrong one.
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "gallery settles")], timeout: Self.galleryZoomWait)
            XCTAssertTrue(app.buttons["galleryDone"].waitForExistence(timeout: 3), "the gallery did not open")
            let card = gallery.descendants(matching: .any).matching(identifier: "tabCard")
                .matching(NSPredicate(format: "label BEGINSWITH %@", target.card)).firstMatch
            XCTAssertTrue(card.waitForExistence(timeout: 3))
            // The cascade (compact width, TabGalleryMetrics) stacks the other cards over and under
            // the current tab's, so the other card's middle is covered until it is scrolled into
            // focus. A grid shows every card whole.
            let frame = Self.restingFrame(of: card)
            let current = gallery.descendants(matching: .any).matching(identifier: "tabCard")
                .matching(NSPredicate(format: "NOT (label BEGINSWITH %@)", target.card)).firstMatch.frame
            if frame.intersects(current) {
                if frame.midX < current.midX { gallery.swipeRight() } else { gallery.swipeLeft() }
                // A tap while the scroll still decelerates only stops it.
                _ = XCTWaiter.wait(for: [XCTestExpectation(description: "scroll settles")], timeout: Self.galleryZoomWait)
                _ = Self.restingFrame(of: card)
            }
            card.tap()
            // The card zooms into its page; `gallery.openTab` ends inside this wait.
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "page settles")], timeout: Self.galleryZoomWait)
            XCTAssertTrue(app.webViews.staticTexts[target.heading].waitForExistence(timeout: 3), "the card did not open its tab")
            target = target.card == "Plain Test A" ? ("Plain Long Read", "Long Read") : ("Plain Test A", "Page A")
        }
    }

    /// Until the keyboard rests under the new tab's search field (`tab.newReady`). Each iteration
    /// then loads a page in it, so the next New Tab opens a tab rather than refocusing an empty
    /// one.
    func testNewTabToSearchField() throws {
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = launchOnPage(server, "/a", heading: "Page A")
        let field = app.textFields["searchField"]
        let metric = XCTOSSignpostMetric(
            subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.newTabReady)
        )
        // Its part before the keyboard starts rising, for the breakdown (not budgeted).
        let start = XCTOSSignpostMetric(
            subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.newTabKeyboardStart)
        )
        measure(metrics: [metric, start], options: options) {
            openNewTab(app)
            // The keyboard rises; `tab.newReady` ends inside this wait. No query meanwhile.
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "keyboard up")], timeout: Self.keyboardWait)
            XCTAssertTrue(field.hasKeyboardFocus, "the new tab's field is not focused")
            field.typeText(server.address("/c") + "\n")
            XCTAssertTrue(app.webViews.staticTexts["Page C"].firstMatch.waitForExistence(timeout: 20), "page C did not show")
        }
    }

    /// XCTMemoryMetric's absolute physical footprint at the end of each block, after the gallery
    /// showed all ten cards. The pages' own memory is in WebKit's processes, not counted here.
    func testMemoryWithTenTabs() throws {
        try measureMemoryWithTenTabs()
    }

    private func measureMemoryWithTenTabs(extraArguments: [String] = []) throws {
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let pages = [("/a", "Page A"), ("/b", "Page B"), ("/c", "Page C"), ("/long", "Long Read"), ("/article", "The Quiet Page"),
                     ("/footer", "Footer Page"), ("/light-site", "Light Only"), ("/dark-site", "Own Dark Design"),
                     ("/count", "Load 1"), ("/paint-start", "Paint Start")]
        let app = launchOnPage(server, pages[0].0, heading: pages[0].1, extraArguments: extraArguments)
        let field = app.textFields["searchField"]
        let focused = NSPredicate(format: "hasKeyboardFocus == true")
        for (path, heading) in pages.dropFirst() {
            openNewTab(app)
            let typing = XCTNSPredicateExpectation(predicate: focused, object: field)
            XCTAssertEqual(fastWait(for: [typing], timeout: 5), .completed, "the new tab's field is not focused")
            field.typeText(server.address(path) + "\n")
            XCTAssertTrue(app.webViews.staticTexts[heading].firstMatch.waitFor(timeout: 10), "page \"\(heading)\" did not show")
        }
        let done = app.buttons["galleryDone"]
        let gallery = app.scrollViews["tabGallery"]
        let phoneBar = app.hasPhoneBar()
        measure(metrics: [XCTMemoryMetric(application: app)], options: options) {
            app.openSwitcherDirectly(phoneBar: phoneBar)
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "gallery settles")], timeout: Self.galleryZoomWait)
            XCTAssertTrue(done.waitForExistence(timeout: 3), "the gallery did not open")
            done.tap()
            XCTAssertTrue(gallery.waitForNonExistence(timeout: 3))
        }
    }

    /// A large light-only page (TestServer `/big`) darkened by dark pages.
    func testHeavyPageScrollHitches() throws {
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = launchOnPage(server, "/a", heading: "Page A")
        setAppearanceDark(app)
        let field = app.textFields["searchField"]
        app.buttons["addressPill"].tap()
        XCTAssertTrue(field.waitFor(timeout: 3))
        field.typeText(server.address("/big") + "\n")
        let webView = app.webViews.firstMatch
        XCTAssertTrue(webView.staticTexts["Big Page"].waitFor(timeout: 20), "the big page did not load")
        // Dark pages finish judging the page after load.
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "page darkened")], timeout: 2)

        let options = self.options
        options.invocationOptions = [.manuallyStop]
        let metrics: [any XCTMetric] = [XCTHitchMetric(application: app), XCTOSSignpostMetric.scrollingAndDecelerationMetric]
        measure(metrics: metrics, options: options) {
            webView.swipeUp(velocity: .fast)
            stopMeasuring()
            webView.swipeDown(velocity: .fast)
        }
    }

    /// A slow drag that collapses the bar 1:1 and lets go (its snap), a flick whose coast hides it,
    /// and a flick back up that brings it out: hitches over those motions, and the
    /// `toolbar.collapse` intervals.
    func testBarCollapseHitches() throws {
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = launchOnPage(server, "/long", heading: "Long Read")
        let webView = app.webViews.firstMatch
        let start = webView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
        let end = webView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))

        let options = self.options
        options.invocationOptions = [.manuallyStop]
        let metrics: [any XCTMetric] = [
            XCTHitchMetric(application: app),
            XCTOSSignpostMetric(subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.toolbarCollapse)),
        ]
        let pill = app.descendants(matching: .any)["addressPill"].firstMatch
        measure(metrics: metrics, options: options) {
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
            webView.swipeUp(velocity: .fast)
            webView.swipeDown(velocity: .fast)
            // Nothing to wait for here that would not load the app while it moves.
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "the bar comes back")], timeout: Self.barRevealWait)
            stopMeasuring()
            for _ in 0..<4 { webView.swipeDown(velocity: .fast) }
            _ = Self.restingFrame(of: pill)
        }
    }

    /// The page's coast and the 0.25 s snap, on a loaded Mac.
    private static let barRevealWait: TimeInterval = 1.5

    /// Cycled by `ensureOpenTabs`, so each measured close has distinct headings and never empties
    /// the tab list.
    private static let closeTestPages: [(path: String, heading: String)] = [
        ("/b", "Page B"), ("/c", "Page C"), ("/article", "The Quiet Page"), ("/footer", "Footer Page"),
    ]

    /// Outside any measured window. Returns the headings of the pages opened, in order.
    @discardableResult
    private func ensureOpenTabs(
        _ target: Int, in app: XCUIApplication, server: TestServer, openTabs: inout Int, pageIndex: inout Int
    ) -> [String] {
        // Tabs, or More on the phone bar (its hold is the tabs menu there).
        let tabs = app.hasPhoneBar() ? app.buttons["more"].firstMatch : app.tabsButton
        let field = app.textFields["searchField"]
        let focused = NSPredicate(format: "hasKeyboardFocus == true")
        var opened: [String] = []
        while openTabs < target {
            let page = Self.closeTestPages[pageIndex % Self.closeTestPages.count]
            pageIndex += 1
            guard tabs.waitForExistence(timeout: 3) else {
                XCTFail("ensureOpenTabs: the tabs button did not appear")
                break
            }
            tabs.press(forDuration: 1)
            let newTab = app.buttons["menu.newTab"]
            guard newTab.waitForExistence(timeout: 3) else {
                XCTFail("ensureOpenTabs: New Tab did not appear in the tabs menu")
                break
            }
            newTab.tap()
            guard field.waitForExistence(timeout: 3) else {
                XCTFail("ensureOpenTabs: the search field did not appear for the new tab")
                break
            }
            let typing = XCTNSPredicateExpectation(predicate: focused, object: field)
            guard fastWait(for: [typing], timeout: 5) == .completed else {
                XCTFail("ensureOpenTabs: the new tab's field is not focused")
                break
            }
            field.typeText(server.address(page.path) + "\n")
            guard app.webViews.staticTexts[page.heading].firstMatch.waitForExistence(timeout: 10) else {
                XCTFail("ensureOpenTabs: page \"\(page.heading)\" did not show")
                break
            }
            openTabs += 1
            opened.append(page.heading)
        }
        return opened
    }

    /// From the tabs menu, and from the tab strip on a wide window (`tab.closeMotion`), with
    /// hitches over those motions. Only the motion is inside the measured window.
    func testTabCloseHitches() throws {
        // 5 iterations run about 150 s on a simulator, over test.sh's 120 s default allowance.
        executionTimeAllowance = 300
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = try launchWithTwoTabs(server)
        let metrics: [any XCTMetric] = [
            XCTHitchMetric(application: app),
            XCTOSSignpostMetric(
                subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.tabCloseMotion)
            ),
        ]
        let options = self.options
        options.invocationOptions = [.manuallyStart, .manuallyStop]
        // Tabs, or More on the phone bar (its hold is the tabs menu there).
        let tabs = app.hasPhoneBar() ? app.buttons["more"].firstMatch : app.tabsButton
        let strip = app.otherElements["tabStrip"]
        // Wide windows only (iPad, the Duo's inner screen), with two page tabs open.
        let hasStrip = strip.exists
        var openHeadings = ["Page A", "Long Read"]
        var pageIndex = 0
        measure(metrics: metrics, options: options) {
            var openCount = openHeadings.count
            openHeadings += ensureOpenTabs(3, in: app, server: server, openTabs: &openCount, pageIndex: &pageIndex)
            guard openHeadings.count >= 3 else {
                XCTFail("testTabCloseHitches: setup did not reach 3 tabs (have \(openHeadings.count))")
                startMeasuring()
                stopMeasuring()
                return
            }
            guard tabs.waitForExistence(timeout: 3) else {
                XCTFail("testTabCloseHitches: the tabs button did not stay on screen")
                startMeasuring()
                stopMeasuring()
                return
            }
            tabs.press(forDuration: 1)
            let closeMenuItem = app.buttons["menu.closeTab"]
            guard closeMenuItem.waitForExistence(timeout: 3) else {
                XCTFail("testTabCloseHitches: Close Tab did not appear in the tabs menu")
                startMeasuring()
                stopMeasuring()
                return
            }
            let menuClosedHeading = openHeadings[openHeadings.count - 1]
            let stripClosedHeading = openHeadings[openHeadings.count - 2]
            var tappedStripClose = false

            startMeasuring()
            closeMenuItem.tap()
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "page close settles")], timeout: Self.closeMotionWait)
            if hasStrip {
                let stripClose = strip.descendants(matching: .any).matching(identifier: "stripTab").buttons["Close Tab"].firstMatch
                if stripClose.waitForExistence(timeout: 3) {
                    stripClose.tap()
                    tappedStripClose = true
                    _ = XCTWaiter.wait(for: [XCTestExpectation(description: "strip close settles")], timeout: Self.closeMotionWait)
                }
            }
            stopMeasuring()

            if app.webViews.staticTexts[menuClosedHeading].firstMatch.waitForNonExistence(timeout: 3) {
                openHeadings.removeLast()
            } else {
                XCTFail("testTabCloseHitches: menu.closeTab did not close page \"\(menuClosedHeading)\"")
            }
            if hasStrip {
                if !tappedStripClose {
                    XCTFail("testTabCloseHitches: Close Tab did not appear on the strip tab")
                } else if app.webViews.staticTexts[stripClosedHeading].firstMatch.waitForNonExistence(timeout: 3) {
                    if openHeadings.last == stripClosedHeading { openHeadings.removeLast() }
                } else {
                    XCTFail("testTabCloseHitches: strip Close Tab did not close page \"\(stripClosedHeading)\"")
                }
            }
        }
    }

    /// From the card's close button (`gallery.cardClose`: card flight and reflow), with hitches
    /// over that motion. Only the motion is inside the measured window.
    func testGalleryCardCloseHitches() throws {
        // 5 iterations run about 150 s on a simulator, over test.sh's 120 s default allowance.
        executionTimeAllowance = 300
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = try launchWithTwoTabs(server)
        let metrics: [any XCTMetric] = [
            XCTHitchMetric(application: app),
            XCTOSSignpostMetric(
                subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.galleryCardClose)
            ),
        ]
        let options = self.options
        options.invocationOptions = [.manuallyStart, .manuallyStop]
        // More stands on the phone bar where Tabs would.
        let phoneBar = app.hasPhoneBar()
        let tabs = phoneBar ? app.buttons["more"].firstMatch : app.tabsButton
        let gallery = app.scrollViews["tabGallery"]
        let done = app.buttons["galleryDone"]
        let cards = gallery.descendants(matching: .any).matching(identifier: "tabCard")
        let closeButtons = app.buttons.matching(identifier: "closeTab")
        var openTabs = 2
        var pageIndex = 0
        measure(metrics: metrics, options: options) {
            ensureOpenTabs(3, in: app, server: server, openTabs: &openTabs, pageIndex: &pageIndex)
            guard openTabs >= 3 else {
                XCTFail("testGalleryCardCloseHitches: setup did not reach 3 tabs (have \(openTabs))")
                startMeasuring()
                stopMeasuring()
                return
            }
            guard tabs.waitForExistence(timeout: 3) else {
                XCTFail("testGalleryCardCloseHitches: the tabs button did not stay on screen")
                startMeasuring()
                stopMeasuring()
                return
            }
            app.openSwitcherDirectly(phoneBar: phoneBar)
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "gallery settles")], timeout: Self.galleryZoomWait)
            guard done.waitForExistence(timeout: 3) else {
                XCTFail("testGalleryCardCloseHitches: the gallery did not open")
                startMeasuring()
                stopMeasuring()
                return
            }
            var closeCard: XCUIElement?
            _ = waitUntil(timeout: 3) {
                closeCard = closeButtons.allElementsBoundByIndex.first(where: { $0.isHittable })
                return closeCard != nil
            }
            guard let closeCard else {
                XCTFail("testGalleryCardCloseHitches: no hittable closeTab button appeared in the gallery")
                startMeasuring()
                stopMeasuring()
                if done.exists {
                    done.tap()
                    _ = gallery.waitForNonExistence(timeout: 3)
                }
                return
            }
            let cardCountBefore = cards.count

            startMeasuring()
            closeCard.tap()
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "card close settles")], timeout: Self.closeMotionWait)
            stopMeasuring()

            if waitUntil(timeout: 3, { cards.count < cardCountBefore }) {
                openTabs -= 1
            } else {
                XCTFail(
                    "testGalleryCardCloseHitches: closeTab tap did not decrease the card count (still \(cards.count) of \(cardCountBefore))"
                )
                openTabs = cards.count
            }
            XCTAssertTrue(done.waitForExistence(timeout: 3), "testGalleryCardCloseHitches: the gallery's Done button did not appear")
            if done.exists {
                done.tap()
                XCTAssertTrue(gallery.waitForNonExistence(timeout: 3), "testGalleryCardCloseHitches: the gallery did not close")
            }
        }
    }

    /// Once it stops moving: a zoom or scroll can outlast a fixed wait on a loaded machine. Up to 3
    /// s.
    private static func restingFrame(of element: XCUIElement) -> CGRect {
        var frame = element.frame
        for _ in 0..<20 {
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "at rest")], timeout: 0.15)
            let next = element.frame
            if next == frame { break }
            frame = next
        }
        return frame
    }

    /// The bar's "+" where it has one (the Duo), else the tabs menu's first item. `tab.newReady`
    /// starts in `openNewTab` either way, so the numbers compare across layouts.
    private func openNewTab(_ app: XCUIApplication) {
        XCTAssertTrue(app.buttons["more"].firstMatch.waitForExistence(timeout: 3))
        // The "+" can be in the tree but not hittable yet (fading back in as the search sheet
        // leaves). Wait for it rather than fall to the tabs menu, whose long press lands on the
        // same moving bar.
        let plus = app.buttons["newTab"].firstMatch
        if plus.exists {
            let hittable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isHittable == true"), object: plus)
            _ = XCTWaiter().wait(for: [hittable], timeout: 3)
        }
        if app.barHasNewTab { return plus.tap() }
        app.openTabsMenu()
        let item = app.buttons["menu.newTab"]
        guard item.waitForExistence(timeout: 3) else {
            return XCTFail("the tabs menu did not open (the bar's +: exists \(plus.exists), hittable \(plus.exists && plus.isHittable))")
        }
        item.tap()
    }

    private func setAppearanceDark(_ app: XCUIApplication) {
        let more = app.buttons["more"]
        XCTAssertTrue(more.waitFor(timeout: 3))
        more.tap()
        let settings = app.buttons["menu.settings"]
        XCTAssertTrue(settings.waitFor(timeout: 3))
        settings.tap()
        let row = app.buttons["settings.appearance"]
        XCTAssertTrue(row.waitFor(timeout: 3), "Appearance is in Settings")
        // The row waits for the saved settings.
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"), object: row)
        XCTAssertEqual(fastWait(for: [enabled], timeout: 10), .completed)
        row.tap()
        let dark = app.buttons["Dark"]
        XCTAssertTrue(dark.waitFor(timeout: 2))
        dark.tap()
        // No page appearance is chosen at first; the darkened page metric needs Dark.
        let pages = app.buttons["settings.pageAppearance"]
        XCTAssertTrue(pages.waitFor(timeout: 2))
        pages.tap()
        let darkPages = app.buttons["Dark"]
        XCTAssertTrue(darkPages.waitFor(timeout: 2))
        darkPages.tap()
        app.buttons["Done"].tap()
        XCTAssertTrue(more.waitFor(timeout: 3))
    }

    /// With Apple's on-device model, from the tap to the first words on screen
    /// (`summary.firstWords`). Skips where the model can't run: on a simulator it runs only when
    /// the Mac has Apple Intelligence on, and the Mac's model is not the phone's. Not in
    /// Perf.xctestplan and without a budget: run it by name
    /// (`-only-testing:PlainUITests/PerfTests/testSummaryStart`).
    func testSummaryStart() throws {
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.introSeen()
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.typeText(server.address("/article") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["The Quiet Page"].waitFor(timeout: 10))
        Thread.sleep(forTimeInterval: 1)
        let more = app.buttons["more"]
        more.tap()
        guard app.buttons["menu.summarize"].waitFor(timeout: 3) else {
            app.tapOutsideOverlay()
            throw XCTSkip("Apple Intelligence isn't available here")
        }
        closePageMenu(app)
        // One summary first, unmeasured: the item can show while the model still can't write
        // (downloading, busy or refusing), and that is not a perf regression. It also loads the
        // model, so every measured run starts warm.
        more.tap()
        let probe = app.buttons["menu.summarize"]
        guard probe.waitFor(timeout: 3) else {
            // The item follows the model's answer, which can change between two menus (loading or
            // busy): not a regression.
            XCTAssertTrue(app.buttons["menu.settings"].exists, "More did not open the page menu again")
            XCTAssertTrue(app.webViews.staticTexts["The Quiet Page"].exists, "the menu's close left the article")
            app.tapOutsideOverlay()
            throw XCTSkip("the on-device model went away between two menus")
        }
        probe.tap()
        let text = app.otherElements["summaryText"].firstMatch
        let failure = app.descendants(matching: .any)["summaryFailure"].firstMatch
        var gotWords = false
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            if text.exists { gotWords = true; break }
            if failure.exists { break }
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "summary answers")], timeout: 0.5)
        }
        if app.buttons["Done"].exists { app.buttons["Done"].tap() }
        Thread.sleep(forTimeInterval: 0.8)
        guard gotWords else { throw XCTSkip("the on-device model wrote no summary here") }
        let metric = XCTOSSignpostMetric(
            subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.summaryFirstWords)
        )
        let options = self.options
        options.invocationOptions = [.manuallyStop]
        measure(metrics: [metric], options: options) {
            more.tap()
            let summarize = app.buttons["menu.summarize"]
            XCTAssertTrue(summarize.waitForExistence(timeout: 3))
            summarize.tap()
            XCTAssertTrue(app.otherElements["summaryText"].firstMatch.waitForExistence(timeout: 60))
            stopMeasuring()
            app.buttons["Done"].tap()
            Thread.sleep(forTimeInterval: 0.8)
        }
    }

    /// With a tap where this screen's bar and menu put nothing, then waits until the menu is gone,
    /// so the next tap on More opens it again.
    private func closePageMenu(_ app: XCUIApplication) {
        app.tapOutsideOverlay()
        XCTAssertTrue(app.buttons["menu.settings"].waitForNonExistence(timeout: 3), "a tap outside closes the page menu")
        Thread.sleep(forTimeInterval: 0.3)
    }

    /// The signed-out sheet dragged down and back with the email keyboard up. Device only
    /// (XCTHitchMetric reports nothing on a simulator); on a simulator `SheetDragTests` guards the
    /// cause: no relayout and no body of the page while the sheet moves.
    func testSignInSheetDragHitches() throws {
        let app = XCUIApplication.introSeen()
        app.launch()
        let field = app.textFields["searchField"]
        if field.waitFor(timeout: 8), field.hasKeyboardFocus { app.closeSearchSheet() }
        let messages = app.buttons["bar.messages"].firstMatch
        guard messages.waitFor(timeout: 10) else { throw SetupFailed() }
        messages.tap()
        let email = app.descendants(matching: .any)["passportContinueWithEmail"].firstMatch
        guard email.waitFor(timeout: 10) else { throw SetupFailed() }
        email.tap()
        let keyboard = app.keyboards.firstMatch
        guard keyboard.waitFor(timeout: 10), keyboard.waitForStableFrame(timeout: 5) else { throw SetupFailed() }
        let done = app.buttons["Done"].firstMatch
        let window = app.windows.firstMatch.frame
        let start = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: window.midX, dy: done.exists ? done.frame.midY : window.minY + 80))
        let emailField = app.textFields["passportEmailField"].firstMatch
        let options = self.options
        options.invocationOptions = [.manuallyStart, .manuallyStop]
        measure(metrics: [XCTHitchMetric(application: app)], options: options) {
            // A drag that springs back can end the editing: the keyboard is raised again outside
            // the measured span.
            if !keyboard.exists {
                emailField.tap()
                XCTAssertTrue(keyboard.waitFor(timeout: 10) && keyboard.waitForStableFrame(timeout: 5), "the keyboard is up")
            }
            startMeasuring()
            // Held still before the finger lifts: the sheet springs back, it never closes.
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 220)),
                        withVelocity: XCUIGestureVelocity(300), thenHoldForDuration: 0.1)
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -120)),
                        withVelocity: XCUIGestureVelocity(300), thenHoldForDuration: 0.1)
            // The app is not queried meanwhile.
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "sheet settles")], timeout: 1)
            stopMeasuring()
        }
    }

    /// Needs the network: it loads a Wikipedia article.
    func testPageScrollHitches() {
        let app = XCUIApplication.introSeen()
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.typeText("en.wikipedia.org/wiki/Web_browser\n")

        let webView = app.webViews.firstMatch
        XCTAssertTrue(webView.waitFor(timeout: 10))
        // Wait for real content, not just the view.
        XCTAssertTrue(webView.staticTexts["Web browser"].firstMatch.waitFor(timeout: 20),
                      "page did not load; the hitch test needs the network")

        let options = self.options
        options.invocationOptions = [.manuallyStop]
        // XCTHitchMetric gives the hitch time ratio (ms/s) the budget is set in;
        // scrollingAndDecelerationMetric adds the scroll's duration and, on a device, its frame
        // stats.
        let metrics: [any XCTMetric] = [XCTHitchMetric(application: app), XCTOSSignpostMetric.scrollingAndDecelerationMetric]
        measure(metrics: metrics, options: options) {
            webView.swipeUp(velocity: .fast)
            stopMeasuring()
            webView.swipeDown(velocity: .fast)
        }
    }

    /// The worst case: 3,000 made-up messages of every kind, all read, while someone writes every
    /// 1.5 s, so each new message slides the whole window under the scroll. Flicks stay in the
    /// middle of the history: at the newest message the earlier pages would go. Hitches, and the
    /// rows shown (`messages.apply`).
    func testLongChatScrollHitches() {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "scrollDeep", "-PlainMessagesOpen", "conversation:0"]
        app.launch()
        let history = app.descendants(matching: .any).matching(identifier: "chat.messages").firstMatch
        XCTAssertTrue(history.waitFor(timeout: 30), "the long group opens")
        // Off the newest message first: the pages stay while the person reads up.
        history.swipeDown(velocity: .fast)

        let options = self.options
        options.invocationOptions = [.manuallyStop]
        let metrics: [any XCTMetric] = [
            XCTHitchMetric(application: app), XCTOSSignpostMetric.scrollingAndDecelerationMetric,
            XCTOSSignpostMetric(subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.messagesApply)),
        ]
        measure(metrics: metrics, options: options) {
            // Three flicks up the history and one back: about 3 s, two messages coming in.
            for _ in 0..<3 { history.swipeDown(velocity: .fast) }
            history.swipeUp(velocity: .fast)
            stopMeasuring()
        }
    }
}

/// A number the page measured on its own clock, handed to XCTest as one measurement per iteration.
/// XCTest asks for every iteration's measurements only after the last one, so each value is kept
/// with its time and reported for the iteration whose span holds it.
final class PageReportedMetric: NSObject, XCTMetric, @unchecked Sendable {
    /// Shared by every copy XCTest makes.
    private final class Box: @unchecked Sendable {
        let lock = NSLock()
        var values: [(at: Date, ticks: UInt64, value: Double)] = []
    }

    private struct NoValue: Error {}

    let identifier: String
    let displayName: String
    private let box: Box

    init(identifier: String, displayName: String) {
        self.identifier = identifier
        self.displayName = displayName
        box = Box()
    }

    private init(identifier: String, displayName: String, box: Box) {
        self.identifier = identifier
        self.displayName = displayName
        self.box = box
    }

    /// The running iteration's value, in ms; nil when the page reported none (the iteration then
    /// has no measurement, which fails it).
    func record(_ value: Double?) {
        guard let value else { return }
        box.lock.withLock { box.values.append((Date(), mach_absolute_time(), value)) }
    }

    func copy(with zone: NSZone? = nil) -> Any {
        PageReportedMetric(identifier: identifier, displayName: displayName, box: box)
    }

    func reportMeasurements(
        from startTime: XCTPerformanceMeasurementTimestamp, to endTime: XCTPerformanceMeasurementTimestamp
    ) throws -> [XCTPerformanceMeasurement] {
        // The span in the runner's own clock (mach ticks) first; the dates as a second way, for
        // a timestamp whose ticks read 0.
        let ticks = startTime.absoluteTime...max(startTime.absoluteTime, endTime.absoluteTime)
        let dates = startTime.date...max(startTime.date, endTime.date)
        let value = box.lock.withLock {
            (startTime.absoluteTime > 0 ? box.values.last { ticks.contains($0.ticks) } : nil)
                ?? box.values.last { dates.contains($0.at) }
        }?.value
        guard let value else { throw NoValue() }
        return [XCTPerformanceMeasurement(identifier: identifier, displayName: displayName, doubleValue: value, unitSymbol: "ms")]
    }
}
