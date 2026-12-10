import XCTest

/// What Plain opens to (docs/state-rules.md, "Launch and return"): the last tab from the first
/// screen, search when there is no tab, and a fresh search over the last tab after a long time
/// away (`-PlainAwayOffset` runs the rules' clock ahead). Relaunches use the test store.
@MainActor
final class LaunchTests: XCTestCase {
    private var server: TestServer!
    /// Five hours: past `FixedChoices.freshSearchAfter` (4 hours).
    private static let longAway = ["-PlainAwayOffset", "18000"]

    private func launch(_ arguments: [String]) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil {
            server = try startTestServer()
        }
        let app = XCUIApplication.introSeen()
        app.launchArguments += arguments
        app.launch()
        return app
    }

    private func address(_ path: String) -> String {
        "http://" + server.address(path)
    }

    private func type(_ app: XCUIApplication, _ path: String) {
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        if !field.hasKeyboardFocus { app.buttons["addressPill"].tap() }
        field.typeText(server.address(path) + "\n")
    }

    /// Opens the strong-colored page in a fresh test store, leaves the app (which remembers the
    /// page and its picture) and ends it.
    private func leaveWithLaunchPage() throws {
        let app = try launch(["-PlainTestStore", "-PlainResetStore"])
        type(app, "/a")
        app.waitForPage("Page A")
        app.buttons["tabs"].press(forDuration: 1)
        let newTab = app.buttons["menu.newTab"]
        XCTAssertTrue(newTab.waitFor(timeout: 3))
        newTab.tap()
        type(app, "/launch")
        app.waitForPage("Launch Page")
        keep(XCUIScreen.main.screenshot(), "left on")
        XCUIApplication.leaveForAnotherApp()
        // The picture has up to 2 s to come back, then is encoded and written.
        pause(3)
        app.terminate()
    }

    /// The screenshot's color a tenth of the way down at a third of the width, where the page
    /// shows and no chrome sits (above the open search sheet, clear of the status items).
    private func pageColor(_ screenshot: XCUIScreenshot) -> (red: CGFloat, green: CGFloat, blue: CGFloat) {
        guard let image = screenshot.image.cgImage,
              let pixel = image.cropping(to: CGRect(x: image.width / 3, y: image.height / 10, width: 1, height: 1)) else {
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

    /// The screen once `isRight` holds for its page color, looking every half second for at most
    /// `webKitWait`; the first screenshot is kept as "first screen" either way. `launch()` returns
    /// once the app idles, and on a slow host that is long after the first frame: 18 s on the
    /// hosted runners (2026-12-10), past the 3 s the last tab's picture stays up even while the
    /// saved session is still being read (docs/decisions.md, "Open to the last tab"). Then the
    /// screen shows the restored page only once it has loaded, so one look at that moment read
    /// paper. On a test Mac the first look is the answer.
    private func screen(
        until isRight: ((red: CGFloat, green: CGFloat, blue: CGFloat)) -> Bool
    ) -> (red: CGFloat, green: CGFloat, blue: CGFloat) {
        var shot = XCUIScreen.main.screenshot()
        keep(shot, "first screen")
        var color = pageColor(shot)
        let found = isRight(color) || waitUntil(timeout: webKitWait) {
            shot = XCUIScreen.main.screenshot()
            color = pageColor(shot)
            return isRight(color)
        }
        if found { keep(shot, "page shown") }
        return color
    }

    /// How the last tab's saved picture came on screen at launch, as the app reports it on the
    /// isolation marker once it is there: `picture` (there for the first frame) or `late` (faded
    /// in once decoded); nil when it never was. The first screen itself, which no screenshot
    /// after `launch()` can see on a slow host.
    private func launchPicture(of app: XCUIApplication) -> String? {
        let shown = NSPredicate(
            format: "identifier == %@ AND value CONTAINS %@", IsolatedApplication.markerIdentifier, "first:"
        )
        let marker = app.descendants(matching: .any).matching(shown).firstMatch
        guard marker.waitFor(timeout: 10), let value = marker.value as? String,
              let range = value.range(of: #"first:\w+"#, options: .regularExpression) else { return nil }
        return String(value[range].dropFirst(6))
    }

    private func keep(_ screenshot: XCUIScreenshot, _ name: String) {
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testRelaunchWithTabsShowsTheLastTabOnTheFirstScreen() throws {
        try leaveWithLaunchPage()
        let app = try launch(["-PlainTestStore"])
        // The last tab's saved picture came on screen (for the first frame, or faded in the moment
        // it was decoded: `showLaunchPicture`), never bare paper.
        let shown = launchPicture(of: app)
        XCTAssertTrue(shown == "picture" || shown == "late", "the last tab's picture is on screen: \(shown ?? "never")")
        // After launch: the last tab's page (blue: its picture, then the live page), never paper.
        let color = screen { $0.blue > 0.8 && $0.red < 0.4 }
        XCTAssertTrue(color.blue > 0.8 && color.red < 0.4, "the screen shows the last tab's page, not paper: \(color)")
        XCTAssertFalse(app.keyboards.firstMatch.exists, "the last tab opens with the bar resting, no keyboard")
        let pill = app.buttons["addressPill"]
        XCTAssertTrue(pill.waitFor(timeout: 2))
        XCTAssertEqual(pill.value as? String, address("/launch"))
        // The live page takes over, still with no keyboard, and the other tab is a swipe away.
        app.waitForPage("Launch Page")
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        pill.swipeRight(velocity: .fast)
        app.waitForPage("Page A")
        keep(XCUIScreen.main.screenshot(), "live page")
    }

    func testRelaunchWithNoTabsOpensSearch() throws {
        var app = try launch(["-PlainTestStore", "-PlainResetStore"])
        type(app, "/a")
        app.waitForPage("Page A")
        app.buttons["tabs"].press(forDuration: 1)
        let close = app.buttons["menu.closeTab"]
        XCTAssertTrue(close.waitFor(timeout: 3))
        close.tap()
        XCUIApplication.leaveForAnotherApp()
        // The app saves its tabs on leaving; nothing shows that from outside.
        pause(2)
        app.terminate()

        app = try launch(["-PlainTestStore"])
        keep(XCUIScreen.main.screenshot(), "first screen")
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5), "no tab: search with the keyboard up")
        XCTAssertTrue(field.hasKeyboardFocus)
    }

    func testLongAwayOpensSearchOverTheLastTab() throws {
        try leaveWithLaunchPage()
        let app = try launch(["-PlainTestStore"] + Self.longAway)
        let shown = launchPicture(of: app)
        XCTAssertTrue(shown == "picture" || shown == "late", "the last tab's picture is behind the search: \(shown ?? "never")")
        // The page shows above the sheet: dimmed, but clearly blue.
        let color = screen { $0.blue > $0.red + 0.1 }
        XCTAssertTrue(color.blue > color.red + 0.1, "the last tab shows behind the search: \(color)")
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5), "a fresh search, keyboard up")
        XCTAssertTrue(field.hasKeyboardFocus)
        XCTAssertFalse((field.value as? String ?? "").contains("/launch"), "the fresh search starts empty")

        // A swipe down goes back to the tab, as it was.
        app.otherElements["searchCard"].waitForStableFrame()
        app.otherElements["searchCard"].swipeDown()
        let gone = NSPredicate { _, _ in !app.keyboards.firstMatch.exists }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: gone, object: nil)], timeout: 3), .completed)
        app.waitForPage("Launch Page")
        XCTAssertEqual(app.buttons["addressPill"].value as? String, address("/launch"))
        keep(XCUIScreen.main.screenshot(), "back on the tab")
    }

    func testReturnAfterALongTimeOpensAFreshSearchThatOpensANewTab() throws {
        let app = try launch(["-PlainTestStore", "-PlainResetStore"] + Self.longAway)
        type(app, "/launch")
        app.waitForPage("Launch Page")
        XCUIApplication.leaveForAnotherApp()
        app.waitForBackground()
        app.activate()

        let field = app.textFields["searchField"]
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5), "back after a long time: a fresh search")
        XCTAssertTrue(field.hasKeyboardFocus)
        keep(XCUIScreen.main.screenshot(), "fresh search on return")
        // A search from it opens a new tab; the page the user came back to stays.
        field.typeText(server.address("/c") + "\n")
        app.waitForPage("Page C")
        let tabs = app.buttons["tabs"]
        XCTAssertTrue(tabs.waitFor(timeout: 3))
        XCTAssertEqual(tabs.value as? String, "2 tabs")
    }

}
