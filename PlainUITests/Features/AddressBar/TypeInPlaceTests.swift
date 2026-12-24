import UIKit
import XCTest

/// Typing over a page's address loads in the same tab, as in Safari and Chrome (owner,
/// 2026-11-30: "Same tab"; docs/decisions.md, "Typing loads in the same tab"): typed, pasted,
/// dictated, cleared and typed, picked from the field's rows, in a private tab, and on the Duo's
/// inner screen. Back then goes to the page in the same tab's history, and no tab is added.
@MainActor
final class TypeInPlaceTests: XCTestCase {
    private var server: TestServer!

    private func startServer() throws {
        continueAfterFailure = false
        guard server == nil else { return }
        server = try startTestServer()
    }

    private func launch(_ extra: [String] = []) throws -> XCUIApplication {
        try startServer()
        let app = XCUIApplication.introSeen()
        app.launchArguments += extra
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        return app
    }

    /// The field, opened from the pill over the page and at rest (its address selected).
    private func focus(_ app: XCUIApplication) -> XCUIElement {
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].tap()
            XCTAssertTrue(field.waitFor(timeout: 3))
        }
        field.waitForStableFrame()
        return field
    }

    /// Page A in the tab on screen, from the field a first launch opens.
    private func openPageA(_ app: XCUIApplication) {
        let field = focus(app)
        field.typeText(server.address("/a") + "\n")
        app.waitForPage("Page A", timeout: 15)
    }

    private func expectTabs(_ app: XCUIApplication, _ value: String, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        let matches = NSPredicate { _, _ in MainActor.assumeIsolated { app.barTabCount().hasPrefix(value) } }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: matches, object: nil)], timeout: 3), .completed,
                       "\(message): the bar reads \(app.barTabCount())", file: file, line: line)
    }

    /// Back returns to page A in the same tab's history, and the tab count did not change.
    private func expectSameTab(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        expectTabs(app, "1 tab", "no tab was added", file: file, line: line)
        let back = app.buttons["back"].firstMatch
        XCTAssertTrue(back.waitFor(timeout: 3) && back.isEnabled, "Back leads to the page", file: file, line: line)
        back.tap()
        app.waitForPage("Page A", timeout: 15, file: file, line: line)
        expectTabs(app, "1 tab", "Back went back in the tab, closing nothing", file: file, line: line)
        let forward = app.buttons["forward"].firstMatch
        XCTAssertTrue(forward.waitFor(timeout: 3) && forward.isEnabled, "the same tab holds the new page ahead", file: file, line: line)
    }

    private func shot(_ name: String) {
        attachMainScreen("tip-\(name)")
    }

    func testTypingOverTheAddressLoadsInTheSameTab() throws {
        let app = try launch()
        openPageA(app)
        let field = focus(app)
        XCTAssertEqual(field.value as? String, "http://" + server.address("/a"), "the page's address, selected")
        shot("1-address-selected")
        field.typeText(server.address("/b") + "\n")
        app.waitForPage("Page B", timeout: 15)
        // Settle before the shot.
        pause(0.8)
        shot("2-typed-same-tab")
        expectSameTab(app)
    }

    /// The phone's ways to a new tab with no "+" in the bar and the pill no longer one of them
    /// (D4's note): the page sheet's first tab chip and the tabs menu's first item.
    func testThePhonesWaysToANewTabStay() throws {
        let app = try launch()
        openPageA(app)
        try XCTSkipUnless(app.onPhoneBar, "the phone bar only (the Duo's bars and the top bar have a \"+\")")
        XCTAssertFalse(app.barHasNewTab, "no + in the phone bar")
        app.buttons["more"].firstMatch.tap()
        let chip = app.buttons["more.newTab"]
        XCTAssertTrue(chip.waitFor(timeout: 3), "the page sheet has New Tab")
        XCTAssertTrue(chip.isHittable, "in sight without scrolling")
        // Settle before the shot.
        pause(0.6)
        shot("3-page-sheet-new-tab")
        app.tapOutsideOverlay()
        XCTAssertTrue(chip.waitForNonExistence(timeout: 3))
        app.openTabsMenu()
        let item = app.buttons["menu.newTab"]
        XCTAssertTrue(item.waitFor(timeout: 3), "the tabs menu has New Tab")
        // Settle before the shot.
        pause(0.6)
        shot("4-tabs-menu-new-tab")
        item.tap()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 3) && field.hasKeyboardFocus, "a new tab with its field")
        XCTAssertEqual(field.value as? String ?? "", field.placeholderValue ?? "", "the new tab's field is empty")
        field.typeText(server.address("/b") + "\n")
        app.waitForPage("Page B", timeout: 15)
        expectTabs(app, "2 tabs", "New Tab's empty field searched in that new tab")
    }

    func testPastingOverTheAddressLoadsInTheSameTab() throws {
        let app = try launch()
        openPageA(app)
        UIPasteboard.general.string = "http://" + server.address("/b")
        let field = focus(app)
        let keysBefore = app.keyEventsReached
        field.typeKey("v", modifierFlags: .command)
        let pasted = NSPredicate { _, _ in (field.value as? String) == "http://" + self.server.address("/b") }
        if fastWait(for: [XCTNSPredicateExpectation(predicate: pasted, object: nil)], timeout: 2) != .completed {
            // ⌘V never reached Plain: the simulator's key drop for launches after a run's first key
            // test (docs/decisions.md, "⌘-key UI tests on the Duo simulator"). The edit menu does
            // not come up then either, so the test can check nothing. A ⌘V that arrived and pasted
            // nothing fails below.
            if let keysBefore, (app.keyEventsReached ?? 0) <= keysBefore {
                throw XCTSkip("the simulator delivered no key event to Plain (keys:\(keysBefore) before and after; "
                    + "docs/decisions.md, \"⌘-key UI tests on the Duo simulator\")")
            }
        }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: pasted, object: nil)], timeout: 3), .completed,
                       "the paste replaced the address: \(String(describing: field.value))")
        field.typeText("\n")
        app.waitForPage("Page B", timeout: 15)
        expectSameTab(app)
    }

    /// The field's microphone shows in the empty field: cleared, then dictated (a scripted phrase,
    /// a search). The search loads in the same tab.
    func testClearingThenDictatingSearchesInTheSameTab() throws {
        let app = try launch(["-PlainTestDictation"])
        openPageA(app)
        let field = focus(app)
        field.typeText(XCUIKeyboardKey.delete.rawValue)
        let mic = app.buttons["field.mic"]
        XCTAssertTrue(mic.waitFor(timeout: 2))
        mic.tap()
        let heard = NSPredicate { _, _ in (field.value as? String) == "plain browser" }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: heard, object: nil)], timeout: 3), .completed)
        field.typeText("\n")
        // The search engine's page may not load offline, so its history is not asserted: the
        // tab count is (a new tab would make it 2).
        let pill = app.buttons["addressPill"].firstMatch
        XCTAssertTrue(pill.waitFor(timeout: 5))
        XCTAssertFalse(field.exists && field.hasKeyboardFocus, "the field closed on the submit")
        // Proves no tab is added: nothing to wait for.
        pause(1)
        expectTabs(app, "1 tab", "no tab was added")
    }

    /// Cleared, then typed: the same tab.
    func testClearingThenTypingLoadsInTheSameTab() throws {
        let app = try launch()
        openPageA(app)
        let field = focus(app)
        field.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertEqual(field.value as? String ?? "", field.placeholderValue ?? "", "cleared")
        field.typeText(server.address("/b") + "\n")
        app.waitForPage("Page B", timeout: 15)
        expectSameTab(app)
    }

    /// A favorite picked from the untouched address goes there in the same tab, as typing does.
    func testAFavoriteFromThePageLoadsInTheSameTab() throws {
        let app = try launch(["-PlainSeedFavorites"])
        openPageA(app)
        _ = focus(app)
        let favorite = app.buttons["favorite.0"]
        XCTAssertTrue(favorite.waitFor(timeout: 2))
        favorite.tap()
        XCTAssertTrue(app.buttons["addressPill"].waitFor(timeout: 5))
        // The favorite is a site on the web, which may not load here: the tab count is asserted
        // (a new tab would make it 2), not its history.
        pause(1)
        expectTabs(app, "1 tab", "no tab was added")
    }

    /// A private page: typing over its address stays in that private tab.
    func testPrivateTypingLoadsInTheSamePrivateTab() throws {
        try startServer()
        let app = try launch(["-PlainOpenPrivate", "http://" + server.address("/a")])
        app.waitForPage("Page A", timeout: 15)
        let pill = app.buttons["addressPill"].firstMatch
        XCTAssertEqual(pill.label, "Private Address")
        let field = focus(app)
        XCTAssertEqual(field.value as? String, "http://" + server.address("/a"))
        field.typeText(server.address("/b") + "\n")
        app.waitForPage("Page B", timeout: 15)
        XCTAssertEqual(pill.label, "Private Address", "still private")
        expectSameTab(app)
    }

    /// The Duo's inner screen (the top bar): the same tab.
    func testTypingOnTheDuoInnerScreenLoadsInTheSameTab() throws {
        try skipUnlessAWideWindowIsPossible()
        let app = try launch()
        let width = app.windows.firstMatch.frame.width
        try XCTSkipUnless(width >= 900, "needs the Duo's inner screen in landscape (window is \(Int(width)) pt wide)")
        openPageA(app)
        let field = focus(app)
        XCTAssertEqual(field.value as? String, "http://" + server.address("/a"))
        field.typeText(server.address("/b") + "\n")
        app.waitForPage("Page B", timeout: 15)
        expectSameTab(app)
    }
}
