#if DEBUG
import XCTest

/// Temporary (lane tracking-codes): does a long-press menu on plain dev show a keyboard?
@MainActor
final class KbdMenuCheckTests: XCTestCase {
    func testCaptureChatMenu() throws {
        continueAfterFailure = false
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "list", "-PlainNoLaunchSearch"]
        app.launch()
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        XCTAssertTrue(list.waitFor(timeout: 30))
        pause(1)
        app.descendants(matching: .any).matching(identifier: "messages.row").firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 10))
        pause(1.5)
        shot("kbd-1-chat")
        let bubble = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'chat.bubble'")).firstMatch
        XCTAssertTrue(bubble.waitFor(timeout: 5))
        bubble.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).press(forDuration: 0.9)
        pause(1.2)
        shot("kbd-2-chat-menu")
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
#endif
