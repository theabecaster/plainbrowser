import XCTest

/// docs/decisions.md, "Address focus and the page sheet" and "The page's address in the field".
/// Typing over the address loads in the same tab too: TypeInPlaceTests.
@MainActor
final class AddressFocusTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ extra: [String] = []) throws -> XCUIApplication {
        continueAfterFailure = false
        server = try startTestServer()
        let app = XCUIApplication.introSeen()
        app.launchArguments += extra
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 10))
        return app
    }


    private func focus(_ app: XCUIApplication) -> XCUIElement {
        app.buttons["addressPill"].tap()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 2))
        return field
    }

    /// As a tap past the text does (just before Copy; the test addresses are short): the opening
    /// selection goes, and what is typed next edits the address.
    private func placeCaretAtEnd(_ field: XCUIElement, _ app: XCUIApplication) {
        let copy = app.buttons["field.copy"]
        XCTAssertTrue(copy.waitFor(timeout: 2))
        // The sheet at rest: the field stops moving.
        field.waitForStableFrame(timeout: 2, interval: 0.1)
        let x = copy.frame.minX - field.frame.minX - 10
        field.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: field.frame.height / 2)).tap()
        // The caret lands before the caller types.
        pause(0.4)
    }

    func testFocusOnAPageShowsItsAddressFavoritesAndRecentPages() throws {
        let app = try launch(["-PlainSeedFavorites", "-PlainSeedHistory"])
        app.go(to: server.address("/a"), heading: "Page A", timeout: 15)
        let field = focus(app)
        XCTAssertEqual(field.value as? String, "http://" + server.address("/a"), "the page's address in the field")
        XCTAssertTrue(app.buttons["field.copy"].waitFor(timeout: 1), "Copy inside the field")
        XCTAssertTrue(app.buttons["favorite.0"].exists, "favorites above the keyboard")
        let recent = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'suggestion.page.'"))
        XCTAssertGreaterThan(recent.count, 0, "recently visited pages")
        XCTAssertFalse(app.buttons["focus.hint"].exists)
    }

    /// The first keystroke replaces it, and Copy gives way to the field's own controls.
    func testTheAddressOpensSelected() throws {
        let app = try launch()
        app.go(to: server.address("/a"), heading: "Page A", timeout: 15)
        let field = focus(app)
        XCTAssertTrue(app.buttons["field.copy"].waitFor(timeout: 1))
        field.typeText("q")
        XCTAssertEqual(field.value as? String, "q", "one keystroke replaced the whole address")
        XCTAssertFalse(app.buttons["field.copy"].exists, "Copy only while the address is untouched")
        field.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertEqual(field.value as? String ?? "", field.placeholderValue ?? "", "cleared")
        XCTAssertFalse(app.buttons["field.copy"].exists)
    }

    func testEditingTheAddressLoadsInTheSameTab() throws {
        let app = try launch()
        app.go(to: server.address("/a"), heading: "Page A", timeout: 15)
        let field = focus(app)
        XCTAssertEqual(field.value as? String, "http://" + server.address("/a"), "the page's address, to edit")
        placeCaretAtEnd(field, app)
        field.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertEqual(field.value as? String, "http://" + server.address("/"), "one letter went, the rest stayed")
        XCTAssertFalse(app.buttons["field.copy"].exists, "Copy only while the address is untouched")
        field.typeText("b\n")
        app.waitForPage("Page B", timeout: 15)
        // Same tab: Back goes to A in its history, and Forward returns to B.
        app.buttons["back"].tap()
        app.waitForPage("Page A", timeout: 15)
        XCTAssertTrue(app.buttons["forward"].isEnabled)
    }

    func testThePageSheetsAddressEditsInPlace() throws {
        let app = try launch()
        app.go(to: server.address("/a"), heading: "Page A", timeout: 15)
        app.buttons["more"].tap()
        let address = app.buttons["pageSheet.address"]
        XCTAssertTrue(address.waitFor(timeout: 3), "the page sheet's address row")
        XCTAssertTrue(app.buttons["menu.copyLink"].exists)
        address.tap()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 2))
        XCTAssertEqual(field.value as? String, "http://" + server.address("/a"))
        XCTAssertFalse(address.exists, "the sheet went down as the field came up")
        XCTAssertTrue(app.buttons["field.copy"].exists, "Copy inside the field")
        pause(0.6)
        field.typeText(XCUIKeyboardKey.delete.rawValue + "b\n")
        app.waitForPage("Page B", timeout: 15)
        app.buttons["back"].tap()
        app.waitForPage("Page A", timeout: 15)
        XCTAssertTrue(app.buttons["forward"].isEnabled, "the same tab went to B")
    }

    func testCopiedLinkIsOfferedOnAnotherPage() throws {
        let app = try launch()
        app.go(to: server.address("/a"), heading: "Page A", timeout: 15)
        let field = focus(app)
        let copy = app.buttons["field.copy"]
        XCTAssertTrue(copy.waitFor(timeout: 1))
        copy.tap()
        XCTAssertEqual(copy.label, "Copied", "the check mark answers the copy")
        // Its own address is not offered.
        XCTAssertFalse(app.buttons["focus.copiedLink"].exists, "the page on screen is never offered")
        XCTAssertEqual(field.value as? String, "http://" + server.address("/a"), "the address stays, selected")
        field.typeText(server.address("/b") + "\n")
        app.waitForPage("Page B", timeout: 15)
        _ = focus(app)
        let copied = app.buttons["focus.copiedLink"]
        XCTAssertTrue(copied.waitFor(timeout: 2), "Open Copied Link")
        XCTAssertTrue((copied.value as? String ?? "").contains("/a"), "Plain knows the address it copied")
        copied.tap()
        app.waitForPage("Page A", timeout: 15)
    }

    func testPrivateTabShowsNoHistory() throws {
        let app = try launch(["-PlainSeedHistory"])
        app.go(to: server.address("/a"), heading: "Page A", timeout: 15)
        app.pickInTabsMenu("menu.newPrivateTab")
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 3))
        // Proves no history rows appear: nothing to wait for.
        pause(0.5)
        let recent = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'suggestion.page.'"))
        XCTAssertEqual(recent.count, 0, "no history in a private tab")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'focus.closed.'")).firstMatch.exists)
    }
}
