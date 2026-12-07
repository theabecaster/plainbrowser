#if DEBUG
import XCTest

/// A message's menu while the user is typing: the keyboard goes down for the menu, as in
/// Messages, and comes back when the menu closes (it stayed up behind the dimming, design round
/// 2026-12-06). Debug builds (the made-up Messages data, `-PlainMessagesDesign`).
@MainActor
final class MessageMenuKeyboardTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    func testTheKeyboardStepsAsideForAMessagesMenu() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "list"]
        app.launch()
        XCTAssertTrue(openRunClub(in: app), "Run club opens")
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "the keyboard is up for typing")
        pause(1)

        XCTAssertTrue(app.openOwnMessageMenu(showing: "chat.menu.reply"), "an own message's menu opens with the keyboard up")
        XCTAssertTrue(gone(keyboard), "the keyboard goes down for the menu")
        pause(0.8)
        shot("kb-chat-menu")

        // A tap on the dimmed history closes the menu: the keyboard is back for the draft.
        // On the history's leading side, from its own corner (own messages' menus open at the
        // trailing side; an offset from the app's lands elsewhere in landscape).
        let history = app.descendants(matching: .any).matching(identifier: "chat.messages").allElementsBoundByIndex
            .first { $0.isHittable } ?? app.descendants(matching: .any)["chat.messages"].firstMatch
        history.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.3)).tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "the keyboard comes back when the menu closes (\(app.windows.firstMatch.identifier))")
        XCTAssertFalse(app.descendants(matching: .any)["chat.menu.reply"].firstMatch.exists, "the menu closed")
    }

    /// Opens Run club from the list (a pinned tile, or a row at the largest sizes): its last
    /// message is the user's and short, so it is in view over the keyboard on every screen.
    private func openRunClub(in app: XCUIApplication) -> Bool {
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        guard list.waitForExistence(timeout: 30) else { return false }
        pause(1)
        // On a wide window the start page's search can hold the keyboard over the pane.
        if app.keyboards.firstMatch.exists {
            app.closeSearchSheet()
            pause(1)
        }
        let match = NSPredicate(format: "label BEGINSWITH %@", "Run club")
        let pinned = app.descendants(matching: .any).matching(identifier: "messages.pinned").matching(match).firstMatch
        let row = app.descendants(matching: .any).matching(identifier: "messages.row").matching(match).firstMatch
        for _ in 0..<4 where !(pinned.exists && pinned.isHittable) && !(row.exists && row.isHittable) {
            list.swipeUp()
            pause(0.5)
        }
        if pinned.exists, pinned.isHittable { pinned.tap() } else if row.exists { row.tap() } else { return false }
        return app.descendants(matching: .any)["chat.conversation"].firstMatch.waitForExistence(timeout: 10)
    }

    private func gone(_ element: XCUIElement) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return XCTWaiter().wait(for: [expectation], timeout: 4) == .completed
    }

    private func shot(_ name: String) {
        for screen in XCUIScreen.screens {
            let image = screen.screenshot()
            let size = image.image.size
            let suffix = XCUIScreen.screens.count > 1 ? "-\(Int(size.width))x\(Int(size.height))" : ""
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = "\(name)\(suffix)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
#endif
