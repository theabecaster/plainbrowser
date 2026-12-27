import XCTest

/// The start screen goes into the paper with the search sheet and comes back out of it, in the real
/// app on the display's own clock (the package tests step the frames by hand).
@MainActor
final class StartReliefTests: XCTestCase {
    /// Tap, sink, close, rise, rest: on a regular tab and on a private one.
    func testSearchPressesTheStartScreenInAndItComesBackToRest() throws {
        continueAfterFailure = false
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainReliefLog"]
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 20))
        try pressAndReturn(app, "regular")
        let toPrivate = app.buttons["start.privateTab"].firstMatch
        XCTAssertTrue(toPrivate.waitFor(timeout: 3))
        toPrivate.tap()
        XCTAssertTrue(field.waitFor(timeout: 5))
        try pressAndReturn(app, "private")
    }

    private func pressAndReturn(_ app: XCUIApplication, _ kind: String) throws {
        let search = app.buttons["addressPill"].firstMatch
        close(app)
        XCTAssertTrue(search.waitFor(timeout: 5))
        // The pictures are made at idle: until they are there the plain motion plays, so go in and
        // out until one is seen, a few times at most.
        var before = 0
        for _ in 0..<6 {
            before = log(app).count
            search.tap()
            XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
            // The way up of the search just closed may still be written down.
            let sank = NSPredicate { _, _ in let now = self.log(app); return now.count > before && now.last.hasPrefix("under") }
            if fastWait(for: [XCTNSPredicateExpectation(predicate: sank, object: nil)], timeout: 2) == .completed { break }
            close(app)
        }
        let sink = log(app)
        XCTAssertGreaterThan(sink.count, before, "\(kind): the start screen never went into the paper")
        check(sink.last, way: "under", first: 1, last: 0, kind)
        close(app)
        let rose = NSPredicate { _, _ in self.log(app).count > sink.count }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: rose, object: nil)], timeout: 3), .completed, "\(kind): it never came back")
        check(log(app).last, way: "up", first: 0, last: 1, kind)
        let button = app.buttons["emptyTabAction"].firstMatch
        XCTAssertTrue(button.waitFor(timeout: 3) && button.isHittable, "\(kind): Search is back and takes a tap")
        attachEveryScreen("start-relief-rest-\(kind)")
    }

    private func check(_ line: String, way: String, first: Double, last: Double, _ kind: String, file: StaticString = #filePath, at: UInt = #line) {
        print("RELIEF \(kind) \(line)")
        let words = line.split(separator: " ")
        func number(_ name: String) -> Double {
            words.first { $0.hasPrefix(name + "=") }.flatMap { Double($0.dropFirst(name.count + 1)) } ?? -1
        }
        XCTAssertEqual(words.first.map(String.init), way, line, file: file, line: at)
        XCTAssertEqual(number("first"), first, accuracy: 0.35, line, file: file, line: at)
        XCTAssertEqual(number("last"), last, accuracy: 0.001, line, file: file, line: at)
        // Drawn on the way, not cut to its end. A loaded test Mac drops frames; one is enough. Going in, the
        // keyboard's arrival can hold the app's thread for the whole 0.11 s, which the render server
        // draws and the log cannot see.
        if way == "up" { XCTAssertGreaterThanOrEqual(number("between"), 1, line, file: file, line: at) }
        XCTAssertEqual(number("left"), 0, line, file: file, line: at)
    }

    private func log(_ app: XCUIApplication) -> (count: Int, last: String) {
        let element = app.descendants(matching: .any).matching(identifier: "plainReliefLog").firstMatch
        guard element.exists, let value = element.value as? String else { return (0, "") }
        let parts = value.split(separator: " ", maxSplits: 1)
        return (parts.first.flatMap { Int($0) } ?? 0, parts.count > 1 ? parts[1].split(separator: ";").last.map(String.init) ?? "" : "")
    }

    private func close(_ app: XCUIApplication) {
        let field = app.textFields["searchField"]
        guard field.exists, field.hasKeyboardFocus else { return }
        let grabber = app.buttons["search.close"], cancel = app.buttons["search.cancel"]
        let ready = NSPredicate { _, _ in (grabber.exists && grabber.isHittable) || cancel.exists }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: ready, object: nil)], timeout: 5), .completed)
        (grabber.exists && grabber.isHittable ? grabber : cancel).tap()
        let closed = NSPredicate { _, _ in !(field.exists && field.hasKeyboardFocus) }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: closed, object: nil)], timeout: 5), .completed)
    }
}
