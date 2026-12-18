#if DEBUG
import XCTest

/// Pinned chats move by a hold and a drag (owner, 2026-12-18): the held tile lifts, the others
/// make room, the drop keeps the new place, and the place outlives a relaunch. On made-up data
/// (`-PlainMessagesDesign standard`) in a store that survives relaunches (`-PlainTestStore`;
/// `-PlainMessagesKeepPinOrder` keeps the made-up pins there, as the account keeps real ones:
/// the engine's side is `PinOrderTests`). Debug builds.
///
/// With `PLAIN_CAPTURE=1`, `testCapturePinnedReorder` takes the matrix's shots before and after
/// the drop; `scripts/matrix.sh --record` records the lift, the drag and the drop between them.
@MainActor
final class PinnedReorderUITests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    /// The first pinned chat dragged onto the last place: it lands last, the others move up one,
    /// and after a relaunch the order is the same.
    func testADraggedPinnedChatKeepsItsPlaceAfterARelaunch() throws {
        var app = launch(reset: true)
        let before = try pinnedOrder(app)
        XCTAssertGreaterThanOrEqual(before.count, 2, "at least two pinned chats: \(before)")
        let moved = before[0]
        try drag(tile(named: moved, in: app), onto: tile(named: before[before.count - 1], in: app))
        let expected = Array(before.dropFirst()) + [moved]
        XCTAssertTrue(waitForOrder(expected, in: app), "the drop's order: \(expected), shown \((try? pinnedOrder(app)) ?? [])")

        app.terminate()
        app = launch(reset: false)
        XCTAssertTrue(waitForOrder(expected, in: app), "the same order after a relaunch: \(expected), shown \((try? pinnedOrder(app)) ?? [])")
    }

    /// A hold without moving still opens the tile's menu (Pin's place: Unpin), as before. Menu
    /// only, so `-PlainUITestNoMenuDrag` (docs/decisions.md, "UI test idle stalls"): with the drag
    /// on, UIKit keeps the lift paused under the menu and XCUITest waits 60 s for idle per step.
    /// The drag tests show the menu giving way to the lift.
    func testAHoldWithoutMovingOpensTheMenu() throws {
        let app = launch(reset: true, ["-PlainUITestNoMenuDrag"])
        let first = try XCTUnwrap(try pinnedOrder(app).first)
        tile(named: first, in: app).press(forDuration: 1.0)
        let unpin = app.buttons["Unpin"].firstMatch
        XCTAssertTrue(unpin.waitFor(timeout: 5), "the menu with Unpin")
        XCTAssertEqual(try pinnedOrder(app).first, first, "nothing moved")
    }

    /// The matrix's shots: the pinned grid before the drag and after the drop.
    func testCapturePinnedReorder() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = launch(reset: true)
        let before = try pinnedOrder(app)
        guard before.count >= 2 else { throw XCTSkip("one pinned chat on this screen: nothing to move") }
        pause(1)
        shot("pinned-before")
        print("[pinned-reorder] lift \(Date().timeIntervalSince1970)")
        try drag(tile(named: before[0], in: app), onto: tile(named: before[before.count - 1], in: app))
        print("[pinned-reorder] dropped \(Date().timeIntervalSince1970)")
        XCTAssertTrue(waitForOrder(Array(before.dropFirst()) + [before[0]], in: app), "the drop took: \((try? pinnedOrder(app)) ?? [])")
        pause(1)
        shot("pinned-after")
    }

    // MARK: Helpers

    private func launch(reset: Bool, _ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestStore"] + (reset ? ["-PlainResetStore"] : []) + extra
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "list", "-PlainMessagesKeepPinOrder"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30), "Messages opens on its list")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "messages.pinned").firstMatch.waitFor(timeout: 10), "pinned chats")
        // Messages takes no touch while it arrives.
        pause(1.5)
        return app
    }

    /// The pinned tiles' names (the first part of each label), in reading order.
    private func pinnedOrder(_ app: XCUIApplication) throws -> [String] {
        let tiles = app.descendants(matching: .any).matching(identifier: "messages.pinned").allElementsBoundByIndex
            .filter { $0.exists && !$0.frame.isEmpty }
        return tiles.sorted { a, b in
            if abs(a.frame.midY - b.frame.midY) > 4 { return a.frame.midY < b.frame.midY }
            return a.frame.midX < b.frame.midX
        }.map { $0.label.components(separatedBy: ", ").first ?? $0.label }
    }

    private func tile(named name: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "messages.pinned")
            .matching(NSPredicate(format: "label BEGINSWITH %@", name + ",")).firstMatch
    }

    /// Holds `from` until it lifts, moves onto `onto` slowly, rests there, and lets go.
    private func drag(_ from: XCUIElement, onto: XCUIElement) throws {
        XCTAssertTrue(from.waitFor(timeout: 5) && onto.exists, "both tiles")
        let start = from.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        let end = onto.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        start.press(forDuration: 0.8, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.8)
    }

    private func waitForOrder(_ expected: [String], in app: XCUIApplication, timeout: TimeInterval = 8) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if (try? pinnedOrder(app)) == expected { return true }
            pause(0.25)
        }
        return (try? pinnedOrder(app)) == expected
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
