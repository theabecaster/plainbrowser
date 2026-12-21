import XCTest

/// The page menu and Save Package's card open as popovers in a wide window that turns compact: an
/// iPad window made narrow, the Duo folded to its outer screen (card-side-close, 2026-12-21).
/// Each becomes its bottom sheet, with a handle and the page above it, or closes: never a cover over
/// the whole window with no way out. Widened again with it open, it still closes.
///
/// The iPad's window is dragged by the system's resize grabber, and put back after. The Duo folds
/// only with Device Hub: with `TEST_RUNNER_PLAIN_DUO_STEPS=1` the test prints `DUOSTEP <n> <C|O>`
/// and waits while the job presses it (`scripts/duo-fold.sh`); elsewhere that test skips.
@MainActor
final class PopoverTurnsCompactTests: XCTestCase {
    private var server: TestServer!
    /// Across the class: the job knows a step by its number.
    private static var steps = 0
    private var folded = false

    private func launchOnTheOrder() throws -> XCUIApplication {
        continueAfterFailure = false
        server = try startTestServer()
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        try XCTSkipUnless(app.chromeOnTop, "needs a top bar (the Duo's inner screen, an iPad)")
        app.go(to: server.address("/order"), heading: "Your order")
        // The code is read with the page's language check, at load.
        pause(1.5)
        return app
    }

    func testTheMenuInAnIPadWindowMadeNarrowAndWideAgain() throws { try inAnIPadWindow("menu", openMenu) }
    func testTheCardInAnIPadWindowMadeNarrowAndWideAgain() throws { try inAnIPadWindow("card", openCard) }
    func testTheMenuOnTheDuoFoldedAndOpenedAgain() throws { try onTheDuo("menu", openMenu) }
    func testTheCardOnTheDuoFoldedAndOpenedAgain() throws { try onTheDuo("card", openCard) }

    private func inAnIPadWindow(_ name: String, _ open: (XCUIApplication) -> XCUIElement) throws {
        try skipUnlessIPad()
        let app = try launchOnTheOrder()
        let full = app.windowFrame.size
        addTeardownBlock { @MainActor in
            // The system keeps a window's size for the next launch.
            if abs(app.windowFrame.width - full.width) > 24 { self.resize(app, to: full) }
        }
        let narrow = CGSize(width: 400, height: full.height * 0.8)
        walk(app, name, open, toCompact: { self.resize(app, to: narrow) }, toWide: { self.resize(app, to: full) })
    }

    private func onTheDuo(_ name: String, _ open: (XCUIApplication) -> XCUIElement) throws {
        let external = ProcessInfo.processInfo.environment["PLAIN_DUO_STEPS"] == "1"
        try XCTSkipUnless(isDuoDevice && external, "the Duo, folded by the job through Device Hub")
        let app = try launchOnTheOrder()
        addTeardownBlock { @MainActor in if self.folded { self.fold("O") } }
        walk(app, name, open, toCompact: { self.fold("C") }, toWide: { self.fold("O") })
    }

    // MARK: Steps

    private func walk(
        _ app: XCUIApplication, _ name: String, _ open: (XCUIApplication) -> XCUIElement, toCompact: () -> Void, toWide: () -> Void
    ) {
        // Compact with it open, closed there.
        var element = open(app)
        toCompact()
        assertAWayOut(element, app, "\(name)-compact")
        // Opened compact, then wide with it open.
        element = open(app)
        toWide()
        assertAWayOut(element, app, "\(name)-wide-from-compact")
        // There and back with it open.
        element = open(app)
        toCompact()
        toWide()
        assertAWayOut(element, app, "\(name)-wide-again")
    }

    private func openMenu(_ app: XCUIApplication) -> XCUIElement {
        let more = app.buttons["more"].firstMatch
        XCTAssertTrue(more.waitFor(timeout: 5), "More")
        more.tap()
        let menu = app.otherElements["pageSheet"].firstMatch
        XCTAssertTrue(menu.waitFor(timeout: 5), "the page menu")
        XCTAssertTrue(menu.waitForStableFrame())
        return menu
    }

    private func openCard(_ app: XCUIApplication) -> XCUIElement {
        _ = openMenu(app)
        app.buttons["menu.savePackage"].firstMatch.tap()
        let card = app.descendants(matching: .any)["package.nameCard"].firstMatch
        XCTAssertTrue(card.waitFor(timeout: 5), "the naming card")
        XCTAssertTrue(card.waitForStableFrame())
        return card
    }

    /// Still running; `element` closed itself, or shows inside the window without covering it and a
    /// tap outside closes it.
    private func assertAWayOut(_ element: XCUIElement, _ app: XCUIApplication, _ what: String) {
        XCTAssertEqual(app.state, .runningForeground, "\(what): the app is still running")
        pause(1)
        attachShowingScreen("turns-\(what)")
        guard element.exists else { return print("TURNS \(what): closed itself") }
        XCTAssertTrue(element.waitForStableFrame(), what)
        let window = app.windowFrame, frame = element.frame
        print("TURNS \(what): \(frame) in \(window)")
        XCTAssertTrue(window.insetBy(dx: -1, dy: -1).contains(frame), "\(what) is inside the window: \(frame) in \(window)")
        XCTAssertGreaterThan(frame.minY, window.minY + 20, "\(what) leaves the window's top: \(frame) in \(window)")
        if app.chromeOnTop, frame.width < 380 {
            // The popover: under More, where it would open.
            let more = app.buttons["more"].firstMatch.frame
            print("TURNS \(what): More \(more)")
            XCTAssertTrue((frame.minX...frame.maxX).contains(more.midX), "\(what) is under More: \(frame), More \(more)")
            XCTAssertGreaterThanOrEqual(frame.minY, more.midY, "\(what) is below More: \(frame), More \(more)")
            XCTAssertLessThanOrEqual(frame.minY, more.maxY + 30, "\(what) is next to More: \(frame), More \(more)")
        }
        // Above it, or beside it (a popover under the bar).
        let clear = frame.minX > window.minX + 24 ? CGVector(dx: 0.02, dy: 0.3) : CGVector(dx: 0.5, dy: 0.1)
        app.tapInWindow(clear)
        XCTAssertTrue(element.waitForAbsence(timeout: 4), "a tap outside closes \(what)")
    }

    private func fold(_ step: String) {
        Self.steps += 1
        folded = step == "C"
        print("DUOSTEP \(Self.steps) \(step)")
        // The job presses Device Hub outside this process: nothing here says when it is done.
        pause(12)
    }

    /// Drags the system's resize grabber, at the window's bottom trailing corner.
    private func resize(_ app: XCUIApplication, to size: CGSize) {
        for inset in [CGFloat(16), 8, 26] {
            let window = app.windowFrame
            // Both from the window's corner: an offset from an offset point replaces it.
            let corner = app.coordinate(withNormalizedOffset: .zero)
            let start = corner.withOffset(CGVector(dx: window.width - inset, dy: window.height - inset))
            let end = corner.withOffset(CGVector(dx: size.width - inset, dy: size.height - inset))
            start.press(forDuration: 0.8, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.4)
            pause(2)
            if abs(app.windowFrame.width - size.width) < 24 { return }
        }
        XCTFail("the window is \(app.windowFrame.size), not \(size)")
    }
}
