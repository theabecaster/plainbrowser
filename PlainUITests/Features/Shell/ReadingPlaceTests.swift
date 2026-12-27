import XCTest

/// A change of the window's size keeps the line the reader is on: a turn of the phone or iPad, and
/// the Duo's fold and unfold. The text reflows, so the scroll position says nothing: the page
/// (`PlacePage`) marks the first whole line under the bar and reports how far below its top edge
/// that line is afterwards, and on every frame on the way.
///
/// The Duo folds only with Device Hub: with `TEST_RUNNER_PLAIN_DUO_STEPS=1` the test prints
/// `DUOSTEP <n> O` (Open) or `C` (Closed) and the job presses it (`scripts/duo-fold.sh`).
@MainActor
final class ReadingPlaceTests: XCTestCase {
    private var server: TestServer!
    private var step = 0

    private struct Note: Decodable {
        let kind: String
        let width: Double
        let height: Double
        let scroll: Double
        let range: Double
        /// How far the marked line is below the page's top edge.
        let line: Double?
        let text: String
        /// The frames since the change began that differed from the one before: ms, width, height, scroll, line.
        let frames: [[Double?]]
    }

    override func setUp() async throws {
        continueAfterFailure = true
        server = try startTestServer()
    }

    private func notes() -> [Note] {
        server.places.compactMap { try? JSONDecoder().decode(Note.self, from: Data($0.utf8)) }
    }

    /// The next report after `count` of them, of this kind.
    private func note(after count: Int, _ kind: String, timeout: TimeInterval = 45) throws -> Note {
        let came = waitUntil(timeout: timeout) { self.notes().dropFirst(count).contains { $0.kind == kind } }
        XCTAssertTrue(came, "the page never reported \(kind) (\(notes().count) of \(server.places.count) reports read, \(count) before)")
        // The last one: a fold can come in two changes, each with its own rest.
        if kind == "resize" { pause(1.6) }
        return try XCTUnwrap(notes().dropFirst(count).last { $0.kind == kind })
    }

    // MARK: Reading

    private enum Place { case middle, nearTop, nearEnd }

    private func read(_ app: XCUIApplication, _ place: Place) throws -> Note {
        let count = notes().count
        let window = app.windows.firstMatch
        func drag(_ from: CGFloat, _ to: CGFloat, fast: Bool = false) {
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: from)).press(
                forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: to)),
                withVelocity: fast ? .fast : .slow, thenHoldForDuration: fast ? 0 : 0.2
            )
        }
        switch place {
        case .nearTop: drag(0.7, 0.45)
        case .middle: for _ in 0..<4 { drag(0.75, 0.3) }
        case .nearEnd: for _ in 0..<5 { drag(0.75, 0.2, fast: true) }
        }
        // The page reports after each drag that rests a while: the last report is the place.
        pause(2)
        return try note(after: count, "read", timeout: 10)
    }

    private func report(_ app: XCUIApplication, _ name: String, _ note: Note, from read: Note) {
        let edge = app.webViews.images["Place edge"].firstMatch.frame.minY
        let frames = note.frames.map { $0.map { $0.map { String(Int($0.rounded())) } ?? "-" }.joined(separator: ",") }.joined(separator: " ")
        print("PLACE \(name): moved \(Int(((note.line ?? .nan) - (read.line ?? .nan)).rounded())) line \(note.line ?? .nan) was \(read.line ?? .nan) edge \(edge) "
            + "\(Int(note.width))x\(Int(note.height)) scroll \(Int(note.scroll)) of \(Int(note.range)) text '\(note.text)'")
        print("PLACEFRAMES \(name): \(frames)")
        app.attachShowingScreenForPlace(self, name)
        guard !measuresOnly else { return }
        // A page too short to bring the line up to its place stops at its end.
        let atEnd = note.scroll >= note.range - 1
        let lines = note.frames.compactMap { $0.count == 5 ? $0[4] : nil } + [note.line ?? .nan]
        for line in lines {
            let moved = line - (read.line ?? .nan)
            XCTAssertTrue(abs(moved) <= 3 || (atEnd && moved > 0), "\(name): the line moved \(moved) pt")
        }
    }

    /// `TEST_RUNNER_PLAIN_PLACE_MEASURE=1`: the numbers only, for a build without the hold.
    private var measuresOnly: Bool { ProcessInfo.processInfo.environment["PLAIN_PLACE_MEASURE"] == "1" }

    // MARK: The fold

    private func fold(_ app: XCUIApplication, _ to: String, _ name: String, from read: Note) throws -> Note {
        let count = notes().count
        step += 1
        print("DUOSTEP \(step) \(to)")
        let note = try note(after: count, "resize")
        report(app, "\(name) \(to)", note, from: read)
        return note
    }

    func testAFoldKeepsTheLine() throws {
        try XCTSkipUnless(isDuoDevice && ProcessInfo.processInfo.environment["PLAIN_DUO_STEPS"] == "1", "the Duo, folded by the job through Device Hub")
        for (kind, place) in [("text", Place.middle), ("images", .middle), ("columns", .middle), ("text", .nearTop), ("short", .nearEnd)] {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainPaneProbe"]
            app.launch()
            app.go(to: server.address("/place/\(kind)"), heading: "Place")
            pause(1)
            let closed = try read(app, place)
            app.attachShowingScreenForPlace(self, "\(kind) \(place) closed read")
            _ = try fold(app, "O", "\(kind) \(place) closed read", from: closed)
            _ = try fold(app, "C", "\(kind) \(place) closed read", from: closed)
            _ = try fold(app, "O", "\(kind) \(place) closed read again", from: closed)
            let open = try read(app, .nearTop)
            _ = try fold(app, "C", "\(kind) \(place) open read", from: open)
            _ = try fold(app, "O", "\(kind) \(place) open read", from: open)
            _ = try fold(app, "C", "\(kind) \(place) open read again", from: open)
        }
    }

    /// The controls are hidden: a fold holds the line as with them, and brings none of them back. Hiding them and
    /// getting them back is Plain's own change of the page's width where they have a column: the line keeps its
    /// height on the screen, and only one of the two keepers moves the page.
    func testAFoldKeepsTheLineFrameless() throws {
        try XCTSkipUnless(isDuoDevice && ProcessInfo.processInfo.environment["PLAIN_DUO_STEPS"] == "1", "the Duo, folded by the job through Device Hub")
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPaneProbe"]
        app.launch()
        app.go(to: server.address("/place/text"), heading: "Place")
        pause(1)
        let first = try read(app, .middle)
        _ = try fold(app, "O", "frameless, the bars here", from: first)
        _ = try fold(app, "C", "frameless, the bars here", from: first)
        // The top bar goes before or after the window's new size, as it happens: several times.
        for round in 1...4 {
            try inPlace(app, "hidden closed \(round)") { hideControls(app) }
            let closed = try read(app, .nearTop)
            _ = try fold(app, "O", "frameless closed read \(round)", from: closed)
            XCTAssertFalse(barShows(app), "the fold brings no bar back")
            try inPlace(app, "back open \(round)") { showControls(app) }
            try inPlace(app, "hidden open \(round)") { hideControls(app) }
            let open = try read(app, .nearTop)
            _ = try fold(app, "C", "frameless open read \(round)", from: open)
            XCTAssertFalse(barShows(app), "nor does the way back")
            try inPlace(app, "back closed \(round)") { showControls(app) }
        }
    }

    /// `change` leaves the line being read at its height on the screen. A page whose width stays says nothing.
    private func inPlace(_ app: XCUIApplication, _ name: String, _ change: () -> Void) throws {
        let edge = { app.webViews.images["Place edge"].firstMatch.frame.minY }
        let before = try read(app, .nearTop), was = edge() + (before.line ?? .nan), count = notes().count
        change()
        guard waitUntil(timeout: 5, { self.notes().dropFirst(count).contains { $0.kind == "resize" } }) else {
            return print("PLACE \(name): the width stayed")
        }
        let after = try note(after: count, "resize"), now = edge() + (after.line ?? .nan)
        print("PLACE \(name): from \(was) to \(now) on the screen, \(Int(before.width)) to \(Int(after.width)) wide, text '\(after.text)'")
        XCTAssertEqual(now, was, accuracy: 4, "\(name): the line's height on the screen")
    }

    private func barShows(_ app: XCUIApplication) -> Bool {
        let pill = app.buttons["addressPill"].firstMatch
        return pill.exists && app.windows.firstMatch.frame.contains(CGPoint(x: pill.frame.midX, y: pill.frame.midY))
    }

    private func hideControls(_ app: XCUIApplication) {
        let pill = app.buttons["addressPill"].firstMatch, window = app.windows.firstMatch.frame
        let up = pill.frame.midY < window.midY
        let distance = min(44, (up ? pill.frame.midY : window.maxY - pill.frame.midY) - 2)
        let start = pill.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.02, thenDragTo: start.withOffset(CGVector(dx: 0, dy: up ? -distance : distance)), withVelocity: 120, thenHoldForDuration: 0.3)
        XCTAssertTrue(waitUntil(timeout: 4) { !self.barShows(app) }, "a push hides the controls")
    }

    private func showControls(_ app: XCUIApplication) {
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 1)).withOffset(CGVector(dx: 0, dy: -36)).tap()
        XCTAssertTrue(waitUntil(timeout: 4) { self.barShows(app) }, "the bottom edge brings them back")
    }

    // MARK: A turn

    // One test for each page: a page's four turns take half a minute, and all five are more than a test's time.
    func testATurnKeepsTheLine() throws { try turn("text", .middle) }
    func testATurnKeepsTheLineAmongImages() throws { try turn("images", .middle) }
    func testATurnKeepsTheLineInColumns() throws { try turn("columns", .middle) }
    func testATurnKeepsTheLineNearTheTop() throws { try turn("text", .nearTop) }
    func testATurnKeepsTheLineNearTheEndOfAShortPage() throws { try turn("short", .nearEnd) }

    private func turn(_ kind: String, _ place: Place) throws {
        try skipIfDuoRotation()
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPaneProbe"]
        app.launch()
        startUpright(app)
        app.go(to: server.address("/place/\(kind)"), heading: "Place")
        pause(1)
        let upright = try read(app, place)
        for (orientation, name) in [(UIDeviceOrientation.landscapeLeft, "side"), (.portrait, "back"), (.landscapeLeft, "side again"), (.portrait, "back again")] {
            let count = notes().count
            XCUIDevice.shared.orientation = orientation
            report(app, "\(kind) \(place) \(name)", try note(after: count, "resize"), from: upright)
        }
    }
}

private extension XCUIApplication {
    func attachShowingScreenForPlace(_ test: XCTestCase, _ name: String) {
        for screen in XCUIScreen.screens {
            let shot = XCTAttachment(screenshot: screen.screenshot())
            shot.name = name.replacingOccurrences(of: " ", with: "-")
            shot.lifetime = .keepAlways
            test.add(shot)
        }
    }
}
