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
        let app = try launch(extra)
        app.go(to: server.address("/long"), heading: "Long Read")
        assertItSettles(app, "as-is-\(name)")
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

    /// Plain is a card in the system's app switcher, not a window: a grabber drag that starts at the
    /// screen's bottom edge opens it. The frames then read scaled down, but nothing was resized: a
    /// full-screen window 1032 x 1376 looks like one 308 x 410 (0.3 of it), a smaller one 1032 x 973
    /// like one 752 x 709. Told by a side under 320 pt, which the system gives no window (it
    /// stopped at 375 pt when asked for less), or by a frame off the screen's pixels: a window lies
    /// on half points on every iPad (2x), a scaled card does not (752 is 751.99, its left 140.004).
    @MainActor
    private func isScaledPreview(_ app: XCUIApplication) -> Bool {
        let frame = app.windowFrame
        let offPixels = [frame.minX, frame.minY, frame.width, frame.height].contains { abs($0 * 2 - ($0 * 2).rounded()) > 0.004 }
        return min(frame.width, frame.height) < 320 || offPixels
    }

    /// Back from the app switcher to Plain's window, if it is there: a tap on the card opens it; if not,
    /// another app comes to the front and Plain again. Fails when neither does.
    @MainActor
    private func leaveScaledPreview(_ app: XCUIApplication, file: StaticString, line: UInt) {
        let window = app.windows.firstMatch
        // A window still settling can be off its pixels for a moment.
        guard window.exists, !waitUntil(timeout: 1.5, { !self.isScaledPreview(app) }) else { return }
        print("WINDOWSIZE preview: \(app.windowFrame)")
        app.tapInWindow(CGVector(dx: 0.5, dy: 0.5))
        if !waitUntil(timeout: 4, { window.exists && !self.isScaledPreview(app) }) {
            XCUIApplication.leaveForAnotherApp()
            pause(1)
            app.activate()
            _ = waitUntil(timeout: 5) { window.exists && !self.isScaledPreview(app) }
        }
        let settled = window.waitForStableFrame()
        print("WINDOWSIZE after the preview: \(app.windowFrame)")
        XCTAssertTrue(
            settled && !isScaledPreview(app),
            "Plain is still a card in the app switcher (\(app.windowFrame)), not a window: the test could not get out of it",
            file: file, line: line
        )
    }

    private var springboardSize: CGSize {
        @MainActor get { XCUIApplication(bundleIdentifier: "com.apple.springboard").frame.size }
    }

    /// The lowest a window's corner can be and still be dragged: above the software keyboard, which
    /// covers the corner of a window that reaches under it, or the screen's bottom.
    @MainActor
    private func reachableBottom(_ app: XCUIApplication) -> CGFloat {
        let keyboard = app.keyboards.firstMatch
        guard keyboard.exists, !keyboard.frame.isEmpty else { return springboardSize.height }
        return min(springboardSize.height, keyboard.frame.minY - 24)
    }

    /// Where to take the grabber, from the window's corner. At the screen's bottom edge never closer
    /// than 16 pt: a drag that starts nearer opens the app switcher.
    @MainActor
    private func grabberInsets(_ app: XCUIApplication) -> [CGFloat] {
        app.windowFrame.maxY > springboardSize.height - 12 ? [16, 26, 20, 32] : [16, 8, 26, 12]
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
        leaveScaledPreview(app, file: file, line: line)
        for inset in grabberInsets(app) where !isClear() {
            if app.windowFrame.height > bottom - 40 {
                app.dragWindowGrabber(to: CGSize(width: app.windowFrame.width, height: bottom - 60), inset: inset)
                print("WINDOWSIZE shortened: \(app.windowFrame)")
                leaveScaledPreview(app, file: file, line: line)
            }
            // Not to the very top, where the system would fill the screen with it.
            if !isClear(), app.windowFrame.height <= bottom - 40 { moveWindow(of: app, to: CGPoint(x: app.windowFrame.minX, y: 40)) }
        }
        XCTAssertTrue(isClear(), "the window's corner is still low: \(app.windowFrame) on \(screen)", file: file, line: line)
        XCTAssertGreaterThanOrEqual(app.windowFrame.width, 700, "the window is still wide", file: file, line: line)
    }

    /// Makes an iPad window too narrow for the top bar, by the system's grabber. With the keyboard up
    /// the window's corner must be above it (`keepCornerAboveTheKeyboard`): it fails here if not.
    @MainActor
    func narrowWindow(of app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        func isNarrow() -> Bool { app.windowFrame.width < 560 }
        leaveScaledPreview(app, file: file, line: line)
        for inset in grabberInsets(app) where !isNarrow() {
            let window = app.windowFrame, bottom = reachableBottom(app)
            guard window.maxY <= bottom + 1 else {
                return XCTFail("the keyboard covers the window's grabber: \(window), keyboard from \(bottom + 24)", file: file, line: line)
            }
            app.dragWindowGrabber(to: CGSize(width: 392, height: window.height * 0.8), inset: inset)
            print("WINDOWSIZE narrowed: \(app.windowFrame)")
            leaveScaledPreview(app, file: file, line: line)
        }
        XCTAssertTrue(isNarrow(), "the window is still \(app.windowFrame)", file: file, line: line)
    }

    /// Makes it wide again: moved by its top edge to the screen's left and as low as its grabber can
    /// be reached, then the grabber out to the screen's corner, or to just above the keyboard.
    @MainActor
    func widenWindow(of app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        func isWide() -> Bool { app.windowFrame.width >= 700 }
        let screen = springboardSize
        leaveScaledPreview(app, file: file, line: line)
        for inset in grabberInsets(app) where !isWide() {
            let window = app.windowFrame, bottom = reachableBottom(app)
            // Below zero: up, off the keyboard.
            let down = max(bottom - 30 - window.maxY, 40 - window.minY)
            if window.minX > 20 || down > 60 || window.maxY > bottom {
                moveWindow(of: app, to: CGPoint(x: 4, y: window.minY + down))
            }
            let now = app.windowFrame
            app.dragWindowGrabber(to: CGSize(width: screen.width - now.minX, height: bottom - now.minY), inset: inset)
            print("WINDOWSIZE widened: \(app.windowFrame) on \(screen)")
            leaveScaledPreview(app, file: file, line: line)
        }
        XCTAssertTrue(isWide(), "the window is still \(app.windowFrame)", file: file, line: line)
    }
}
