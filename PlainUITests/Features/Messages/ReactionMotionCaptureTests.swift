#if DEBUG
import XCTest

/// A reaction from the message's menu and from the double tap's card, as drawn frame by frame
/// (`-PlainReactionProbe`), for a recording made alongside (`scripts/matrix.sh --record`).
@MainActor
final class ReactionMotionCaptureTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    func testCaptureReactions() throws {
        try film("Ana Reyes", design: "standard", rows: [("newest", 1), ("middle", 3)], as: "menu")
    }

    func testCaptureReactionOnAPicture() throws {
        try film("Sam Okafor", design: "media", rows: [("newest", 1)], as: "picture")
    }

    func testCaptureReactionRightToLeft() throws {
        try film(
            "Ana Reyes", design: "standard", rows: [("newest", 1), ("middle", 3)], as: "right to left",
            ["-AppleTextDirection", "YES", "-NSForceRightToLeftWritingDirection", "YES"]
        )
    }

    /// `rows`: a name and which message on screen, counted from the newest.
    private func film(_ title: String, design: String, rows wanted: [(String, Int)], as kind: String, _ extra: [String] = []) throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", design, "-PlainMessagesOpen", "list", "-PlainNoLaunchSearch", "-PlainReactionProbe"] + extra
        app.launch()
        XCTAssertTrue(open(title, in: app), "\(title)'s conversation opens")
        pause(1.5)
        let rows = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'chat.bubble'"))
        XCTAssertTrue(rows.firstMatch.waitFor(timeout: 10))
        let texts = rows.allElementsBoundByIndex.filter { $0.isHittable }
        for (name, back) in wanted {
            let row = texts[max(0, texts.count - back)]
            for (emoji, step) in [("❤️", "add"), ("👍", "change"), ("👍", "take back")] {
                let atRight = (row.identifier == "chat.bubble.own") == extra.isEmpty
                let at = row.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: atRight ? row.frame.width - 50 : 50, dy: 18))
                at.press(forDuration: 0.8)
                let button = app.descendants(matching: .any)["chat.react.\(emoji)"].firstMatch
                XCTAssertTrue(button.waitFor(timeout: 5), "\(emoji) in the menu")
                pause(0.8)
                print("REACTION-AT \(kind) \(name) \(step) \(Date().timeIntervalSince1970)")
                button.tap()
                report("\(kind) \(name) \(step)", in: app)
            }
        }
    }

    private func report(_ name: String, in app: XCUIApplication) {
        let probe = app.descendants(matching: .any)["plainReactionProbe"].firstMatch
        XCTAssertTrue(probe.waitFor(timeout: 8), "the frames of \(name)")
        print("REACTION-FILM \(name)\n\(probe.value as? String ?? "")\nREACTION-END")
    }

    private func open(_ title: String, in app: XCUIApplication) -> Bool {
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        guard list.waitFor(timeout: 30) else { return false }
        pause(1)
        let match = NSPredicate(format: "label BEGINSWITH %@", title)
        let pinned = app.descendants(matching: .any).matching(identifier: "messages.pinned").matching(match).firstMatch
        let row = app.descendants(matching: .any).matching(identifier: "messages.row").matching(match).firstMatch
        if pinned.exists { pinned.tap() } else if row.exists { row.tap() } else { return false }
        return app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 10)
    }
}
#endif
