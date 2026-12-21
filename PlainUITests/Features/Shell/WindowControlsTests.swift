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

/// An iPad window made narrow, short and wide again (card-side-close, 2026-12-21): Plain froze in a
/// narrow one, and again at the next launch, its page's top moving down past the window controls and
/// back without end. At every size the app answers at once; in the phone's layout the page starts
/// under the controls. Held in each writing direction, at launch, and in the intro.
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

    /// The full screen to come back to: the system keeps a window's size for the next launch.
    private func restoreAfterwards(_ app: XCUIApplication) -> CGSize {
        let full = app.windowFrame.size
        addTeardownBlock { @MainActor in
            if abs(app.windowFrame.width - full.width) > 24 { self.dragWindow(of: app, to: full) }
        }
        return full
    }

    /// The app is idle again (a tap waits for that) and the page is clear of the controls.
    private func assertItSettles(_ app: XCUIApplication, _ what: String) {
        let start = Date()
        app.webViews.staticTexts["Long Read"].tap()
        let took = Date().timeIntervalSince(start)
        attachShowingScreen("window-\(what)")
        let window = app.windowFrame, top = app.webViews.staticTexts["Long Read"].frame.minY - window.minY
        print("WINDOWSIZE \(what): \(window.size) topBar=\(app.chromeOnTop) heading=\(top) idle after \(took) s")
        XCTAssertLessThan(took, 15, "\(what): the app settles")
        if !app.chromeOnTop {
            // 47 pt at row 0 (`WindowControlsTests`); the controls are a 44 pt row.
            XCTAssertGreaterThan(top, 80, "\(what): the page starts under the window controls")
            XCTAssertTrue(app.buttons["addressPill"].firstMatch.frame.minY > window.midY, "\(what): the phone's bar")
        }
    }

    func testNarrowWideAndNarrowAgain() throws {
        let app = try launch()
        let full = restoreAfterwards(app)
        app.go(to: server.address("/long"), heading: "Long Read")
        let narrow = CGSize(width: 392, height: full.height * 0.8)
        for (size, what) in [(narrow, "narrow"), (full, "wide"), (narrow, "narrow-again")] {
            dragWindow(of: app, to: size)
            assertItSettles(app, what)
        }
    }

    func testSizesBetweenNarrowAndFull() throws { try walkSizes("ltr", []) }
    func testSizesBetweenNarrowAndFullRightToLeft() throws { try walkSizes("rtl", Self.rightToLeft) }

    private func walkSizes(_ name: String, _ extra: [String]) throws {
        let app = try launch(extra)
        let full = restoreAfterwards(app)
        app.go(to: server.address("/long"), heading: "Long Read")
        for (width, height) in [(680.0, 1000.0), (620, 560), (560, 900), (500, 520), (440, 760), (392, 520)] {
            dragWindow(of: app, to: CGSize(width: width, height: min(height, full.height - 40)))
            assertItSettles(app, "\(name)-\(Int(width))x\(Int(height))")
        }
    }

    /// Launched again in the narrow window it was left in, then the first run's intro there.
    func testLaunchInANarrowWindow() throws {
        var app = try launch()
        let full = restoreAfterwards(app)
        dragWindow(of: app, to: CGSize(width: 392, height: full.height * 0.8))
        app.terminate()
        app = try launch()
        XCTAssertLessThan(app.windowFrame.width, 500, "the window is still narrow")
        app.go(to: server.address("/long"), heading: "Long Read")
        assertItSettles(app, "launch")
        app.terminate()

        app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainShowIntro"]
        app.launch()
        let skip = app.buttons["introSkip"]
        XCTAssertTrue(skip.waitFor(timeout: 10), "the intro shows")
        let window = app.windowFrame
        print("WINDOWSIZE intro: \(window.size) skip=\(skip.frame)")
        attachShowingScreen("window-intro")
        XCTAssertLessThan(window.width, 500, "the intro is in the narrow window")
        XCTAssertGreaterThan(skip.frame.midY - window.minY, 44, "Skip is under the window controls")
        let start = Date()
        skip.tap()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 10), "the intro ends")
        XCTAssertLessThan(Date().timeIntervalSince(start), 20, "the intro settles")
    }
}

extension XCTestCase {
    /// Drags the system's resize grabber, at an iPad window's bottom trailing corner (the right one
    /// in either writing direction of the app: the system draws it).
    @MainActor
    func dragWindow(of app: XCUIApplication, to size: CGSize, file: StaticString = #filePath, line: UInt = #line) {
        for inset in [CGFloat(16), 8, 26] {
            let window = app.windowFrame
            // Both from the window's corner: an offset from an offset point replaces it.
            let corner = app.coordinate(withNormalizedOffset: .zero)
            let start = corner.withOffset(CGVector(dx: window.width - inset, dy: window.height - inset))
            let end = corner.withOffset(CGVector(dx: size.width - inset, dy: size.height - inset))
            start.press(forDuration: 0.8, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.4)
            pause(2)
            let now = app.windowFrame
            if abs(now.width - size.width) < 24, abs(now.height - size.height) < 40 { return }
        }
        XCTFail("the window is \(app.windowFrame.size), not \(size)", file: file, line: line)
    }
}
