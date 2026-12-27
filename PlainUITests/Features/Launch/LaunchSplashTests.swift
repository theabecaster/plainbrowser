import XCTest

/// The launch splash (docs/state-rules.md, "Launch splash"): a cold launch shows the chosen icon's
/// world and dives through the P into the app, which is whole and takes touches underneath.
/// An isolated run plays it only with `-PlainSplash`. When it has ended, the app's window carries
/// an element (`plainLaunchSplash`) whose value says how: "metal" (the GPU dive), "iris" (Core
/// Animation), "handed" (a first run: the
/// intro has the mark), "crossfade" (Reduce Motion), "skipped" (a touch, a link) or "left", then who
/// whether the mark rose out of its imprint ("imprint", "imprint missed") and who
/// drew the fold that every splash plays after it ("fold gpu", "fold ca") or "fold missed" (its
/// pictures were not drawn by the first frame, which never waits for them on a normal launch).
@MainActor
final class LaunchSplashTests: XCTestCase {
    private var server: TestServer!

    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(_ arguments: [String] = [], splash: Bool = true) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += (splash ? ["-PlainSplash"] : []) + arguments
        app.launch()
        return app
    }

    /// How the splash ended, once it has.
    private func ending(_ app: XCUIApplication, within timeout: TimeInterval = 8, file: StaticString = #filePath, line: UInt = #line) -> String {
        let report = app.descendants(matching: .any).matching(identifier: "plainLaunchSplash").firstMatch
        XCTAssertTrue(report.waitFor(timeout: timeout), "the splash did not end", file: file, line: line)
        let value = report.value as? String ?? ""
        let note = XCTAttachment(string: value)
        note.name = "splash report"
        note.lifetime = .keepAlways
        add(note)
        return value
    }

    private func keep(_ screenshot: XCUIScreenshot, _ name: String) {
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// A pixel of the screenshot, at a place given in fractions of its size.
    private func color(_ screenshot: XCUIScreenshot, x: CGFloat, y: CGFloat) -> (red: CGFloat, green: CGFloat, blue: CGFloat) {
        guard let image = screenshot.image.cgImage,
              let pixel = image.cropping(to: CGRect(x: CGFloat(image.width) * x, y: CGFloat(image.height) * y, width: 1, height: 1)) else {
            return (0, 0, 0)
        }
        var rgba = [UInt8](repeating: 0, count: 4)
        let context = CGContext(
            data: &rgba, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        context?.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (CGFloat(rgba[0]) / 255, CGFloat(rgba[1]) / 255, CGFloat(rgba[2]) / 255)
    }

    /// Every splash turns the P's corner over before the dive (owner, 2026-12-07), not only the
    /// first run's. A normal launch's first frame never waits for the fold's pictures, so on a
    /// loaded test Mac they may miss it ("fold missed": the dive alone); a splash that was not
    /// to fold says nothing of a fold. The frame strips show the fold itself.
    private func assertFolded(_ how: String, needsImprint: Bool = false, file: StaticString = #filePath, line: UInt = #line) {
        // Before the fold the mark comes out of the paper, unless a picture was late for the first frame.
        // "imprint missed": it opened with the mark, as a normal launch may on a loaded test Mac.
        let parts = how.components(separatedBy: "; ")
        XCTAssertTrue(parts.contains("imprint") || (!needsImprint && parts.contains("imprint missed")) || how.contains("fold missed"),
                      "the splash did not open with the imprint: \(how)", file: file, line: line)
        XCTAssertTrue(how.contains("fold gpu") || how.contains("fold ca") || how.contains("fold missed"),
                      "the splash was not to fold: \(how)", file: file, line: line)
        if how.contains("fold missed") {
            let note = XCTAttachment(string: "fold missed: its pictures were late for the first frame")
            note.lifetime = .keepAlways
            add(note)
        }
    }

    // MARK: The dive

    /// No tab: the dive ends on the focused search field with the keyboard up.
    func testColdLaunchWithNoTabsDivesIntoSearch() {
        let app = launch()
        let how = ending(app)
        XCTAssertTrue(how.hasPrefix("metal") || how.hasPrefix("iris"), "the dive did not run to its end: \(how)")
        assertFolded(how)
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5), "no tab: search with the keyboard up")
        XCTAssertTrue(field.hasKeyboardFocus)
        keep(XCUIScreen.main.screenshot(), "after the dive")
    }

    /// A last tab: the dive opens onto its page, the bar resting.
    func testColdLaunchWithTabsDivesIntoTheLastTab() throws {
        server = try startTestServer()
        var app = launch(["-PlainTestStore", "-PlainResetStore"], splash: false)
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.typeText(server.address("/launch") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Launch Page"].waitFor(timeout: 10))
        XCUIApplication.leaveForAnotherApp()
        // The app saves its tabs and launch picture on leaving; nothing shows that from outside.
        pause(3)
        app.terminate()

        app = launch(["-PlainTestStore"])
        let how = ending(app)
        XCTAssertTrue(how.hasPrefix("metal") || how.hasPrefix("iris"), "the dive did not run to its end: \(how)")
        assertFolded(how)
        XCTAssertFalse(app.keyboards.firstMatch.exists, "the last tab opens with the bar resting, no keyboard")
        XCTAssertEqual(app.buttons["addressPill"].addressShown, "http://" + server.address("/launch"))
        XCTAssertTrue(app.webViews.staticTexts["Launch Page"].waitFor(timeout: 10))
        keep(XCUIScreen.main.screenshot(), "after the dive")
    }

    #if DEBUG
    /// Each icon's world, held on screen: its field at the screen's edge, and the same mark in
    /// the middle of every one.
    func testTheSplashIsTheChosenIconsWorld() {
        // The field a quarter down the left edge: Dawn's lagoon, Night's deep blue, Coral, Paper.
        let fields: [(String, (CGFloat, CGFloat, CGFloat) -> Bool)] = [
            ("Dawn", { r, g, b in g > 0.6 && b > 0.6 && r < 0.75 }),
            ("Night", { r, g, b in r < 0.3 && g < 0.4 && b < 0.6 }),
            ("Coral", { r, g, b in r > 0.85 && g > 0.35 && g < 0.85 && b < 0.8 }),
            ("Paper", { r, g, b in r > 0.9 && g > 0.85 && b > 0.75 }),
        ]
        for (icon, matches) in fields {
            let app = launch(["-PlainSplashIcon", icon, "-PlainSplashHold", "10"])
            // The system's fade from the launch screen takes a moment (longer on a loaded simulator).
            var shot = XCUIScreen.main.screenshot()
            var field = color(shot, x: 0.04, y: 0.25)
            let deadline = Date().addingTimeInterval(6)
            while !matches(field.red, field.green, field.blue), Date() < deadline {
                // The loop polls the screen's pixels: the colour is only in a screenshot.
                pause(0.3)
                shot = XCUIScreen.main.screenshot()
                field = color(shot, x: 0.04, y: 0.25)
            }
            // The splash settles before its colour is read (a screenshot, not an element).
            pause(0.4)
            shot = XCUIScreen.main.screenshot()
            field = color(shot, x: 0.04, y: 0.25)
            keep(shot, "splash \(icon)")
            XCTAssertTrue(matches(field.red, field.green, field.blue), "\(icon)'s field: \(field)")
            // The app is whole underneath: the search field is there while the splash is up.
            XCTAssertTrue(app.textFields["searchField"].exists, "\(icon): the app is not under the splash")
            app.terminate()
        }
    }

    /// Core Animation's iris, when the GPU dive isn't ready in time.
    func testTheIrisPlaysWithoutTheRenderer() {
        let app = launch(["-PlainSplashPath", "iris"])
        XCTAssertTrue(ending(app).hasPrefix("iris"))
        XCTAssertTrue(app.textFields["searchField"].hasKeyboardFocus)
    }

    /// A touch ends the splash at once and does nothing to the app underneath.
    func testATouchEndsItAndLeavesTheAppAsItWas() {
        let app = launch(["-PlainSplashHold", "20"])
        // The held splash is up a moment before the checks; nothing on screen marks it.
        pause(1)
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "plainLaunchSplash").firstMatch.exists, "the splash ended by itself")
        // The field has focus under the splash; its keyboard waits for the splash to open.
        XCTAssertTrue(app.textFields["searchField"].hasKeyboardFocus)
        XCTAssertFalse(app.keyboards.firstMatch.exists, "the keyboard lies over the splash")
        // A tap ends the splash and is not passed on: in the middle of the screen it would fall
        // on the search sheet's empty space, which closes the search.
        app.tapInWindow(CGVector(dx: 0.5, dy: 0.5))
        XCTAssertTrue(ending(app, within: 2).hasPrefix("skipped"))
        XCTAssertTrue(app.textFields["searchField"].hasKeyboardFocus, "the tap that ended the splash acted on the app")
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 10), "the keyboard did not come once the splash ended")
    }

    /// The relief is kept from one start to the next: a debug build takes most of a second to make it, too
    /// late for the first one's first frame.
    private func keepThePictures() {
        var app = launch(["-PlainTestStore", "-PlainResetStore"], splash: false)
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
        app.terminate()
        app = launch(["-PlainTestStore"])
        _ = ending(app)
        app.terminate()
    }

    /// A touch while the mark comes up out of the paper ends the splash at once, before any fold.
    func testATouchDuringTheImprintEndsIt() {
        keepThePictures()
        // Twenty times slower: the rise starts 0.2 s after the first frame and lasts 12 s.
        let app = launch(["-PlainTestStore", "-PlainSplashSlow", "20"])
        // Nothing on screen marks the rise's start.
        pause(1)
        app.tapInWindow(CGVector(dx: 0.5, dy: 0.5))
        let how = ending(app, within: 2)
        XCTAssertTrue(how.hasPrefix("skipped; imprint;"), how)
        XCTAssertFalse(how.contains("fold gpu") || how.contains("fold ca"), "the touch came after the rise: \(how)")
        XCTAssertTrue(app.textFields["searchField"].hasKeyboardFocus, "the tap that ended the splash acted on the app")
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 10), "the keyboard did not come once the splash ended")
    }

    /// A touch while the corner turns over ends the splash at once, as it does the dive: the app
    /// underneath is untouched and the keyboard comes.
    func testATouchDuringTheFoldEndsIt() {
        keepThePictures()
        // Ten times slower: the mark rises for 6 s, then the turn lasts 3.6 s, then a 1 s beat
        // before the dive.
        let app = launch(["-PlainTestStore", "-PlainSplashSlow", "10"])
        // The turn has begun (it is chosen just before it starts); nothing on screen marks it.
        pause(8.5)
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "plainLaunchSplash").firstMatch.exists, "the splash ended by itself")
        app.tapInWindow(CGVector(dx: 0.5, dy: 0.5))
        let how = ending(app, within: 2)
        XCTAssertTrue(how.hasPrefix("skipped"), how)
        // Before the dive started, with the fold chosen: the touch came during the turn.
        XCTAssertTrue((how.contains("fold gpu") || how.contains("fold ca")) && how.contains("cut short"), "not cut short during the fold: \(how)")
        XCTAssertTrue(app.textFields["searchField"].hasKeyboardFocus, "the tap that ended the splash acted on the app")
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 10), "the keyboard did not come once the splash ended")
    }

    /// The first run: no dive. The splash's mark goes on as the intro's own.
    func testTheIntroComesAfterTheSplash() {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainShowIntro", "-PlainSplash"]
        app.launch()
        let how = ending(app)
        XCTAssertTrue(how.hasPrefix("handed"), how)
        // Its first frame waits for the pictures, the imprint too.
        assertFolded(how, needsImprint: true)
        XCTAssertTrue(app.buttons["introSkip"].waitFor(timeout: 5), "the intro is not under the splash")
    }

    /// A touch while a first run's mark comes up: the splash goes and the intro comes, its mark written.
    func testATouchOnTheFirstRunsSplashBringsTheIntro() {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainShowIntro", "-PlainSplash", "-PlainSplashHold", "20"]
        app.launch()
        // The held splash is up a moment before the touch; nothing on screen marks it.
        pause(1)
        app.tapInWindow(CGVector(dx: 0.5, dy: 0.5))
        XCTAssertTrue(ending(app, within: 2).hasPrefix("skipped"))
        XCTAssertTrue(app.buttons["introSkip"].waitFor(timeout: 5))
    }
    #endif

    // MARK: When there is none

}
