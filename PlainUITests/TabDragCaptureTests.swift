import XCTest

/// Frames of a tab held and dragged in the strip and the sidebar (iPad, the Duo's inner screen),
/// for design review of the lifted tab: lift, a move across the list, a settle, and a drag out
/// over the page. Not a test of behavior: it skips unless `PLAIN_TABDRAG_CAPTURE=1` reaches the
/// runner (`TEST_RUNNER_PLAIN_TABDRAG_CAPTURE=1`). A screenshot taken inside the app freezes the
/// drag, so the job script shoots the simulator from outside (`simctl io screenshot`) while
/// `PLAIN_TABDRAG_MARK` (a file on the Mac) names the phase in progress.
/// `PLAIN_TABDRAG_LAYOUT`: `above` (the strip, the default) or `left` (the sidebar, expanded).
/// `PLAIN_TABDRAG_PRIVATE=1`: private tabs.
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

        // Within the list: the second tab across to the last one's place, held there, let go.
        phase("reorder") {
            let list = ordered()
            let from = list[1].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let to = list[3].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            from.press(forDuration: 1.2, thenDragTo: to, withVelocity: 120, thenHoldForDuration: 2.5)
        }
        // Out of the list, over the page (the owner's report), held, then back home.
        phase("overpage") {
            let list = ordered()
            let from = list[2].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let window = app.windows.firstMatch
            let page = window.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.45))
            from.press(forDuration: 1.2, thenDragTo: page, withVelocity: 150, thenHoldForDuration: 2.5)
        }
        XCTAssertEqual(app.state, .runningForeground)
    }
}
