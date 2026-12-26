import XCTest

/// The page's start where there are no window controls to clear (docs/decisions.md, "iPad: the
/// Duo's inner screen", `WindowControls`): an iPad window's controls move the page down in the
/// phone's layout, but a window that fills its screen never moves it. On the Duo's outer screen and
/// an iPhone on its side the plain safe area's top is 0 while the corner-adaptive one reaches about
/// 17 pt down, so a page there must still start at row 0.
@MainActor
final class WindowControlsTests: XCTestCase {
    private var server: TestServer!

    /// `/long`'s heading, from the window's top, where the page starts at row 0: 47 pt (origin/dev,
    /// captured 2026-11-28); 64 pt with the corner-adaptive top added by mistake.
    private static let headingTopLimit: CGFloat = 56

    private func openLongRead() throws -> XCUIApplication {
        continueAfterFailure = false
        server = try startTestServer()
        let app = XCUIApplication.introSeen()
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 10))
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 15))
        return app
    }

    private func headingTop(_ app: XCUIApplication) -> CGFloat {
        app.webViews.staticTexts["Long Read"].waitForStableFrame()
        return app.webViews.staticTexts["Long Read"].frame.minY - app.windows.firstMatch.frame.minY
    }

    /// The Duo's outer screen (466 x 678 pt).
    func testDuoOuterPageStartsAtTheTop() throws {
        // Only the Duo has two screens: other phones skip before the launch.
        try XCTSkipUnless(XCUIScreen.screens.count > 1, "the Duo's outer screen only")
        let app = try openLongRead()
        let window = app.windows.firstMatch.frame
        try XCTSkipUnless(window.width < 500 && window.height < 700, "the Duo's outer screen only (window \(window.size))")
        let top = headingTop(app)
        XCTAssertLessThan(top, Self.headingTopLimit, "the page's first heading starts \(top) pt down; at row 0 it starts at 47 pt")
    }

    /// An iPhone on its side: no status bar, the Dynamic Island in a side corner.
    func testPhoneLandscapePageStartsAtTheTop() throws {
        // The Duo (two screens) has no tall iPhone window: skipped before the launch.
        try XCTSkipIf(XCUIScreen.screens.count > 1, "iPhones only")
        let app = try openLongRead()
        let window = app.windows.firstMatch.frame
        try XCTSkipUnless(window.width < 500 && window.height > 700, "iPhones only (window \(window.size))")
        XCUIDevice.shared.orientation = .landscapeLeft
        addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
        let top = headingTop(app)
        XCTAssertLessThan(top, Self.headingTopLimit, "the page's first heading starts \(top) pt down in landscape; at row 0 it starts at 47 pt")
    }
}

/// An iPad window made narrow and wide again (card-side-close, 2026-12-21): Plain froze in a narrow
/// one, and again at the next launch, its page's top moving down past the window controls and back
/// without end. At every size the app answers at once; in the phone's layout the page starts under
/// the controls. No check depends on an exact size: the system picks it. The device matrix's window
/// rows (`docs/device-matrix.md`) run the same check at their own sizes, in each writing direction.
@MainActor
final class IPadWindowSizeTests: XCTestCase {
    private var server: TestServer!
    private static let rightToLeft = ["-AppleTextDirection", "YES", "-NSForceRightToLeftWritingDirection", "YES"]

    private func launch(_ extra: [String] = []) throws -> XCUIApplication {
        try skipUnlessIPad()
        continueAfterFailure = false
        if server == nil { server = try startTestServer() }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore"] + extra
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        return app
    }

    /// The app is idle again (a tap waits for that) and the page is clear of the controls.
    private func assertItSettles(_ app: XCUIApplication, _ what: String) {
        let start = Date()
        app.webViews.staticTexts["Long Read"].tap()
        let took = Date().timeIntervalSince(start)
        attachShowingScreen("window-\(what)")
        let window = app.windowFrame, top = app.webViews.staticTexts["Long Read"].frame.minY - window.minY
        print("WINDOWSIZE \(what): \(window) topBar=\(app.chromeOnTop) heading=\(top) idle after \(took) s")
        XCTAssertLessThan(took, 15, "\(what): the app settles")
        // The heading sits 27 pt into the page and the controls end 44 pt down; the page starts at
        // the system's own clearance, 53 pt.
        XCTAssertGreaterThanOrEqual(top, 80, "\(what): the page starts under the window controls")
        if app.chromeOnTop {
            assertTheTopBarIsWhole(app, what)
        } else {
            XCTAssertGreaterThan(app.buttons["addressPill"].firstMatch.frame.minY, window.midY, "\(what): the phone's bar")
        }
    }

    /// Every control of the top bar is there: inside the window, hittable, apart from each other
    /// and from the window controls.
    private func assertTheTopBarIsWhole(_ app: XCUIApplication, _ what: String) {
        let window = app.windowFrame
        // The window controls end 62 pt in from the left, the simulator's system being left to right
        // whatever the app's direction; a full-screen window has none.
        let floating = window.width < XCUIApplication(bundleIdentifier: "com.apple.springboard").frame.width - 1 || window.minY > 1
        var frames: [(String, CGRect)] = []
        for id in ["back", "addressPill", "bar.messages", "tabs", "newTab", "more"] {
            let control = app.buttons[id].firstMatch
            XCTAssertTrue(control.exists && control.isHittable, "\(what): \(id) is there")
            XCTAssertTrue(window.contains(control.frame), "\(what): \(id) is in the window: \(control.frame) in \(window)")
            frames.append((id, control.frame))
        }
        print("WINDOWSIZE \(what): bar \(frames.map { "\($0.0) \($0.1)" })")
        XCTAssertGreaterThan(frames[1].1.width, 120, "\(what): the address has room")
        for (index, one) in frames.enumerated() {
            if floating { XCTAssertGreaterThanOrEqual(one.1.minX - window.minX, 62, "\(what): \(one.0) is clear of the window controls") }
            for other in frames.dropFirst(index + 1) {
                XCTAssertFalse(one.1.insetBy(dx: 1, dy: 1).intersects(other.1), "\(what): \(one.0) is over \(other.0)")
            }
        }
    }

    func testNarrowWideAndNarrowAgain() throws {
        try XCTSkipIf(isMatrixWindowRow, "the row holds its window's size")
        let app = try launch()
        app.go(to: server.address("/long"), heading: "Long Read")
        addTeardownBlock { @MainActor in self.widenWindow(of: app) }
        widenWindow(of: app)
        assertItSettles(app, "start")
        narrowWindow(of: app)
        assertItSettles(app, "narrow")
        widenWindow(of: app)
        assertItSettles(app, "wide")
        narrowWindow(of: app)
        assertItSettles(app, "narrow-again")
        // Smaller both ways, by the grabber.
        app.dragWindowGrabber(to: CGSize(width: 440, height: 560), inset: 16)
        assertItSettles(app, "short")
    }

    /// The system's controls stay on its own side, the left here, whatever the app's direction.
    func testNarrowRightToLeft() throws {
        try XCTSkipIf(isMatrixWindowRow, "the row holds its window's size")
        let app = try launch(Self.rightToLeft)
        addTeardownBlock { @MainActor in self.widenWindow(of: app) }
        app.go(to: server.address("/long"), heading: "Long Read")
        narrowWindow(of: app)
        assertItSettles(app, "narrow-rtl")
    }

    /// At whatever size the window has: a matrix window row's, or the full screen.
    func testTheWindowAsItIs() throws { try settleAsItIs("ltr", []) }
    func testTheWindowAsItIsRightToLeft() throws { try settleAsItIs("rtl", Self.rightToLeft) }

    private func settleAsItIs(_ name: String, _ extra: [String]) throws {
        let app = try launch(extra)
        app.go(to: server.address("/long"), heading: "Long Read")
        assertItSettles(app, "as-is-\(name)")
    }

    /// A narrow window of an iPad on its side (narrow-ipad, 2026-12-25): More's menu rises whole, the
    /// bar keeps to the window's middle, and a swipe up on the address opens the switcher. UIKit
    /// reports the status bar there as a strip down the window's side (`UIView.occlusions`).
    func testTheMenuAndTheSwitcherWithTheIPadOnItsSide() throws {
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        let app = try launch()
        app.go(to: server.address("/long"), heading: "Long Read")
        if !isMatrixWindowRow {
            addTeardownBlock { @MainActor in
                // Upright first: the screen's size reads upright whichever way the iPad is held.
                XCUIDevice.shared.orientation = .portrait
                pause(2)
                self.widenWindow(of: app)
            }
            // Resized upright, near the screen's top, so the bar is still on screen once it is turned.
            XCUIDevice.shared.orientation = .portrait
            pause(2)
            widenWindow(of: app)
            keepCornerAboveTheKeyboard(of: app)
            narrowWindow(of: app)
        }
        XCUIDevice.shared.orientation = .landscapeLeft
        pause(2)
        try XCTSkipIf(app.chromeOnTop, "a window wide enough for the top bar: \(app.windowFrame)")
        let window = app.windowFrame, more = app.buttons["more"].firstMatch
        more.tap()
        let menu = app.otherElements["pageSheet"].firstMatch
        let rose = menu.waitFor(timeout: 5) && menu.waitForStableFrame()
        attachEveryScreen("narrow-side-menu")
        XCTAssertTrue(rose, "the page menu shows")
        print("WINDOWSIZE menu: \(menu.frame) in \(window)")
        XCTAssertTrue(window.insetBy(dx: -1, dy: -1).contains(menu.frame), "the menu is inside the window: \(menu.frame) in \(window)")
        XCTAssertGreaterThan(menu.frame.height, 300, "the menu has its content's height")
        XCTAssertTrue(app.buttons["menu.siteSettings"].firstMatch.isHittable, "its rows take a tap")
        app.tapInWindow(CGVector(dx: 0.5, dy: 0.1))
        XCTAssertTrue(menu.waitForAbsence(timeout: 4), "a tap outside closes the menu")

        let pill = app.buttons["addressPill"].firstMatch, back = app.buttons["back"].firstMatch
        XCTAssertTrue(pill.waitForStableFrame(), "the bar settled")
        print("WINDOWSIZE bar: \(back.frame) \(pill.frame) \(more.frame)")
        XCTAssertEqual(back.frame.minX - window.minX, window.maxX - more.frame.maxX, accuracy: 8, "the bar has the same room on both sides")
        // From the address's middle: iPadOS takes a drag that starts within about 28 pt of a
        // window's bottom edge to resize the window, and `swipeUp()` starts there.
        let start = pill.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
        start.press(forDuration: 0, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -100)), withVelocity: XCUIGestureVelocity(1000), thenHoldForDuration: 0)
        let opened = app.scrollViews["tabGallery"].waitFor(timeout: 5)
        pause(1)
        attachEveryScreen("narrow-side-switcher")
        XCTAssertTrue(opened, "a swipe up on the address opens the switcher")
        let card = app.scrollViews["tabGallery"].descendants(matching: .any).matching(identifier: "tabCard").firstMatch
        XCTAssertTrue(card.waitForStableFrame(), "the card settled")
        print("WINDOWSIZE card: \(card.frame) in \(window)")
        XCTAssertLessThan(card.frame.minY - window.minY, window.maxY - card.frame.maxY + 40, "the cards are not pushed down")
    }

    /// A wide window of an iPad on its side, either way up (wide-ipad, 2026-12-25): the bar fills the
    /// window's width with the address in its middle, and the strip's tabs start at its edge. The status
    /// bar's strip down the side (`UIView.occlusions`) took 32 pt from one end; turned over and back, a
    /// window's bar went under its controls.
    func testABarAcrossAWideWindowOnItsSide() throws {
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        try skipUnlessIPad()
        server = try startTestServer()
        let app = try launch(["-PlainOpen", ["/a", "/long"].map { "http://" + server.address($0) }.joined(separator: ",")])
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 15))
        for (name, orientation) in [("left", UIDeviceOrientation.landscapeLeft), ("right", .landscapeRight), ("left-again", .landscapeLeft)] {
            XCUIDevice.shared.orientation = orientation
            pause(2)
            try XCTSkipUnless(app.chromeOnTop, "a window too narrow for the top bar: \(app.windowFrame)")
            let window = app.windowFrame
            let back = app.buttons["back"].firstMatch, pill = app.buttons["addressPill"].firstMatch, more = app.buttons["more"].firstMatch
            XCTAssertTrue(pill.waitForStableFrame(), "the bar settled")
            let tab = app.descendants(matching: .any).matching(identifier: "stripTab").firstMatch
            print("WINDOWSIZE side \(name): \(window) back \(back.frame) address \(pill.frame) more \(more.frame) tab \(tab.frame)")
            attachShowingScreen("wide-side-\(name)")
            XCTAssertEqual(window.maxX - more.frame.maxX, 12, accuracy: 2, "\(name): the bar reaches the window's end")
            XCTAssertLessThan(tab.frame.minX - window.minX, 24, "\(name): the tabs start at the window's edge")
            // In a window short of its screen the bar starts after the window controls.
            guard window.size == springboardSize else {
                XCTAssertGreaterThanOrEqual(back.frame.minX - window.minX, 62, "\(name): the bar is clear of the window controls")
                continue
            }
            XCTAssertEqual(back.frame.minX - window.minX, 12, accuracy: 2, "\(name): the bar starts at the window's edge")
            XCTAssertEqual(pill.frame.midX, window.midX, accuracy: 2, "\(name): the address is in the middle")
        }
    }

    /// Made narrow with the iPad on its side (wide-ipad, 2026-12-25): the page changes from desktop to
    /// mobile with a reload, which left it 42 pt down, its heading under the window controls. Seen from a
    /// window that fills the screen, so this and the one above go first by name, while it does.
    func testAPageMadeNarrowOnItsSide() throws {
        try XCTSkipIf(isMatrixWindowRow, "the row holds its window's size")
        let app = try launch()
        addTeardownBlock { @MainActor in
            // Upright first: the screen's size reads upright whichever way the iPad is held.
            XCUIDevice.shared.orientation = .portrait
            pause(2)
            self.widenWindow(of: app)
        }
        app.go(to: server.address("/long"), heading: "Long Read")
        XCUIDevice.shared.orientation = .portrait
        pause(2)
        widenWindow(of: app)
        XCUIDevice.shared.orientation = .landscapeLeft
        pause(2)
        // The system may bring back the narrow window it had on this side.
        widenWindow(of: app)
        XCTAssertTrue(app.chromeOnTop, "the window is wide: \(app.windowFrame)")
        // The page is a desktop one by now, and at its top.
        pause(3)
        narrowWindow(of: app)
        // The reload starts half a second after the window's last size.
        pause(3)
        assertItSettles(app, "narrowed-on-its-side")
    }

    /// Full screen there are no window controls: the sidebar's "+" stays just under the status bar. Before
    /// the tests that leave a smaller window, by name.
    func testAFullScreenSidebarStaysUnderTheStatusBar() throws {
        try XCTSkipIf(isMatrixWindowRow, "the row holds its window's size")
        let app = try launch(["-PlainTabLayout", "left", "-PlainSidebar", "rail"])
        app.go(to: server.address("/long"), heading: "Long Read")
        let screen = springboardSize, window = app.windowFrame.size
        try XCTSkipUnless(app.chromeOnTop && max(window.width, window.height) >= max(screen.width, screen.height), "not full screen: \(window)")
        let plus = app.buttons["sideTabs.newTab"].firstMatch
        XCTAssertTrue(plus.waitForStableFrame(), "the sidebar settled")
        print("WINDOWSIZE sidebar full: + \(plus.frame) in \(window)")
        attachShowingScreen("sidebar-full")
        XCTAssertEqual(plus.frame.minY, 36, accuracy: 2, "the + is just under the status bar")
    }

    /// The tab sidebar on the left of a window with controls, as the rail and wide (sidebar-plus,
    /// 2026-12-25): its "+" and the tabs under it start below the controls, which were over the "+". On
    /// its side, turned over and back, and upright where the row is not a window's. On the right the "+"
    /// stays on the bar's row.
    func testATabSidebarStartsUnderTheWindowControls() throws {
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        try skipUnlessIPad()
        server = try startTestServer()
        let pages = ["-PlainOpen", ["/a", "/long"].map { "http://" + server.address($0) }.joined(separator: ",")]
        var held: [(String, UIDeviceOrientation)] = [("side", .landscapeLeft), ("side-over", .landscapeRight), ("side-back", .landscapeLeft)]
        if !isMatrixWindowRow { held.insert(("upright", .portrait), at: 0) }
        for (layout, width) in [("left", "rail"), ("left", "expanded"), ("right", "rail")] {
            let app = try launch(pages + ["-PlainTabLayout", layout, "-PlainSidebar", width])
            XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 15))
            let plus = app.buttons["sideTabs.newTab"].firstMatch, toggle = app.tabsButton
            for (name, orientation) in held {
                XCUIDevice.shared.orientation = orientation
                pause(2)
                if !isMatrixWindowRow { makeWindowShortOfTheScreen(app) }
                try XCTSkipUnless(app.chromeOnTop, "a window too narrow for the top bar: \(app.windowFrame)")
                XCTAssertTrue(plus.waitForStableFrame(), "the sidebar settled")
                let window = app.windowFrame, what = "\(layout) \(width) \(name)", column = app.otherElements["sideTabs"].firstMatch.frame
                let tab = app.descendants(matching: .any).matching(identifier: "sideTab").firstMatch.frame
                // Wide, the sidebar covers the bar where the window has no room for both.
                let bar = toggle.exists ? toggle.frame : nil
                print("WINDOWSIZE sidebar \(what): \(window) column \(column) + \(plus.frame) tab \(tab) toggle \(String(describing: bar))")
                attachShowingScreen("sidebar-\(layout)-\(width)-\(name)")
                XCTAssertNotEqual(window.size, springboardSize, "\(what): the window has controls")
                if layout == "right" {
                    XCTAssertEqual(plus.frame.midY, try XCTUnwrap(bar).midY, accuracy: 2, "\(what): the + is on the bar's row")
                    continue
                }
                // The controls are 22 pt high from 21 pt down, 43 pt in a window at the screen's top.
                let controlsBottom = window.minY < 11 ? CGFloat(65) : 43
                let top = plus.frame.minY - window.minY
                XCTAssertGreaterThanOrEqual(top, controlsBottom, "\(what): the + is under the window controls")
                XCTAssertLessThan(top, controlsBottom + 24, "\(what): and right under them")
                XCTAssertGreaterThanOrEqual(tab.minY, plus.frame.maxY, "\(what): the tabs are under the +")
                if let bar {
                    XCTAssertGreaterThanOrEqual(bar.minX - window.minX, 62, "\(what): the bar is clear of the window controls")
                    // Controls wholly over a wide sidebar take nothing from the bar beside it.
                    if width == "expanded", bar.minX > column.maxX { XCTAssertEqual(bar.minX - column.maxX, 12, accuracy: 4, "\(what): the bar starts beside the sidebar") }
                }
            }
            app.terminate()
        }
    }

    /// A window wide enough for the top bar that leaves the screen's edges free, by the grabber.
    private func makeWindowShortOfTheScreen(_ app: XCUIApplication) {
        let screen = springboardSize
        func isRight() -> Bool { (680...(screen.width - 60)).contains(app.windowFrame.width) }
        for attempt in 0..<5 where !isRight() {
            let window = app.windowFrame
            // The system resizes a centered window at both sides, about twice the drag.
            let width = window.width + (min(840, screen.width - 160) - window.width) / 2
            app.dragWindowGrabber(to: CGSize(width: width, height: min(window.height, screen.height * 0.8)), inset: [16, 20, 26, 12, 32][attempt])
            print("WINDOWSIZE short of the screen: \(app.windowFrame) on \(screen)")
        }
        XCTAssertTrue(isRight(), "the window is \(app.windowFrame) on \(screen)")
    }

    /// Launched again in the narrow window it was left in, then the first run's intro there.
    func testLaunchInANarrowWindow() throws {
        try XCTSkipIf(isMatrixWindowRow, "the row holds its window's size")
        var app = try launch()
        app.go(to: server.address("/long"), heading: "Long Read")
        narrowWindow(of: app)
        app.terminate()
        app = try launch()
        XCTAssertFalse(app.chromeOnTop, "the window is still narrow: \(app.windowFrame)")
        app.go(to: server.address("/long"), heading: "Long Read")
        assertItSettles(app, "launch")
        app.terminate()

        app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainShowIntro"]
        app.launch()
        let skip = app.buttons["introSkip"]
        XCTAssertTrue(skip.waitFor(timeout: 10), "the intro shows")
        // The system may open this launch full screen: narrow it with the intro up.
        narrowWindow(of: app)
        XCTAssertTrue(skip.waitForStableFrame(), "the intro settles in the narrow window")
        let window = app.windowFrame
        print("WINDOWSIZE intro: \(window) skip=\(skip.frame)")
        attachShowingScreen("window-intro")
        XCTAssertLessThan(window.width, 640, "the intro is in the narrow window")
        XCTAssertGreaterThan(skip.frame.midY - window.minY, 44, "Skip is under the window controls")
        let start = Date()
        skip.tap()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 10), "the intro ends")
        XCTAssertLessThan(Date().timeIntervalSince(start), 20, "the intro settles")

        // The same launch can be made wide again. A page first: the search keyboard covers the grabber.
        let keyboard = app.keyboards.firstMatch
        print("WINDOWSIZE after the intro: window \(app.windowFrame) keyboard \(keyboard.exists ? "\(keyboard.frame)" : "none")")
        app.go(to: server.address("/long"), heading: "Long Read")
        widenWindow(of: app)
    }
}

extension XCTestCase {
    /// One of the device matrix's iPad window rows; its other rows pass an empty size.
    var isMatrixWindowRow: Bool { ProcessInfo.processInfo.environment["PLAIN_MATRIX_WINDOW"]?.isEmpty == false }

    /// False, with a failure, when Plain is a card in the system's app switcher: the frames then read
    /// scaled down though nothing was resized, so a full-screen window can pass for a narrow one. A
    /// window lies on half points on every iPad (2x) once it has settled; a scaled card does not.
    @MainActor
    private func isAWindow(_ app: XCUIApplication, file: StaticString, line: UInt) -> Bool {
        let settled = waitUntil(timeout: 2) {
            let frame = app.windowFrame
            return !frame.isEmpty && [frame.minX, frame.minY, frame.width, frame.height].allSatisfy { abs($0 * 2 - ($0 * 2).rounded()) < 0.004 }
        }
        if !settled { XCTFail("Plain is a card in the app switcher, not a window: \(app.windowFrame)", file: file, line: line) }
        return settled
    }

    /// The screen as the iPad is held: SpringBoard's own frame reads upright on its side too.
    fileprivate var springboardSize: CGSize {
        @MainActor get {
            let size = XCUIApplication(bundleIdentifier: "com.apple.springboard").frame.size
            guard XCUIDevice.shared.orientation.isLandscape else { return size }
            return CGSize(width: max(size.width, size.height), height: min(size.width, size.height))
        }
    }

    /// The lowest a window's corner can be and still be dragged: above the software keyboard, which
    /// covers the corner of a window that reaches under it, or the screen's bottom.
    @MainActor
    private func reachableBottom(_ app: XCUIApplication) -> CGFloat {
        let keyboard = app.keyboards.firstMatch
        guard keyboard.exists, !keyboard.frame.isEmpty else { return springboardSize.height }
        return min(springboardSize.height, keyboard.frame.minY - 24)
    }

    /// Where to take the grabber on try `attempt` (0 to 3), from the window's corner, read again
    /// before each drag. At the screen's bottom edge never closer than 16 pt: a drag that starts
    /// nearer opens the app switcher.
    @MainActor
    private func grabberInset(_ app: XCUIApplication, _ attempt: Int) -> CGFloat {
        (app.windowFrame.maxY > springboardSize.height - 12 ? [16, 26, 20, 32] : [16, 8, 26, 12])[attempt]
    }

    /// Moves a window that does not fill the screen by its top edge, so its corner starts at `origin`.
    @MainActor
    private func moveWindow(of app: XCUIApplication, to origin: CGPoint) {
        let window = app.windowFrame
        let zero = app.coordinate(withNormalizedOffset: .zero), appOrigin = app.frame.origin
        let top = zero.withOffset(CGVector(dx: window.midX - appOrigin.x, dy: window.minY - appOrigin.y + 8))
        top.press(
            forDuration: 0.3, thenDragTo: top.withOffset(CGVector(dx: origin.x - window.minX, dy: origin.y - window.minY)),
            withVelocity: .slow, thenHoldForDuration: 0.4
        )
        pause(1.5)
        print("WINDOWSIZE moved: \(app.windowFrame)")
    }

    /// Makes a wide iPad window short and puts it at the screen's top, still wide, so its corner
    /// stays above the software keyboard that a field opens later: `narrowWindow` and `widenWindow`
    /// can then work with the keyboard up. Call it with the keyboard down.
    @MainActor
    func keepCornerAboveTheKeyboard(of app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        // The keyboard takes up to a third of an iPad held upright.
        let screen = springboardSize, bottom = screen.height * 0.62
        func isClear() -> Bool { app.windowFrame.maxY <= bottom + 8 }
        for attempt in 0..<4 where !isClear() {
            guard isAWindow(app, file: file, line: line) else { return }
            let inset = grabberInset(app, attempt)
            if app.windowFrame.height > bottom - 40 {
                app.dragWindowGrabber(to: CGSize(width: app.windowFrame.width, height: bottom - 60), inset: inset)
                print("WINDOWSIZE shortened: \(app.windowFrame)")
            }
            // Not to the very top, where the system would fill the screen with it.
            if !isClear(), app.windowFrame.height <= bottom - 40 { moveWindow(of: app, to: CGPoint(x: app.windowFrame.minX, y: 40)) }
        }
        guard isAWindow(app, file: file, line: line) else { return }
        XCTAssertTrue(isClear(), "the window's corner is still low: \(app.windowFrame) on \(screen)", file: file, line: line)
        XCTAssertGreaterThanOrEqual(app.windowFrame.width, 700, "the window is still wide", file: file, line: line)
    }

    /// Makes an iPad window too narrow for the top bar, by the system's grabber. With the keyboard up
    /// the window's corner must be above it (`keepCornerAboveTheKeyboard`): it fails here if not.
    @MainActor
    func narrowWindow(of app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        func isNarrow() -> Bool { app.windowFrame.width < 560 }
        for attempt in 0..<4 where !isNarrow() {
            guard isAWindow(app, file: file, line: line) else { return }
            let inset = grabberInset(app, attempt)
            let window = app.windowFrame, bottom = reachableBottom(app)
            guard window.maxY <= bottom + 1 else {
                return XCTFail("the keyboard covers the window's grabber: \(window), keyboard from \(bottom + 24)", file: file, line: line)
            }
            app.dragWindowGrabber(to: CGSize(width: 392, height: window.height * 0.8), inset: inset)
            print("WINDOWSIZE narrowed: \(app.windowFrame)")
        }
        guard isAWindow(app, file: file, line: line) else { return }
        XCTAssertTrue(isNarrow(), "the window is still \(app.windowFrame)", file: file, line: line)
    }

    /// Makes it wide again: moved by its top edge to the screen's left and as low as its grabber can
    /// be reached, then the grabber out to the screen's corner, or to just above the keyboard.
    @MainActor
    func widenWindow(of app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        func isWide() -> Bool { app.windowFrame.width >= 700 }
        let screen = springboardSize
        for attempt in 0..<4 where !isWide() {
            guard isAWindow(app, file: file, line: line) else { return }
            let window = app.windowFrame, bottom = reachableBottom(app)
            // Below zero: up, off the keyboard.
            let down = max(bottom - 30 - window.maxY, 40 - window.minY)
            if window.minX > 20 || down > 60 || window.maxY > bottom {
                moveWindow(of: app, to: CGPoint(x: 4, y: window.minY + down))
            }
            let now = app.windowFrame
            guard now.maxY <= bottom + 1 else {
                return XCTFail("the keyboard covers the window's grabber: \(now), keyboard from \(bottom + 24)", file: file, line: line)
            }
            let inset = grabberInset(app, attempt)
            app.dragWindowGrabber(to: CGSize(width: screen.width - now.minX, height: bottom - now.minY), inset: inset)
            print("WINDOWSIZE widened: \(app.windowFrame) on \(screen)")
        }
        guard isAWindow(app, file: file, line: line) else { return }
        XCTAssertTrue(isWide(), "the window is still \(app.windowFrame)", file: file, line: line)
    }
}
