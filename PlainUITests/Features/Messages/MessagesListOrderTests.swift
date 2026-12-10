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

    /// Noor's conversation is the last row; eight seconds in, her "Home safe" arrives and the row
    /// moves to the top, saying it.
    func testAnIncomingMessageMovesItsConversationToTheTop() throws {
        let app = launch()
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30), "Messages opens on its list")
        let firstBefore = topRow(in: app)
        XCTAssertFalse(firstBefore?.label.hasPrefix("Noor Haddad") ?? true, "Noor is not on top before: \(firstBefore?.label ?? "-")")
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, !(topRow(in: app)?.label.hasPrefix("Noor Haddad") ?? false) { pause(0.25) }
        let top = try XCTUnwrap(topRow(in: app), "a row")
        XCTAssertTrue(top.label.hasPrefix("Noor Haddad"), "Noor's conversation leads: \(top.label)")
        XCTAssertTrue(top.label.contains("Home safe"), "the row says her message: \(top.label)")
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
        XCUIDevice.shared.press(.home)
        pause(1.5)
        app.activate()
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
        let app = launch(["-PlainAnimationSpeed", "0.25"])
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30), "Messages opens on its list")
        // Shots from the list's first draw until two seconds after Noor's row leads.
        let start = Date()
        var index = 0, led: Date?
        while Date().timeIntervalSince(start) < 30 {
            shot(String(format: "arrival-%02d", index))
            index += 1
            if led == nil, index % 4 == 0, topRow(in: app)?.label.hasPrefix("Noor Haddad") == true { led = Date() }
            if let led, Date().timeIntervalSince(led) > 2 { break }
        }
    }

    // MARK: Helpers

    private func launch(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "arrival", "-PlainMessagesOpen", "list"] + extra
        app.launch()
        return app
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
