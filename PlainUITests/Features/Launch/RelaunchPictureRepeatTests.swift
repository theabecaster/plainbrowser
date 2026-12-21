#if DEBUG
import XCTest

/// Whether the last page's picture survives a leave and a relaunch (fix-relaunch-white: on the Duo
/// one run had none). Ten times: leave the page, give the save its 3 s, end the app, relaunch, and
/// read what the app says it did (Debug: the picture's value, `LaunchDiagnostics`): the save's
/// steps (snapshot, written, published, background work ended), whether the file was there,
/// whether it decoded within the first frame's 40 ms or later, and the first frame's colour.
@MainActor
final class RelaunchPictureRepeatTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ arguments: [String]) throws -> XCUIApplication {
        continueAfterFailure = true
        if server == nil { server = try startTestServer() }
        let app = XCUIApplication.introSeen()
        app.launchArguments += arguments
        app.launch()
        return app
    }

    /// Ten rounds in two tests of five (a UI test has a 2 minute allowance).
    func testTheLastPagesPictureComesBackRounds1To5() throws { try rounds(1...5) }
    func testTheLastPagesPictureComesBackRounds6To10() throws { try rounds(6...10) }

    private func rounds(_ numbers: ClosedRange<Int>) throws {
        var app = try launch(["-PlainTestStore", "-PlainResetStore"])
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        if !field.hasKeyboardFocus { app.buttons["addressPill"].tap() }
        field.typeText(server.address("/launch-slow") + "\n")
        app.waitForPage("Launch Page")
        var missing = 0
        for round in numbers {
            XCUIApplication.leaveForAnotherApp()
            pause(3)
            app.terminate()
            app = try launch(["-PlainTestStore"])
            // The page answers 5 s late after the first time: in the first second the screen
            // shows the picture (it may come a little late, over the paper) or nothing.
            let picture = app.otherElements["launchPicture"]
            var blue = false
            let start = Date()
            while Date().timeIntervalSince(start) < 1, !blue {
                blue = isColoured(XCUIScreen.main.screenshot()) && picture.exists
                if !blue { pause(0.15) }
            }
            let value = picture.waitFor(timeout: 2) ? ((picture.value as? String) ?? "") : "no cover element"
            pause(1)
            let later = picture.exists ? ((picture.value as? String) ?? "") : "gone"
            print("PICTURE round=\(round) firstFrameColoured=\(blue) value=[\(value)] later=[\(later)]")
            if !blue { missing += 1 }
            app.waitForPage("Launch Page", timeout: 15)
        }
        print("PICTURE missing=\(missing)/\(numbers.count) rounds \(numbers)")
        XCTAssertEqual(missing, 0, "the last page's picture is on the first frame every time")
    }

    private func isColoured(_ shot: XCUIScreenshot) -> Bool {
        guard let image = shot.image.cgImage,
              let pixel = image.cropping(to: CGRect(x: image.width / 3, y: image.height / 10, width: 1, height: 1)) else { return false }
        var rgba = [UInt8](repeating: 0, count: 4)
        let context = CGContext(
            data: &rgba, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        context?.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return Int(rgba.prefix(3).max()!) - Int(rgba.prefix(3).min()!) > 40
    }
}
#endif
