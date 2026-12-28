import XCTest

/// A Settings row that picks from a menu is one target, edge to edge: a tap on its symbol or at its
/// far end opens the menu, as one on its words does.
@MainActor
final class SettingsMenuRowTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    /// The words first: they say the row opens at all, apart from where it is touched.
    func testTheWordsOpenTheMenu() { tapsOpenTheMenu(at: 0.3) }

    func testTheSymbolOpensTheMenu() { tapsOpenTheMenu(at: 0.07) }

    func testTheFarEndOpensTheMenu() { tapsOpenTheMenu(at: 0.97) }

    /// - Parameter part: where across the row's card, 0 its leading edge and 1 its trailing one.
    private func tapsOpenTheMenu(at part: CGFloat, file: StaticString = #filePath, line: UInt = #line) {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainNoLaunchSearch"]
        app.launch()
        let more = app.buttons["more"].firstMatch
        XCTAssertTrue(more.waitFor(timeout: 15), file: file, line: line)
        more.tap()
        XCTAssertTrue(app.buttons["menu.settings"].waitFor(timeout: 5), file: file, line: line)
        app.buttons["menu.settings"].tap()
        let sheet = app.otherElements["settingsSheet"]
        let row = app.buttons["settings.appearance"].firstMatch
        XCTAssertTrue(row.waitFor(timeout: 5), file: file, line: line)
        XCTAssertTrue(waitUntil(timeout: 5) { row.isEnabled && row.isHittable }, file: file, line: line)
        pause(1)
        // The card is the row's cell in the list; the button's own frame may be only its words. Not the
        // sheet less its margins: on the Duo's outer screen the card ends at the clock's strip.
        let card = sheet.cells.containing(.button, identifier: "settings.appearance").firstMatch.frame
        XCTAssertGreaterThan(card.width, sheet.frame.width * 0.7, "the row's cell is the whole card", file: file, line: line)
        let point = CGPoint(x: card.minX + card.width * part, y: row.frame.midY)
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y)).tap()
        let dark = app.buttons[L("Dark")].firstMatch
        XCTAssertTrue(dark.waitFor(timeout: 3), "a tap at \(point) opens the menu; the row's button is \(row.frame)", file: file, line: line)
    }
}
