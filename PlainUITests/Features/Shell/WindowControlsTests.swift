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
        server = try startTestServer()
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
        // The row's size need not be exact here, so a launch short of it goes on.
        IsolatedApplication.isMatrixWindowWarmUp = true
        defer { IsolatedApplication.isMatrixWindowWarmUp = false }
        let app = try launch(extra)
        app.go(to: server.address("/long"), heading: "Long Read")
        if isMatrixWindowRow { sizeTheRowsWindow(app) }
        assertItSettles(app, "as-is-\(name)")
    }

    /// The launch's own drags can miss while the search keyboard covers the grabber: again with the
    /// page open. Any window short of the full screen will do; the full screen proves nothing here.
    private func sizeTheRowsWindow(_ app: XCUIApplication) {
        let row = (ProcessInfo.processInfo.environment["PLAIN_MATRIX_WINDOW"] ?? "").split(separator: "x").compactMap { Double($0) }
        let screen = XCUIApplication(bundleIdentifier: "com.apple.springboard").frame.size
        for inset in [CGFloat(16), 8, 26, 12] where row.count == 2 && abs(app.windowFrame.width - row[0]) > 40 {
            app.dragWindowGrabber(to: CGSize(width: row[0], height: row[1]), inset: inset)
            print("WINDOWSIZE row: \(app.windowFrame) on \(screen)")
        }
        XCTAssertLessThan(app.windowFrame.width, screen.width - 100, "the row's window is not the full screen")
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

    /// Makes an iPad window too narrow for the top bar, by the system's grabber.
    @MainActor
    func narrowWindow(of app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        func isNarrow() -> Bool { app.windowFrame.width < 560 }
        for inset in [CGFloat(16), 8, 26, 12] where !isNarrow() {
            app.dragWindowGrabber(to: CGSize(width: 392, height: app.windowFrame.height * 0.8), inset: inset)
            print("WINDOWSIZE narrowed: \(app.windowFrame)")
        }
        XCTAssertTrue(isNarrow(), "the window is still \(app.windowFrame)", file: file, line: line)
    }

    /// Makes it wide again: moved by its top edge to the screen's left, its grabber low enough to
    /// be clear of a keyboard, then the grabber out to the screen's corner.
    @MainActor
    func widenWindow(of app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        func isWide() -> Bool { app.windowFrame.width >= 700 }
        let screen = XCUIApplication(bundleIdentifier: "com.apple.springboard").frame.size
        for inset in [CGFloat(16), 8, 26, 12] where !isWide() {
            let window = app.windowFrame
            let origin = app.coordinate(withNormalizedOffset: .zero), appOrigin = app.frame.origin
            let top = origin.withOffset(CGVector(dx: window.midX - appOrigin.x, dy: window.minY - appOrigin.y + 8))
            let down = max(screen.height - 30 - window.maxY, 0)
            let moved = origin.withOffset(CGVector(dx: window.width / 2 + 4 - appOrigin.x, dy: window.minY - appOrigin.y + 8 + down))
            if window.minX > 20 || down > 60 {
                top.press(forDuration: 0.3, thenDragTo: moved, withVelocity: .slow, thenHoldForDuration: 0.4)
                pause(1.5)
                print("WINDOWSIZE moved: \(app.windowFrame)")
            }
            let now = app.windowFrame
            app.dragWindowGrabber(to: CGSize(width: screen.width - now.minX, height: screen.height - now.minY), inset: inset)
            print("WINDOWSIZE widened: \(app.windowFrame) on \(screen)")
        }
        XCTAssertTrue(isWide(), "the window is still \(app.windowFrame)", file: file, line: line)
    }
}
