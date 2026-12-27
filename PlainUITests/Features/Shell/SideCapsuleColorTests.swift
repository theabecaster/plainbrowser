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

    /// A private tab's capsule is dark with light glyphs, as the pill, in the light app too. It turns with
    /// the column both ways, and is the regular one again while Messages covers the column. The light app
    /// tells the two apart; in the dark one both are dark, and this only sees that it stays so.
    func testThePrivateCapsuleIsDark() throws {
        let server = try startTestServer()
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "empty", "-PlainOpen", "http://" + server.address("/a")]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen(timeout: 15))
        let narrow = app.windows.firstMatch.frame.width < 600
        try XCTSkipUnless(narrow && !app.chromeOnTop && !app.hasPhoneBar(), "needs the Duo's outer screen")
        app.waitForPage("Page A")
        let messages = app.buttons["bar.messages"].firstMatch, button = app.buttons["newTab"].firstMatch
        XCTAssertTrue(button.waitFor(timeout: 5))
        pause(1)
        // The place New Tab stands: read from the window, so it can be read while the bar is away too.
        let place = button.frame
        let isDay = light(of: app, in: place, at: 0.5) > 0.5
        func isRegular() -> Bool { (light(of: app, in: place, at: 0.5) > 0.5) == isDay }
        func isDark() -> Bool { light(of: app, in: place, at: 0.5) < 0.35 && light(of: app, in: place, at: 0.995) > 0.8 }
        attachEveryScreen("side-capsule-1-regular")

        app.pickInTabsMenu("menu.newPrivateTab")
        app.submit("http://" + server.address("/titled1"))
        XCTAssertTrue(waitUntil(timeout: 5) { isDark() }, "dark, with light glyphs")
        attachEveryScreen("side-capsule-2-private")

        messages.tap()
        XCTAssertTrue(waitUntil(timeout: 5) { isRegular() }, "regular over Messages' paper")
        attachEveryScreen("side-capsule-3-messages")
        messages.tap()
        XCTAssertTrue(waitUntil(timeout: 5) { isDark() }, "dark again beside the private page")

        app.buttons["more"].firstMatch.tap()
        let leave = app.buttons["more.leavePrivate"].firstMatch
        XCTAssertTrue(leave.waitFor(timeout: 5))
        leave.tap()
        // Leaving opens a tab with its search: the keyboard would stand where the button is.
        XCTAssertTrue(app.textFields["searchField"].firstMatch.waitFor(timeout: 5))
        app.closeSearchSheet()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertTrue(waitUntil(timeout: 5) { isRegular() }, "regular again")
        attachEveryScreen("side-capsule-4-left")
        app.terminate()
    }

    /// The bar is made anew by a fold: its capsule has the mode the phone was folded in, both ways.
    /// Only where the job folds the Duo (`TEST_RUNNER_PLAIN_DUO_STEPS=1`, as `DuoReturnLayoutTests`).
    func testTheCapsuleHasTheModeAfterAFold() throws {
        try XCTSkipUnless(isDuoDevice && ProcessInfo.processInfo.environment["PLAIN_DUO_STEPS"] == "1", "the Duo, folded by the job through Device Hub")
        let server = try startTestServer()
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainOpen", "http://" + server.address("/a")]
        app.launch()
        app.waitForPage("Page A")
        let button = app.buttons["newTab"].firstMatch
        XCTAssertTrue(button.waitFor(timeout: 5))
        pause(1)
        let place = button.frame
        let isDay = light(of: app, in: place, at: 0.5) > 0.5
        func fold(_ step: Int, _ state: String) {
            print("DUOSTEP \(step) \(state)")
            let opens = state == "O"
            XCTAssertTrue(waitUntil(timeout: 40) { (app.windows.firstMatch.frame.width > 600) == opens }, "step \(step): \(opens ? "open" : "closed")")
            if !opens { XCTAssertTrue(waitUntil(timeout: 10) { button.exists && button.frame == place }, "step \(step): the bar is back") }
            pause(2)
        }

        fold(1, "O")
        app.pickInTabsMenu("menu.newPrivateTab")
        app.submit("http://" + server.address("/titled1"))
        app.waitForPage("Titled 1")
        fold(2, "C")
        XCTAssertTrue(waitUntil(timeout: 5) { light(of: app, in: place, at: 0.5) < 0.35 && light(of: app, in: place, at: 0.995) > 0.8 }, "dark with light glyphs after a fold in private")
        attachEveryScreen("side-capsule-5-folded-private")

        fold(3, "O")
        app.buttons["more"].firstMatch.tap()
        let leave = app.buttons["more.leavePrivate"].firstMatch
        // More opens as a list that grows here: a tap while it still moves does not reach the row.
        XCTAssertTrue(leave.waitFor(timeout: 5) && leave.waitForStableFrame())
        attachEveryScreen("side-capsule-more-open")
        leave.tap()
        XCTAssertTrue(app.textFields["searchField"].firstMatch.waitFor(timeout: 5), "out of private, in a new tab's search")
        app.closeSearchSheet()
        fold(4, "C")
        XCTAssertTrue(waitUntil(timeout: 5) { (light(of: app, in: place, at: 0.5) > 0.5) == isDay }, "regular after a fold out of private")
        attachEveryScreen("side-capsule-6-folded-regular")
        app.terminate()
    }

    /// The light at a place of the window's picture, 0 to 1. At 0.5 its middle pixel by light, the ground
    /// behind a glyph; near 1 its brightest, a light glyph on a dark ground.
    private func light(of app: XCUIApplication, in frame: CGRect, at share: Double) -> Double {
        let window = app.windows.firstMatch
        guard let image = window.screenshot().image.cgImage, window.frame.width > 0 else { return .nan }
        let scale = CGFloat(image.width) / window.frame.width
        let place = frame.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
        guard let cut = image.cropping(to: place) else { return .nan }
        let bytes = Self.pixels(of: cut)
        let lights = stride(from: 0, to: bytes.count, by: 4)
            .map { 0.2126 * Double(bytes[$0]) + 0.7152 * Double(bytes[$0 + 1]) + 0.0722 * Double(bytes[$0 + 2]) }.sorted()
        return lights.isEmpty ? .nan : lights[Int(Double(lights.count - 1) * share)] / 255
    }

    /// How much of the button's picture is a strong blue. The bar's paper, its glass and a black
    /// glyph have none.
    static func blueShare(of button: XCUIElement) -> Double {
        guard let image = button.screenshot().image.cgImage else { return 1 }
        let bytes = pixels(of: image)
        guard !bytes.isEmpty else { return 1 }
        let blue = stride(from: 0, to: bytes.count, by: 4).count { Int(bytes[$0 + 2]) - Int(bytes[$0]) > 100 }
        return Double(blue) / Double(bytes.count / 4)
    }

    /// A picture's bytes, four a pixel.
    private static func pixels(of image: CGImage) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = CGContext(
            data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return bytes
    }
}
