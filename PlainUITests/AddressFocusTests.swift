import XCTest

/// The focused address bar (docs/decisions.md, "Address focus and the page sheet" and "The page's
/// address in the field"): never empty, the page's address opens selected with Copy inside the
/// field, editing part of it stays in its tab, Copy copies, a copied link is offered, and private
/// tabs show no history. Typing over it loads in the same tab too: TypeInPlaceTests.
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

    /// Puts the caret at the end of the field's text, as a tap past the text does (just before
    /// Copy; the test addresses are short): the opening selection goes, and what is typed next
    /// edits the address.
    private func placeCaretAtEnd(_ field: XCUIElement, _ app: XCUIApplication) {
        let copy = app.buttons["field.copy"]
        XCTAssertTrue(copy.waitFor(timeout: 2))
        // The sheet at rest: the field stops moving.
        var last = field.frame
        for _ in 0..<20 {
            Thread.sleep(forTimeInterval: 0.1)
            if field.frame == last { break }
            last = field.frame
        }
        let x = copy.frame.minX - field.frame.minX - 10
        field.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: field.frame.height / 2)).tap()
        Thread.sleep(forTimeInterval: 0.4)
    }

    func testFocusOnAPageShowsItsAddressFavoritesAndRecentPages() throws {
        let app = try launch(["-PlainSeedFavorites", "-PlainSeedHistory"])
        app.go(to: server.address("/a"), heading: "Page A", timeout: 15)
        let field = focus(app)
        // The field opens with the page's address and Copy inside it; no row stands for the page.
        XCTAssertEqual(field.value as? String, "http://" + server.address("/a"), "the page's address in the field")
        XCTAssertTrue(app.buttons["field.copy"].waitFor(timeout: 1), "Copy inside the field")
        XCTAssertFalse(app.buttons["focus.currentPage"].exists, "no suggestion-like row for the page")
        XCTAssertFalse(app.buttons["focus.copyAddress"].exists)
        XCTAssertTrue(app.buttons["favorite.0"].exists, "favorites above the keyboard")
        let recent = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'suggestion.page.'"))
        XCTAssertGreaterThan(recent.count, 0, "recently visited pages")
        XCTAssertFalse(app.buttons["focus.hint"].exists)
    }

    /// The address opens all selected: the first keystroke replaces it, and Copy gives way to the
    /// field's own controls.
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

    /// The caret put in the address and part of it changed: an edit of this page, in its tab.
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
        // The caret waits at the end: what is typed edits this page, in its tab.
        Thread.sleep(forTimeInterval: 0.6)
        field.typeText(XCUIKeyboardKey.delete.rawValue + "b\n")
        app.waitForPage("Page B", timeout: 15)
        app.buttons["back"].tap()
        app.waitForPage("Page A", timeout: 15)
        XCTAssertTrue(app.buttons["forward"].isEnabled, "the same tab went to B")
    }

    /// Copy inside the field copies the page's address and says so; another page offers it.
    func testCopiedLinkIsOfferedOnAnotherPage() throws {
        let app = try launch()
        app.go(to: server.address("/a"), heading: "Page A", timeout: 15)
        let field = focus(app)
        let copy = app.buttons["field.copy"]
        XCTAssertTrue(copy.waitFor(timeout: 1))
        copy.tap()
        XCTAssertEqual(copy.label, "Copied", "the check mark answers the copy")
        // Still on A: its own address is not offered.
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
        app.buttons["more"].tap()
        let privateTab = app.buttons["more.newPrivateTab"]
        XCTAssertTrue(privateTab.waitFor(timeout: 3))
        privateTab.tap()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 3))
        Thread.sleep(forTimeInterval: 0.5)
        let recent = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'suggestion.page.'"))
        XCTAssertEqual(recent.count, 0, "no history in a private tab")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'focus.closed.'")).firstMatch.exists)
    }
}
