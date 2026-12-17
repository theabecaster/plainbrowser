#if DEBUG
import XCTest

/// The Messages list on made-up data (`-PlainMessagesDesign arrival`): a new message moves its
/// conversation to the top (docs/state-rules.md, "Messages: list order"), and the search field
/// stays a capsule through the app leaving and coming back, focus and typing (it drew square
/// once until the app came back; owner, 2026-12-09). Debug builds.
///
/// With `PLAIN_CAPTURE=1`, `testCaptureArrival` takes shots as fast as it can through the move
/// at a quarter speed: its shots are the frame strip.
@MainActor
final class MessagesListOrderTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    /// Noor's conversation is the last row; after a chat is opened and left, her "Home safe"
    /// arrives and the row moves to the top, saying it.
    func testAnIncomingMessageMovesItsConversationToTheTop() throws {
        let app = launch()
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30), "Messages opens on its list")
        let firstBefore = topRow(in: app)
        XCTAssertFalse(firstBefore?.label.hasPrefix("Noor Haddad") ?? true, "Noor is not on top before: \(firstBefore?.label ?? "-")")
        try startArrival(app)
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, !(topRow(in: app)?.label.hasPrefix("Noor Haddad") ?? false) { pause(0.25) }
        let top = try XCTUnwrap(topRow(in: app), "a row")
        XCTAssertTrue(top.label.hasPrefix("Noor Haddad"), "Noor's conversation leads: \(top.label)")
        XCTAssertTrue(top.label.contains("Home safe"), "the row says her message: \(top.label)")
    }

    /// A list taller than the screen scrolls, and its last chat comes fully into view, at the
    /// open and after a chat is opened and left (b97 on the Duo's outer screen: the list stood
    /// still and its last chats could not be reached; owner, 2026-12-17).
    func testALongListScrollsToItsLastChat() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "crowd", "-PlainMessagesOpen", "list"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30), "Messages opens on its list")
        pause(1)
        assertScrollsToTheEnd(app, "at the open")
        let row = try XCTUnwrap(topRow(in: app), "a row to open")
        row.tap()
        let back = app.buttons["chat.back"].firstMatch
        XCTAssertTrue(back.waitFor(timeout: 15), "the conversation opens")
        back.tap()
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 15), "back on the list")
        pause(1)
        assertScrollsToTheEnd(app, "after a chat")
    }

    /// The search field's corners are the paper behind it, not the field's fill, at the open,
    /// after the app leaves and comes back, focused, with text, and cleared.
    func testTheSearchFieldStaysACapsule() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "list"]
        app.launch()
        let field = app.descendants(matching: .any)["messages.search"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 30), "the search field")
        pause(1)
        assertCapsule(field, "at the open")
        leaveAppAndReturn(app, away: 1.5)
        XCTAssertTrue(field.waitFor(timeout: 10), "back")
        pause(1)
        assertCapsule(field, "after coming back")
        field.tap()
        pause(0.8)
        assertCapsule(field, "focused")
        field.typeText("zz")
        pause(0.5)
        assertCapsule(field, "with text")
        field.typeText(XCUIKeyboardKey.delete.rawValue + XCUIKeyboardKey.delete.rawValue)
        pause(0.5)
        assertCapsule(field, "cleared")
    }

    /// The matrix's shots: the list before and after Noor's message, and its search field
    /// focused with text.
    func testCaptureList() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = launch()
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30), "Messages opens on its list")
        pause(1.5)
        shot("order-before")
        try startArrival(app)
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, !(topRow(in: app)?.label.hasPrefix("Noor Haddad") ?? false) { pause(0.25) }
        pause(1)
        shot("order-after")
        let field = app.descendants(matching: .any)["messages.search"].firstMatch
        field.tap()
        field.typeText("No")
        pause(1)
        shot("order-search")
    }

    /// The move at a quarter speed, shot after shot.
    func testCaptureArrival() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        // On a timer, no taps: under Reduce Motion a tap waited a minute for the app to idle and
        // the message came before the first shot (2026-12-09). Nothing asserts the order before.
        let app = launch(["-PlainAnimationSpeed", "0.25", "-PlainMessagesArrivalAfter", "10"])
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30), "Messages opens on its list")
        // Shot after shot, with no query between them (a query takes longer than the move): the
        // opening settles until two shots in a row are the same; the next change is Noor's row.
        // The two shots before it, then 24 more.
        let start = Date()
        var before: [XCUIScreenshot] = [], after: [XCUIScreenshot] = []
        var last: Data?
        var still = 0, moved = false
        while Date().timeIntervalSince(start) < 30, after.count < 24 {
            let shot = XCUIScreen.main.screenshot()
            // The list below the status bar: its clock changes on its own.
            let data = Self.belowStatusBar(shot)
            let changed = last.map { $0 != data } ?? false
            // Still once the opening was seen to move (or had time to end before the first shot).
            let settled = still >= 2 && (moved || Date().timeIntervalSince(start) > 1.5)
            if !after.isEmpty {
                after.append(shot)
            } else if !settled {
                moved = moved || changed
                still = changed || last == nil ? 0 : still + 1
                before = Array((before + [shot]).suffix(2))
            } else if changed {
                after.append(shot)
            } else {
                before = Array((before + [shot]).suffix(2))
            }
            last = data
        }
        for (index, shot) in (before + after).enumerated() {
            let attachment = XCTAttachment(screenshot: shot)
            attachment.name = String(format: "arrival-%02d", index)
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        XCTAssertFalse(after.isEmpty, "the list changed")
        XCTAssertTrue(topRow(in: app)?.label.hasPrefix("Noor Haddad") ?? false, "the change was Noor's row moving up")
    }

    // MARK: Helpers

    /// A shot's pixels below the status bar (the top tenth), to compare shots by.
    private static func belowStatusBar(_ shot: XCUIScreenshot) -> Data {
        guard let image = shot.image.cgImage else { return shot.pngRepresentation }
        // Drawn small: a quarter of the width is enough to see a row move, and quick.
        let width = image.width / 4, height = image.height / 4, top = height / 10
        var bytes = [UInt8](repeating: 0, count: width * (height - top) * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height - top, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            // The context's origin is its bottom left: the image's top tenth falls above it.
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? Data(bytes) : shot.pngRepresentation
    }

    /// Opens the top conversation and comes back: the fixture plays Noor's message after that,
    /// so the test has seen the order before it whatever the launch took.
    private func startArrival(_ app: XCUIApplication, waitForList: Bool = true) throws {
        let row = try XCTUnwrap(topRow(in: app), "a row to open")
        row.tap()
        let back = app.buttons["chat.back"].firstMatch
        XCTAssertTrue(back.waitFor(timeout: 15), "the conversation opens")
        back.tap()
        guard waitForList else { return }
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 15), "back on the list")
    }

    private func launch(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "arrival", "-PlainMessagesOpen", "list"] + extra
        app.launch()
        return app
    }

    /// Swipes the list up until its bottom row stops changing: the rows moved, and the last one
    /// ends inside the window, whole and hittable.
    private func assertScrollsToTheEnd(_ app: XCUIApplication, _ when: String, file: StaticString = #filePath, line: UInt = #line) {
        let list = app.descendants(matching: .any)["messages.rows"].firstMatch
        XCTAssertTrue(list.waitFor(timeout: 10), "the rows \(when)", file: file, line: line)
        let window = app.windows.firstMatch.frame
        let firstTop = topRow(in: app)?.label
        var last = bottomRow(in: app)?.label
        XCTAssertGreaterThan(bottomRow(in: app)?.frame.maxY ?? 0, window.maxY - 1,
                             "the list is taller than the window \(when)", file: file, line: line)
        for _ in 0..<12 {
            list.swipeUp(velocity: .fast)
            pause(0.8)
            let now = bottomRow(in: app)?.label
            if now == last { break }
            last = now
        }
        XCTAssertNotEqual(topRow(in: app)?.label, firstTop, "the list scrolled \(when)", file: file, line: line)
        let bottom = bottomRow(in: app)
        XCTAssertNotNil(bottom, "a last row \(when)", file: file, line: line)
        if let bottom {
            XCTAssertLessThanOrEqual(bottom.frame.maxY, window.maxY + 0.5, "the last chat is whole on screen \(when): \(bottom.frame) in \(window)", file: file, line: line)
            XCTAssertTrue(bottom.isHittable, "the last chat can be tapped \(when)", file: file, line: line)
        }
        list.swipeDown(velocity: .fast)
        list.swipeDown(velocity: .fast)
        pause(0.8)
    }

    /// The lowest conversation row on screen.
    private func bottomRow(in app: XCUIApplication) -> XCUIElement? {
        let rows = app.descendants(matching: .any).matching(identifier: "messages.row").allElementsBoundByIndex
        return rows.filter { $0.exists && !$0.frame.isEmpty }.max { $0.frame.maxY < $1.frame.maxY }
    }

    /// The topmost conversation row on screen.
    private func topRow(in app: XCUIApplication) -> XCUIElement? {
        let rows = app.descendants(matching: .any).matching(identifier: "messages.row").allElementsBoundByIndex
        return rows.filter { $0.exists && !$0.frame.isEmpty }.min { $0.frame.minY < $1.frame.minY }
    }

    /// A capsule's corner pixel shows what is behind the field; a square field's shows its fill.
    private func assertCapsule(_ field: XCUIElement, _ when: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let image = field.screenshot().image.cgImage, image.width > 8, image.height > 8,
              let corner = pixel(image, x: 1, y: 1), let fill = pixel(image, x: image.width / 2, y: 2) else {
            return XCTFail("no picture of the field \(when)", file: file, line: line)
        }
        let distance = zip(corner, fill).map { abs(Int($0) - Int($1)) }.reduce(0, +)
        XCTAssertGreaterThan(distance, 6, "the corner is the field's fill \(when): corner \(corner), fill \(fill)", file: file, line: line)
    }

    private func pixel(_ image: CGImage, x: Int, y: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
            return true
        }
        return drawn ? Array(bytes.prefix(3)) : nil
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
