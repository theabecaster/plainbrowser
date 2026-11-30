import XCTest

/// Frames of a tab held and dragged in the strip and the sidebar (iPad, the Duo's inner screen),
/// for design review of the lifted tab: lift, a move across the list, a settle, and a drag out
/// over the page, then both again for the tab on screen (it has the close button). Not a test of behavior: it skips unless `PLAIN_TABDRAG_CAPTURE=1` reaches the
/// runner (`TEST_RUNNER_PLAIN_TABDRAG_CAPTURE=1`). A screenshot taken inside the app freezes the
/// drag, so the job script shoots the simulator from outside (`simctl io screenshot`) while
/// `PLAIN_TABDRAG_MARK` (a file on the Mac) names the phase in progress.
/// `PLAIN_TABDRAG_LAYOUT`: `above` (the strip, the default) or `left` (the sidebar, expanded).
/// `PLAIN_TABDRAG_PRIVATE=1`: private tabs. `PLAIN_TABDRAG_ONLY=menu`: only the menu's lift of the
/// tab on screen (a long press, the menu held open), not the drags.
@MainActor
final class TabDragCaptureTests: XCTestCase {
    func testCaptureTabDrag() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["PLAIN_TABDRAG_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = false
        executionTimeAllowance = 300
        let layout = environment["PLAIN_TABDRAG_LAYOUT"] ?? "above"
        let isPrivate = environment["PLAIN_TABDRAG_PRIVATE"] == "1"
        let mark = environment["PLAIN_TABDRAG_MARK"].map { URL(fileURLWithPath: $0) }

        let server = try TestServer()
        try server.start()
        addTeardownBlock { server.stop() }
        let pages = ["/a", "/b", "/long", "/c"].map { "http://" + server.address($0) }.joined(separator: ",")
        let app = XCUIApplication.introSeen()
        app.launchArguments += [isPrivate ? "-PlainOpenPrivate" : "-PlainOpen", pages, "-PlainTabLayout", layout]
        if layout == "left" { app.launchArguments += ["-PlainSidebar", "expanded"] }
        app.launch()
        let wide = NSPredicate { _, _ in app.windows.firstMatch.exists && app.windows.firstMatch.frame.width >= 900 }
        try XCTSkipUnless(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: wide, object: nil)], timeout: 15) == .completed,
                          "needs a wide window (iPad, the Duo's inner screen)")

        let id = layout == "left" ? "sideTab" : "stripTab"
        let tabs = app.descendants(matching: .any).matching(identifier: id)
        let listed = NSPredicate { _, _ in tabs.count >= 4 }
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: listed, object: nil)], timeout: 20), .completed,
                       "four tabs listed")
        // Titles and icons in.
        Thread.sleep(forTimeInterval: 3)
        let ordered = { tabs.allElementsBoundByIndex.sorted { layout == "left" ? $0.frame.minY < $1.frame.minY : $0.frame.minX < $1.frame.minX } }

        func phase(_ name: String, _ body: () -> Void) {
            if let mark { try? name.write(to: mark, atomically: true, encoding: .utf8) }
            body()
            Thread.sleep(forTimeInterval: 1.2)
            if let mark { try? FileManager.default.removeItem(at: mark) }
            Thread.sleep(forTimeInterval: 0.8)
        }

        // Where a finger holds a tab: its middle in the strip; in the sidebar its tile, which
        // shows in the rail too (the row is as wide as Expanded and the rail clips it).
        func grip(_ tab: XCUIElement) -> XCUICoordinate {
            layout == "left"
                ? tab.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 36, dy: tab.frame.height / 2))
                : tab.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        }

        // The menu's lift of the tab on screen: a long press, then the menu held open.
        let onScreen = tabs.matching(NSPredicate(format: "value == %@", "Selected")).firstMatch
        phase("menu") {
            grip(onScreen).press(forDuration: 1.5)
            Thread.sleep(forTimeInterval: 1.5)
        }
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85)).tap()
        Thread.sleep(forTimeInterval: 1)
        if environment["PLAIN_TABDRAG_ONLY"] == "menu" { return }

        // Within the list, held there, let go. The sidebar's menu opens below the row, where a
        // drag down would land on its items, so the sidebar moves the last tab up to the top.
        phase("reorder") {
            let list = ordered()
            let from = grip(layout == "left" ? list[3] : list[1])
            let to = grip(layout == "left" ? list[0] : list[3])
            from.press(forDuration: 1.2, thenDragTo: to, withVelocity: 120, thenHoldForDuration: 2.5)
        }
        // The tab on screen, the one with a close button: held along the list, then over the
        // page, before the other tab's drop there makes a split (whose entry is not a single
        // tab). The lifted tab leaves its × behind while it moves, and has it again once dropped.
        let selected = tabs.matching(NSPredicate(format: "value == %@", "Selected")).firstMatch
        // In the sidebar the reorder above already held the tab on screen up to the top, and a
        // drag down from there lands on its menu.
        if layout != "left" {
            phase("heldlist") {
                let list = ordered()
                let target = list.first { $0.frame != selected.frame } ?? list[0]
                grip(selected).press(forDuration: 1.2, thenDragTo: grip(target), withVelocity: 120, thenHoldForDuration: 2.5)
            }
        }
        phase("heldpage") {
            let page = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.45))
            grip(selected).press(forDuration: 1.2, thenDragTo: page, withVelocity: 150, thenHoldForDuration: 2.5)
        }
        // Out of the list, over the page (the owner's report), held, then let go there.
        phase("overpage") {
            let list = ordered()
            let from = grip(list[min(2, list.count - 1)])
            let window = app.windows.firstMatch
            let page = window.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.45))
            from.press(forDuration: 1.2, thenDragTo: page, withVelocity: 150, thenHoldForDuration: 2.5)
        }
        XCTAssertEqual(app.state, .runningForeground)
    }
}
