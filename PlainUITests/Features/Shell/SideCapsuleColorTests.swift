import XCTest

/// The Duo's outer screen: every button of the system's side bar is drawn in one color. A link that
/// opened Plain left Tabs and New Tab in the system's blue beside a black Messages and More
/// (2026-12-23): Tabs came into the bar while the system still drew its first buttons.
@MainActor
final class SideCapsuleColorTests: XCTestCase {
    func testALinkThatOpensPlainLeavesNoBlueButton() throws {
        let server = try startTestServer()
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainOpen", "http://" + server.address("/a")]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen(timeout: 15))
        let narrow = app.windows.firstMatch.frame.width < 600
        try XCTSkipUnless(narrow && !app.chromeOnTop && !app.hasPhoneBar(), "needs the Duo's outer screen")
        app.waitForPage("Page A")
        for id in ["bar.messages", "tabs", "newTab", "more"] {
            let button = app.buttons[id].firstMatch
            XCTAssertTrue(button.waitFor(timeout: 5), "\(id) is in the bar")
            // Black fades in with the bar; the blue never left by itself.
            XCTAssertTrue(waitUntil(timeout: 5) { Self.blueShare(of: button) == 0 }, "\(id) is drawn like its neighbours")
        }
        attachEveryScreen("side-capsule")
        app.terminate()
    }

    /// How much of the button's picture is a strong blue. The bar's paper, its glass and a black
    /// glyph have none.
    static func blueShare(of button: XCUIElement) -> Double {
        guard let image = button.screenshot().image.cgImage else { return 1 }
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = CGContext(
            data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let blue = stride(from: 0, to: bytes.count, by: 4).count { Int(bytes[$0 + 2]) - Int(bytes[$0]) > 100 }
        return Double(blue) / Double(max(1, image.width * image.height))
    }
}
