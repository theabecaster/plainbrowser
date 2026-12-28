import XCTest

/// Until a tab's first page has painted something, the page area is the tab's own ground
/// (docs/decisions.md, "A tab shows its own ground until its page paints"): private's black,
/// Plain's paper. The server holds the page, so the moment lasts as long as the test needs; the
/// middle of the page area is read off the screen. The page itself sets no background: it is
/// white in the light app, as ever. Shots for the device matrix: `ground-<start>-held`, `-page`.
@MainActor
final class PageGroundTests: XCTestCase {
    private var server: TestServer!

    private func launch(private isPrivate: Bool, _ extra: [String] = []) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil { server = try startTestServer() }
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainNoLaunchSearch"] + (isPrivate ? ["-PlainPrivate"] : []) + extra
        app.launch()
        let pill = app.buttons["addressPill"].firstMatch
        XCTAssertTrue(pill.waitFor(timeout: 15))
        // The private tab opens a moment after the launch: a tap before it is lost.
        pill.waitForStableFrame()
        pause(1)
        return app
    }

    private func submit(_ path: String, in app: XCUIApplication) {
        app.submit("http://" + server.address(path))
    }

    /// The color in the middle of the window, 0 to 255.
    private func middle(_ app: XCUIApplication) -> (red: Int, green: Int, blue: Int) {
        guard let image = app.windows.firstMatch.screenshot().image.cgImage,
              let pixel = image.cropping(to: CGRect(x: image.width / 2, y: image.height / 2, width: 1, height: 1)) else { return (-1, -1, -1) }
        var rgba = [UInt8](repeating: 0, count: 4)
        CGContext(
            data: &rgba, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )?.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (Int(rgba[0]), Int(rgba[1]), Int(rgba[2]))
    }

    /// The step from the darkest to the lightest dot of what shows where `element` is, 0 to 255,
    /// only in the part `part` of it (shares of its size).
    private func contrast(_ element: XCUIElement, in part: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) -> Int {
        guard let whole = element.screenshot().image.cgImage else { return 0 }
        let scale = CGAffineTransform(scaleX: CGFloat(whole.width), y: CGFloat(whole.height))
        guard let image = whole.cropping(to: part.applying(scale)) else { return 0 }
        let width = 200, height = 40
        var gray = [UInt8](repeating: 0, count: width * height)
        CGContext(
            data: &gray, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        )?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return Int(gray.max() ?? 0) - Int(gray.min() ?? 0)
    }

    private var isDark: Bool { XCUIDevice.shared.appearance == .dark }

    /// The page is on its way: its place is the tab's ground, and stays so.
    private func checkGround(_ name: String, _ app: XCUIApplication, private isPrivate: Bool, line: UInt = #line) {
        // Past the search sheet's way out, and WebKit's empty document's way in (2 s on a busy Mac).
        pause(1)
        attachShowingScreen("ground-\(name)-held", line: line)
        for _ in 1...8 {
            let color = middle(app)
            if isPrivate {
                XCTAssertLessThan(max(color.red, color.green, color.blue), 40, "\(name): not private's black: \(color)", line: line)
            } else if isDark {
                XCTAssertLessThan(color.red, 40, "\(name): not Plain's night paper: \(color)", line: line)
            } else {
                XCTAssertGreaterThan(color.red, 245, "\(name): not Plain's paper: \(color)", line: line)
                XCTAssertLessThan(color.blue, 242, "\(name): not Plain's paper: \(color)", line: line)
            }
            pause(0.2)
        }
    }

    /// The page has painted: it looks as it always did.
    private func checkPage(_ name: String, _ app: XCUIApplication, heading: String, line: UInt = #line) {
        app.waitForPage(heading, line: line)
        // Dark Pages turns a page with no design of its own dark in the dark app.
        let isPage = waitUntil(timeout: 3) {
            let color = middle(app)
            return isDark || min(color.red, color.green, color.blue) > 250
        }
        XCTAssertTrue(isPage, "\(name): the page is not white: \(middle(app))", line: line)
        // On screen, not only in the page: its words are drawn over its ground.
        let words = app.webViews.staticTexts[heading].firstMatch
        XCTAssertTrue(waitUntil(timeout: 3) { self.contrast(words) > 100 }, "\(name): the page's words do not show", line: line)
        attachShowingScreen("ground-\(name)-page", line: line)
    }

    func testATypedAddress() throws {
        for isPrivate in [true, false] {
            let name = isPrivate ? "typed-private" : "typed"
            let app = try launch(private: isPrivate)
            submit("/held", in: app)
            checkGround(name, app, private: isPrivate)
            server.releaseHeld()
            checkPage(name, app, heading: "Slow Page")
            app.terminate()
        }
    }

    /// A page that is in, and can't paint before its style sheet is.
    func testAPageWaitingForItsStyle() throws {
        for isPrivate in [true, false] {
            let name = isPrivate ? "style-private" : "style"
            let app = try launch(private: isPrivate)
            submit("/held-style", in: app)
            checkGround(name, app, private: isPrivate)
            server.releaseHeld()
            checkPage(name, app, heading: "Styled Page")
            app.terminate()
        }
    }

    func testALinkInANewPrivateTab() throws {
        let app = try launch(private: false, ["-PlainUITestNoMenuDrag"])
        submit("/held-link", in: app)
        app.waitForPage("Held Link")
        app.webViews.links["Go to the slow page"].firstMatch.press(forDuration: 1.2)
        let item = app.buttons[L("Open in Private Tab")]
        XCTAssertTrue(item.waitFor(timeout: 5))
        item.tap()
        checkGround("link-private", app, private: true)
        server.releaseHeld()
        checkPage("link-private", app, heading: "Slow Page")
    }

    /// Left before its page has painted, a tab's card shows its site, not a sheet of paper.
    func testATabLeftBeforeItsPagePaints() throws {
        // Inside the card, under its title row, and left of what the next card covers on a phone.
        let phoneFace = CGRect(x: 0.05, y: 0.15, width: 0.35, height: 0.5)
        // Under a top bar the cards lie side by side. The turned Duo's pictures come upside down, so
        // the title row's height is left out all around.
        let wideFace = CGRect(x: 0.15, y: 0.15, width: 0.7, height: 0.7)
        for isPrivate in [true, false] {
            let name = isPrivate ? "left-private" : "left"
            let app = try launch(private: isPrivate)
            let face = app.chromeOnTop ? wideFace : phoneFace
            submit("/held", in: app)
            checkGround(name, app, private: isPrivate)
            app.openSwitcher()
            let newTab = app.buttons["galleryNewTab"]
            XCTAssertTrue(waitUntil(timeout: 8) { newTab.exists && newTab.isHittable }, "the switcher is open")
            newTab.tap()
            pause(1)
            app.closeSearchSheet()
            let pill = app.buttons["addressPill"].firstMatch
            XCTAssertTrue(waitUntil(timeout: 8) { !newTab.exists && pill.exists && pill.isHittable }, "the new tab is on screen")
            pill.waitForStableFrame()
            app.openSwitcher()
            let card = app.descendants(matching: .any).matching(identifier: "tabCard")
                .matching(NSPredicate(format: "label CONTAINS %@", "localhost")).firstMatch
            XCTAssertTrue(card.waitFor(timeout: 8), "the slow page's card")
            card.waitForStableFrame()
            let showsSite = waitUntil(timeout: 5) { self.contrast(card, in: face) > 100 }
            attachShowingScreen("ground-\(name)-card")
            XCTAssertTrue(showsSite, "\(name): the card is an empty sheet: \(contrast(card, in: face))")
            server.releaseHeld()
            app.terminate()
        }
    }

    /// The error page goes at Reload: under it is the ground, not white.
    func testTryAgainAfterAnError() throws {
        let app = try launch(private: true)
        submit("/held-dropped", in: app)
        let tryAgain = app.buttons["pageState.button"]
        XCTAssertTrue(tryAgain.waitFor(timeout: 20))
        attachShowingScreen("ground-again-private-error")
        server.stopDroppingHeld()
        tryAgain.tap()
        checkGround("again-private", app, private: true)
        server.releaseHeld()
        checkPage("again-private", app, heading: "Slow Page")
    }

    /// A private tab that came back after a relaunch loads its page again.
    func testAPrivateTabAfterARelaunch() throws {
        server = try startTestServer()
        let lock = ["-PlainTestStore", "-PlainPrivateLock", "faceID", "-PlainPrivateLockAnswer", "unlock"]
        var app = try launch(private: false, lock + ["-PlainResetStore", "-PlainOpenPrivate", "http://" + server.address("/held-later")])
        app.waitForPage("Slow Page")
        XCUIApplication.leaveForAnotherApp()
        // The tabs are saved on the way out: nothing shows that from outside.
        pause(2)
        app.terminate()
        app = try launch(private: false, lock)
        app.openSwitcher()
        app.buttons["galleryPrivate"].firstMatch.tap()
        let card = app.descendants(matching: .any).matching(identifier: "tabCard").firstMatch
        XCTAssertTrue(card.waitFor(timeout: 8))
        card.tap()
        checkGround("relaunch-private", app, private: true)
        server.releaseHeld()
        checkPage("relaunch-private", app, heading: "Slow Page")
    }

    /// A window a script opened, whose page is slow.
    func testAWindowAScriptOpened() throws {
        let app = try launch(private: true)
        submit("/held-link", in: app)
        app.waitForPage("Held Link")
        app.webViews.links["Open a slow window"].firstMatch.tap()
        // The new tab is on screen: its page is the one still loading.
        XCTAssertTrue(waitUntil(timeout: 8) { self.middle(app).red < 40 }, "the window never showed: \(middle(app))")
        checkGround("window-private", app, private: true)
        server.releaseHeld()
        checkPage("window-private", app, heading: "Slow Page")
    }

    /// A window a page opened to write into has no page on its way: what is written shows.
    func testAWindowItsOpenerWritesInto() throws {
        let app = try launch(private: true)
        submit("/held-link", in: app)
        app.waitForPage("Held Link")
        app.webViews.links["Write a page"].firstMatch.tap()
        checkPage("written-private", app, heading: "Written Page")
    }

    /// A PDF is drawn in a view of its own, by no document.
    func testAPDF() throws {
        let app = try launch(private: true)
        submit("/dl/report.pdf", in: app)
        XCTAssertTrue(waitUntil(timeout: 15) { self.middle(app).red > 60 }, "the PDF never showed: \(middle(app))")
        attachShowingScreen("ground-pdf-private-page")
    }
}
