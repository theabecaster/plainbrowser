#if DEBUG
import XCTest

/// Save Package's naming card on a phone on its side (card-side-close, 2026-12-21): its title, field
/// and Save stand above the keyboard, the page shows around it, and a tap outside or a swipe down
/// closes it without saving. UIKit draws a sheet full screen in compact height unless it prefers
/// the edge: the card then covered the window and only Save or Return left it. From a page (More)
/// and from a chat's strip: one class, one result. A Pro Max on its side has a regular width: there
/// it is the popover (from a page) or docked over the keyboard (in a chat), closed by a tap outside.
@MainActor
final class PackageCardOnItsSideTests: XCTestCase {
    private var server: TestServer!

    override func tearDown() async throws {
        XCUIDevice.shared.orientation = .portrait
    }

    func testFromAPageATapOutsideCloses() throws {
        let app = try cardFromAPage("page")
        tapOutside(app)
        assertClosedUnsaved(onThePageOf: app)
    }

    func testFromAPageASwipeDownCloses() throws {
        let app = try cardFromAPage("page-swipe")
        try swipeDown(app)
        assertClosedUnsaved(onThePageOf: app)
    }

    func testFromAChatATapOutsideCloses() throws {
        let app = try cardFromAChat("chat")
        tapOutside(app)
        assertClosedUnsaved(inTheChatOf: app)
    }

    func testFromAChatASwipeDownCloses() throws {
        let app = try cardFromAChat("chat-swipe")
        try swipeDown(app)
        assertClosedUnsaved(inTheChatOf: app)
    }

    /// Opened upright, then turned with the card up: it still closes.
    func testTurnedToItsSideWhileOpenItCloses() throws {
        let app = try cardFromAPage("turned", openedUpright: true)
        tapOutside(app)
        assertClosedUnsaved(onThePageOf: app)
    }

    // MARK: Steps

    private func turnToTheSide(_ app: XCUIApplication) throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        let window = app.windows.firstMatch
        let turned = waitUntil(timeout: 5) { window.frame.width > window.frame.height }
        try XCTSkipUnless(turned, "the window did not turn")
        try XCTSkipUnless(window.verticalSizeClass == .compact, "a phone on its side only")
    }

    private func card(_ app: XCUIApplication) -> XCUIElement { app.descendants(matching: .any)["package.nameCard"].firstMatch }

    private func cardFromAPage(_ capture: String, openedUpright: Bool = false) throws -> XCUIApplication {
        try skipIfDuoRotation()
        continueAfterFailure = false
        server = try startTestServer()
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        if !openedUpright { try turnToTheSide(app) }
        app.submit(server.address("/order"))
        app.waitForPage("Your order")
        openMore(app)
        app.buttons["menu.savePackage"].firstMatch.tap()
        XCTAssertTrue(card(app).waitFor(timeout: 5), "the naming card")
        if openedUpright { try turnToTheSide(app) }
        assertItFits(app, capture)
        return app
    }

    private func cardFromAChat(_ capture: String) throws -> XCUIApplication {
        try skipIfDuoRotation()
        continueAfterFailure = false
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "packages", "-PlainMessagesOpen", "list", "-PlainNoLaunchSearch"]
        app.launch()
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        XCTAssertTrue(list.waitFor(timeout: 30), "the chats")
        try turnToTheSide(app)
        XCTAssertTrue(list.waitForStableFrame())
        let leo = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier IN {'messages.row', 'messages.pinned'} AND label BEGINSWITH 'Leo Park'")
        ).firstMatch
        for _ in 0..<4 where !(leo.exists && leo.isHittable) {
            list.swipeUp()
            pause(0.5)
        }
        leo.tap()
        let glyphs = saveGlyphs(app)
        XCTAssertTrue(glyphs.firstMatch.waitFor(timeout: 15), "a strip's save glyph")
        pause(1)
        let glyph = try XCTUnwrap(glyphs.allElementsBoundByIndex.last { $0.isHittable }, "a save glyph in sight")
        glyph.tap()
        XCTAssertTrue(card(app).waitFor(timeout: 5), "the naming card")
        assertItFits(app, capture)
        return app
    }

    private func saveGlyphs(_ app: XCUIApplication) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'chat.package.save'"))
    }

    private func openMore(_ app: XCUIApplication) {
        let more = app.buttons["more"].firstMatch
        XCTAssertTrue(more.waitFor(timeout: 5))
        let item = app.buttons["menu.savePackage"].firstMatch
        // The code is read with the page's language check, at load: More again when it was early.
        for _ in 0..<3 where !item.exists {
            more.tap()
            if item.waitFor(timeout: 2) { break }
            app.tapOutsideOverlay()
            XCTAssertTrue(app.otherElements["pageSheet"].waitForAbsence(timeout: 3))
        }
        XCTAssertTrue(item.exists, "Save Package is offered")
        XCTAssertTrue(app.otherElements["pageSheet"].firstMatch.waitForStableFrame())
    }

    /// Title, field and Save in sight above the keyboard; the window not covered.
    private func assertItFits(_ app: XCUIApplication, _ capture: String) {
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitFor(timeout: 5), "the keyboard comes with the card")
        XCTAssertTrue(keyboard.waitForStableFrame())
        XCTAssertTrue(card(app).waitForStableFrame(), "the card rests")
        attachShowingScreen("package-side-\(capture)")
        let window = app.windows.firstMatch.frame, frame = card(app).frame
        let title = card(app).staticTexts["Save Package"].firstMatch.frame
        let field = app.textFields["package.nameField"].frame, save = app.buttons["package.nameSave"].frame
        print("CARDSIDE \(capture) window=\(window) card=\(frame) title=\(title) field=\(field) save=\(save) keyboard=\(keyboard.frame)")
        XCTAssertFalse(frame.insetBy(dx: -1, dy: -1).contains(window), "never the whole window: \(frame) in \(window)")
        XCTAssertGreaterThanOrEqual(title.minY, max(window.minY, frame.minY), "the title is in sight: \(title), card \(frame)")
        XCTAssertGreaterThanOrEqual(field.minY, title.maxY, "the field is under the title")
        XCTAssertLessThanOrEqual(save.maxY, keyboard.frame.minY + 1, "Save is above the keyboard: \(save), \(keyboard.frame)")
    }

    /// On the page, beside or above the card: the window's top leading corner, clear of the notch.
    private func tapOutside(_ app: XCUIApplication) {
        app.tapInWindow(CGVector(dx: 0.03, dy: 0.06))
    }

    private func swipeDown(_ app: XCUIApplication) throws {
        try XCTSkipIf(app.windows.firstMatch.horizontalSizeClass == .regular, "a popover or the docked card there: a tap outside closes it")
        // From the card's body, on the Save row: its top is iOS's own pull-down there, so the card
        // shows no handle.
        let top = app.buttons["package.nameSave"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let foot = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.98))
        top.press(forDuration: 0.05, thenDragTo: foot)
    }

    private func assertClosed(_ app: XCUIApplication) {
        XCTAssertTrue(card(app).waitForAbsence(timeout: 4), "the card closes")
        XCTAssertTrue(app.keyboards.firstMatch.waitForAbsence(timeout: 4), "its keyboard goes with it")
    }

    private func assertClosedUnsaved(onThePageOf app: XCUIApplication) {
        assertClosed(app)
        openMore(app)
        let item = app.buttons["menu.savePackage"].firstMatch
        XCTAssertFalse(item.label.hasPrefix("Package Saved"), "nothing was saved: \(item.label)")
    }

    private func assertClosedUnsaved(inTheChatOf app: XCUIApplication) {
        assertClosed(app)
        let saved = saveGlyphs(app).matching(NSPredicate(format: "label BEGINSWITH 'Saved'"))
        XCTAssertEqual(saved.count, 0, "nothing was saved")
    }
}
#endif
