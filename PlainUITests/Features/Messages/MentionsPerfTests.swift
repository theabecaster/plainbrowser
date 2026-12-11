import PerfSignposts
import XCTest

/// Typing with the mention suggestions open stays smooth (group-mentions, 2026-12-09): `@` in Run
/// club, then letters that narrow the list and Backspace that widens it, five times. It measures
/// the hitch ratio and the suggestions' own interval (`messages.mention.suggest`, the keystroke to
/// the list at rest). Run by name; the hitch metric reports nothing on a simulator, so its numbers
/// come from the device pass.
@MainActor
final class MentionsPerfTests: XCTestCase {
    func testTypingWithSuggestions() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "mentions", "-PlainMessagesOpen", "list"]
        app.launch()
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        XCTAssertTrue(list.waitFor(timeout: 30), "the list")
        let run = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Run club")).firstMatch
        XCTAssertTrue(run.waitFor(timeout: 10), "Run club")
        run.tap()
        let field = app.textViews["chat.composer.field"]
        XCTAssertTrue(field.waitFor(timeout: 10), "the field")
        field.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        let metrics: [any XCTMetric] = [
            XCTHitchMetric(application: app),
            XCTOSSignpostMetric(subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.messagesMentionSuggest)),
        ]
        measure(metrics: metrics, options: options) {
            field.typeText("@")
            field.typeText("no")
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 2))
            field.typeText("sa")
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 3))
        }
    }
}
