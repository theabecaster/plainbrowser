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
        // The tabs menu opened while Page A was still loading closed again as the load ended (its
        // menu is built anew then): the press waits for the load's end (pill: Reload).
        XCTAssertTrue(app.buttons["pill.reload"].waitFor(timeout: 10), "Page A has finished loading")
        app.openTabsMenu()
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

    private func keep(_ screenshot: XCUIScreenshot, _ name: String) {
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testRelaunchWithTabsShowsTheLastTabOnTheFirstScreen() throws {
        try leaveWithLaunchPage()
        let app = try launch(["-PlainTestStore"])
        // The first screen after launch returns: the page (blue), never bare paper.
        let first = XCUIScreen.main.screenshot()
        keep(first, "first screen")
        let color = pageColor(first)
        XCTAssertTrue(color.blue > 0.8 && color.red < 0.4, "the first screen shows the last tab's page, not paper: \(color)")
        XCTAssertFalse(app.keyboards.firstMatch.exists, "the last tab opens with the bar resting, no keyboard")
        let pill = app.buttons["addressPill"]
        XCTAssertTrue(pill.waitFor(timeout: 2))
        XCTAssertEqual(pill.addressShown, address("/launch"))
        // From the first frame until the live page has settled, the bar keeps the last tab's
        // address and no start screen comes up in its place (fix-launch-blank-tab: about a second
        // after the page came back, an empty tab's start screen showed, then the page again). Read
        // over the first 3 s, not from one moment.
        let start = Date()
        var wrong: [String] = []
        while Date().timeIntervalSince(start) < 3 {
            let t = String(format: "%.2f", Date().timeIntervalSince(start))
            let shown = pill.addressShown
            let empty = app.otherElements["emptyTab"]
            if empty.exists {
                wrong.append("t=\(t)s start screen \(empty.value as? String ?? "")")
                keep(XCUIScreen.main.screenshot(), "start screen at \(t)")
            } else if shown != address("/launch") {
                wrong.append("t=\(t)s bar \(shown ?? "nil")")
                keep(XCUIScreen.main.screenshot(), "bar at \(t)")
            }
            pause(0.1)
        }
        XCTAssertTrue(wrong.isEmpty, "the last tab stays on screen through the launch: \(wrong)")
        // The live page takes over, still with no keyboard, and the other tab is a swipe away.
        app.waitForPage("Launch Page")
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        pill.swipeRight(velocity: .fast)
        app.waitForPage("Page A")
        keep(XCUIScreen.main.screenshot(), "live page")
    }

    /// A relaunch over a slow network (fix-relaunch-white, b91): the page answers 5 s late. From
    /// the first frame until the live page is there, every screen shows the page, as its picture
    /// (full, or eased back past 3 s) or live: never a blank screen between them. Read from shots
    /// every quarter second, not from one picture.
    func testSlowRelaunchNeverShowsABlankPage() throws {
        // One tab is enough here: the slow page, left and ended.
        let first = try launch(["-PlainTestStore", "-PlainResetStore"])
        type(first, "/launch-slow")
        first.waitForPage("Launch Page")
        XCUIApplication.leaveForAnotherApp()
        // The picture has up to 2 s to come back, then is encoded and written.
        pause(3)
        first.terminate()
        let app = try launch(["-PlainTestStore"])
        let start = Date()
        var blank: [String] = []
        let picture = app.otherElements["launchPicture"]
        var sawPage = false
        // Until the live page (green) is on screen and the picture is gone, and a moment after.
        var after = 0
        while Date().timeIntervalSince(start) < 15, after < 4 {
            let shot = XCUIScreen.main.screenshot()
            let color = pageColor(shot)
            let t = String(format: "%.2f", Date().timeIntervalSince(start))
            print("RELAUNCH t=\(t) r=\(color.red) g=\(color.green) b=\(color.blue)")
            // The picture is blue (eased: a paler blue), the live page green; a bare ground, light
            // or dark, has no colour of its own.
            let saturation = max(color.red, color.green, color.blue) - min(color.red, color.green, color.blue)
            if saturation < 0.15 {
                blank.append("t=\(t)s \(color)")
                keep(shot, "blank at \(t)")
            }
            let green = color.green > color.blue + 0.15 && color.green > color.red + 0.15
            if green, !sawPage { keep(shot, "page at \(t)") }
            if green, !picture.exists { sawPage = true }
            if sawPage { after += 1 }
            pause(0.25)
        }
        XCTAssertTrue(sawPage, "the live page (green) arrives and the picture goes")
        XCTAssertTrue(blank.isEmpty, "never a blank page between the picture and the page: \(blank)")
        // The live page takes touches: its link-free text is there to VoiceOver and taps.
        XCTAssertTrue(app.webViews.staticTexts["Launch Page"].firstMatch.waitFor(timeout: 2))
    }

    func testRelaunchWithNoTabsOpensSearch() throws {
        var app = try launch(["-PlainTestStore", "-PlainResetStore"])
        type(app, "/a")
        app.waitForPage("Page A")
        // The tabs menu opened while Page A was still loading closed again as the load ended (its
        // menu is built anew then): the press waits for the load's end (pill: Reload).
        XCTAssertTrue(app.buttons["pill.reload"].waitFor(timeout: 10), "Page A has finished loading")
        app.openTabsMenu()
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
        let first = XCUIScreen.main.screenshot()
        keep(first, "first screen")
        // The page shows above the sheet: dimmed, but clearly blue.
        let color = pageColor(first)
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
        XCTAssertEqual(app.buttons["addressPill"].addressShown, address("/launch"))
        keep(XCUIScreen.main.screenshot(), "back on the tab")
    }

    func testReturnAfterALongTimeOpensAFreshSearchThatOpensANewTab() throws {
        let app = try launch(["-PlainTestStore", "-PlainResetStore"] + Self.longAway)
        type(app, "/launch")
        app.waitForPage("Launch Page")
        leaveAppAndReturn(app)

        let field = app.textFields["searchField"]
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5), "back after a long time: a fresh search")
        XCTAssertTrue(field.hasKeyboardFocus)
        keep(XCUIScreen.main.screenshot(), "fresh search on return")
        // A search from it opens a new tab; the page the user came back to stays.
        field.typeText(server.address("/c") + "\n")
        app.waitForPage("Page C")
        XCTAssertEqual(app.barTabCount(), "2 tabs")
    }

}
