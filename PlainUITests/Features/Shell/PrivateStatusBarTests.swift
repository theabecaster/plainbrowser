import XCTest

/// The clock and battery over a private window are read on whatever covers it: Messages' paper in the
/// light app had them white, the private start screen's own color (2026-12-24).
@MainActor
final class PrivateStatusBarTests: XCTestCase {
    /// Every surface that can cover a private window, then the window again, on the start screen and on a
    /// page. A Duo keeps its clock elsewhere: its pictures are looked at.
    func testTheClockReadsOnWhatCoversPrivate() throws {
        continueAfterFailure = true
        executionTimeAllowance = 400
        let server = try startTestServer()
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "media", "-PlainPrivate", "-PlainNoLaunchSearch"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen(timeout: 15))
        let field = app.textFields["searchField"].firstMatch
        if field.waitFor(timeout: 3), field.hasKeyboardFocus { app.closeSearchSheet() }
        pause(1.5)
        check("01-start", app)

        messages(app).tap()
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN {'messages.pinned', 'messages.row'}")).firstMatch
        XCTAssertTrue(row.waitFor(timeout: 20))
        pause(1.5)
        check("02-messages", app)
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat.messages"].firstMatch.waitFor(timeout: 10))
        pause(1.5)
        check("03-chat", app)
        // The last stack opens as a grid, a tile of the grid opens the viewer.
        let photos = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'chat.bubble' AND label CONTAINS '4 Photos'"))
        let close = app.buttons["viewer.close"].firstMatch
        let screen = app.windows.firstMatch.frame.insetBy(dx: 0, dy: 110)
        for _ in 1...2 where !close.exists {
            guard let stack = photos.allElementsBoundByIndex.last(where: { screen.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }) else { break }
            stack.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.6)).tap()
            pause(1.5)
        }
        XCTAssertTrue(close.waitFor(timeout: 5), "the viewer opens")
        check("03b-viewer", app)
        if close.exists { close.tap() }
        pause(1.5)
        leaveMessages(app)
        pause(1.5)
        check("04-start-again", app)

        openMore(app)
        check("05-more", app)
        app.buttons["menu.settings"].firstMatch.tap()
        XCTAssertTrue(app.otherElements["settingsSheet"].waitFor(timeout: 5))
        pause(1.2)
        check("06-settings", app)
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(app.otherElements["settingsSheet"].waitForNonExistence(timeout: 5))
        app.closePageSheet()
        pause(1.2)

        app.openSwitcher()
        pause(1.2)
        check("07-switcher-private", app)
        app.buttons["galleryRegular"].firstMatch.tap()
        pause(1.2)
        check("08-switcher-regular", app)
        app.buttons["galleryPrivate"].firstMatch.tap()
        pause(1)
        app.buttons["galleryDone"].firstMatch.tap()
        pause(1.2)
        check("09-start-after-switcher", app)

        app.submit("http://" + server.address("/article"))
        pause(2.5)
        check("10-page", app)
        messages(app).tap()
        pause(2)
        check("11-messages-over-page", app)
        leaveMessages(app)
        pause(1.5)
        openMore(app)
        let reader = app.buttons["menu.reader"].firstMatch
        if reader.waitFor(timeout: 3) {
            reader.tap()
            pause(2)
            check("12-reader", app)
        }
        app.terminate()
    }

    /// For a film of a wide window: Messages' pane in and out in private, and the page folding out of
    /// private and into it beside the open pane.
    func testCaptureThePaneInPrivate() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let server = try startTestServer()
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "empty", "-PlainPrivate", "-PlainOpen", "http://" + server.address("/a")]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen(timeout: 15))
        try XCTSkipUnless(app.chromeOnTop, "needs a pane beside the page")
        let field = app.textFields["searchField"].firstMatch
        if field.waitFor(timeout: 3), field.hasKeyboardFocus { app.closeSearchSheet() }
        pause(2)
        for _ in 1...2 {
            messages(app).tap()
            pause(2)
            attachShowingScreen("private-pane-open")
            messages(app).tap()
            pause(2)
        }
        messages(app).tap()
        pause(2)
        app.buttons["more"].firstMatch.tap()
        let leave = app.buttons["more.leavePrivate"].firstMatch
        XCTAssertTrue(leave.waitFor(timeout: 5) && leave.waitForStableFrame())
        leave.tap()
        pause(2)
        attachShowingScreen("private-pane-left")
        app.closeSearchSheet()
        pause(1.5)
        app.pickInTabsMenu("menu.newPrivateTab")
        pause(2)
        attachShowingScreen("private-pane-back")
        app.terminate()
    }

    /// For a film of a wide window: the pane's first slide in outside private.
    func testCaptureThePanesFirstSlide() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let server = try startTestServer()
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "empty", "-PlainOpen", "http://" + server.address("/a")]
        app.launch()
        app.waitForPage("Page A")
        try XCTSkipUnless(app.chromeOnTop, "needs a pane beside the page")
        pause(2)
        messages(app).tap()
        pause(2)
        attachShowingScreen("pane-first-open")
        app.terminate()
    }

    private func messages(_ app: XCUIApplication) -> XCUIElement {
        let button = app.buttons["bar.messages"].firstMatch
        XCTAssertTrue(button.waitFor(timeout: 10), "Messages is on the bar")
        return button
    }

    /// Done where Messages fills the window, its button in a bar that stays beside it.
    private func leaveMessages(_ app: XCUIApplication) {
        let back = app.buttons["chat.back"].firstMatch, done = app.buttons["messages.done"].firstMatch
        if !(done.exists && done.isHittable), back.exists, back.isHittable {
            back.tap()
            pause(1)
        }
        if done.exists, done.isHittable { done.tap() } else { messages(app).tap() }
    }

    private func openMore(_ app: XCUIApplication) {
        app.buttons["more"].firstMatch.tap()
        let settings = app.buttons["menu.settings"].firstMatch
        XCTAssertTrue(settings.waitFor(timeout: 5))
        _ = settings.waitForStableFrame()
        pause(0.8)
    }

    private func check(_ name: String, _ app: XCUIApplication) {
        attachShowingScreen("private-clock-\(name)")
        guard !isDuoDevice else { return }
        XCTAssertTrue(waitUntil(timeout: 4) { Self.contrast(app) > 0.5 }, "\(name): the clock reads on what is behind it")
        guard app.windows.firstMatch.frame.width > 600 else { return }
        XCTAssertTrue(waitUntil(timeout: 4) { Self.contrast(app, battery: true) > 0.5 }, "\(name): so does the battery, over the pane")
    }

    /// How far the ink stands from its ground, 0 to 1: the clock's, in the top leading corner of an iPhone or
    /// iPad, or an iPad's Wi-Fi and battery in the trailing one.
    private static func contrast(_ app: XCUIApplication, battery: Bool = false) -> Double {
        guard let image = XCUIScreen.main.screenshot().image.cgImage else { return 0 }
        let window = app.windows.firstMatch.frame.size
        let width = window.width
        guard width > 0 else { return 0 }
        // An iPad on its side: the picture's pixels still stand upright, with the screen's top at their right.
        let sideways = (image.width > image.height) != (width > window.height)
        let scale = CGFloat(sideways ? image.height : image.width) / width
        let clock = battery ? CGRect(x: width - 92, y: 5, width: 26, height: 20) : width > 600 ? CGRect(x: 30, y: 8, width: 60, height: 16) : CGRect(x: 36, y: 16, width: 70, height: 30)
        let place = sideways ? CGRect(x: window.height - clock.maxY, y: clock.minX, width: clock.height, height: clock.width) : clock
        guard let cut = image.cropping(to: place.applying(CGAffineTransform(scaleX: scale, y: scale)).integral) else { return 0 }
        var bytes = [UInt8](repeating: 0, count: cut.width * cut.height)
        CGContext(
            data: &bytes, width: cut.width, height: cut.height, bitsPerComponent: 8, bytesPerRow: cut.width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        )?.draw(cut, in: CGRect(x: 0, y: 0, width: cut.width, height: cut.height))
        let sorted = bytes.sorted()
        guard let first = sorted.first, let last = sorted.last else { return 0 }
        let ground = Double(sorted[sorted.count / 2])
        return max(Double(last) - ground, ground - Double(first)) / 255
    }

    /// For a film: the search field as a new tab changes mode, from a page, from the switcher and out of private.
    func testCaptureTheFieldAcrossModes() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let server = try startTestServer()
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainOpen", "http://" + server.address("/a")]
        app.launch()
        app.waitForPage("Page A")
        // The start screen's pictures are made at idle.
        pause(4)
        func opened() {
            XCTAssertTrue(app.textFields["searchField"].firstMatch.waitFor(timeout: 5))
            pause(2.5)
            app.closeSearchSheet()
            pause(4)
        }
        app.pickInTabsMenu("menu.newPrivateTab")
        opened()
        app.pickInTabsMenu("menu.newTab")
        opened()
        app.openSwitcher()
        pause(1)
        app.buttons["galleryPrivate"].firstMatch.tap()
        pause(1.5)
        app.buttons["galleryRegular"].firstMatch.tap()
        pause(1.5)
        app.buttons["galleryPrivate"].firstMatch.tap()
        pause(1.5)
        app.buttons["galleryNewTab"].firstMatch.tap()
        opened()
        app.buttons["more"].firstMatch.tap()
        let leave = app.buttons["more.leavePrivate"].firstMatch
        XCTAssertTrue(leave.waitFor(timeout: 5) && leave.waitForStableFrame())
        leave.tap()
        opened()
        app.terminate()
    }

    /// For a film: New Private Tab from a page and New Tab from private, first with the start screen's
    /// relief pictures, then where there are none: no blank moment before the sheet in either.
    func testCaptureNewTabsWithAndWithoutPictures() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let server = try startTestServer()
        for arguments in [[], ["-PlainNoReliefPictures"]] {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainOpen", "http://" + server.address("/a")] + arguments
            app.launch()
            app.waitForPage("Page A")
            // The start screen's pictures are made at idle.
            pause(6)
            for item in ["menu.newPrivateTab", "menu.newTab"] {
                app.pickInTabsMenu(item)
                XCTAssertTrue(app.textFields["searchField"].firstMatch.waitFor(timeout: 5))
                pause(2.5)
                app.closeSearchSheet()
                pause(3)
            }
            app.terminate()
        }
    }

    /// For a film (`scripts/matrix.sh --record`): into private from a page and out of it, then Messages over
    /// the private start screen and away.
    func testCaptureInAndOutOfPrivate() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let server = try startTestServer()
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "empty", "-PlainOpen", "http://" + server.address("/a")]
        app.launch()
        app.waitForPage("Page A")
        pause(2)
        for _ in 1...2 {
            app.pickInTabsMenu("menu.newPrivateTab")
            XCTAssertTrue(app.textFields["searchField"].firstMatch.waitFor(timeout: 5))
            pause(2)
            app.closeSearchSheet()
            pause(1.5)
            messages(app).tap()
            pause(2)
            leaveMessages(app)
            pause(2)
            app.buttons["more"].firstMatch.tap()
            let leave = app.buttons["more.leavePrivate"].firstMatch
            XCTAssertTrue(leave.waitFor(timeout: 5) && leave.waitForStableFrame())
            leave.tap()
            pause(2.5)
            app.closeSearchSheet()
            pause(1.5)
        }
        app.terminate()
    }

    /// For a film: private's ink in and out over a page, in the start screen, and over a dark and a
    /// colourful page.
    func testCaptureTheInk() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        executionTimeAllowance = 600
        let server = try startTestServer()
        func leave(_ app: XCUIApplication) {
            app.buttons["more"].firstMatch.tap()
            let leave = app.buttons["more.leavePrivate"].firstMatch
            XCTAssertTrue(leave.waitFor(timeout: 8) && leave.waitForStableFrame())
            pause(2)
            leave.tap()
            pause(5)
            app.closeSearchSheet()
            pause(4)
        }
        func launched(_ path: String) -> XCUIApplication {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainUITestNoMenuDrag", "-PlainOpen", "http://" + server.address(path)]
            app.launch()
            XCTAssertTrue(app.waitForFirstScreen(timeout: 20))
            // The ink's part of the GPU is made at idle.
            pause(6)
            return app
        }
        // Over a page and back to it, from a private page of the same ground.
        for (path, link) in [("/opener", "Read the long page"), ("/ground-dark", "The same ground"), ("/ground-busy", "The same ground")] {
            let app = launched(path)
            app.webViews.links[link].firstMatch.press(forDuration: 1.2)
            let item = app.buttons["Open in Private Tab"]
            XCTAssertTrue(item.waitFor(timeout: 8))
            pause(2)
            item.tap()
            pause(6)
            if path == "/opener" {
                // The switcher's two sides.
                app.openSwitcher()
                pause(4)
                app.buttons["galleryRegular"].firstMatch.tap()
                pause(4)
                app.buttons["galleryPrivate"].firstMatch.tap()
                pause(4)
                app.scrollViews["tabGallery"].descendants(matching: .any).matching(identifier: "tabCard").firstMatch.tap()
                pause(5)
                leave(app)
                app.terminate()
                continue
            }
            // The last private tab closes: back on the page.
            app.pickInTabsMenu("menu.closeTab")
            pause(5)
            app.terminate()
        }
        // The start screen, search opening with it.
        let app = launched("/opener")
        app.pickInTabsMenu("menu.newTab")
        pause(4)
        app.closeSearchSheet()
        pause(4)
        app.buttons["start.privateTab"].firstMatch.tap()
        pause(5)
        app.closeSearchSheet()
        pause(4)
        leave(app)
        app.terminate()
    }
}
