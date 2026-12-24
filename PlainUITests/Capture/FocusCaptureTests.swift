import XCTest

/// Screenshots of the focused address bar (docs/research/address-focus.md), for design review:
/// the start screen, a loaded page, typing, and the page sheet. Not a test of behavior: it skips
/// itself unless `PLAIN_CAPTURE=1` reaches the runner (`TEST_RUNNER_PLAIN_CAPTURE=1`).
/// `PLAIN_CAPTURE_FAVORITES=1` seeds favorites and `PLAIN_CAPTURE_HISTORY=1` a few visited pages;
/// `PLAIN_CAPTURE_TAG` names the shots (for example `17-dark`).
@MainActor
final class FocusCaptureTests: XCTestCase {
    private var tag = ""

    func testCaptureAddressFocus() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        tag = environment["PLAIN_CAPTURE_TAG"] ?? "shot"
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.introSeen()
        if environment["PLAIN_CAPTURE_FAVORITES"] == "1" { app.launchArguments += ["-PlainSeedFavorites"] }
        if environment["PLAIN_CAPTURE_HISTORY"] == "1" { app.launchArguments += ["-PlainSeedHistory"] }
        // Browse for Me with the scripted model, where Apple Intelligence can't run.
        if environment["PLAIN_CAPTURE_AI"] == "1" { app.launchArguments += ["-PlainTestSummaries"] }
        if let corner = environment["PLAIN_CAPTURE_CORNER"] { app.launchArguments += ["-PlainStatusCorner", corner] }
        app.launch()

        if environment["PLAIN_CAPTURE_ORIENTATION"] == "landscape" { XCUIDevice.shared.orientation = .landscapeLeft }
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 10))
        pause(2)
        shot("1-start-focus")

        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 15))
        pause(2)
        shot("2-page")

        app.buttons["addressPill"].tap()
        pause(0.05)
        shot("3-page-focus-first-frames")
        pause(1.2)
        shot("4-page-focus")
        if environment["PLAIN_CAPTURE_DEBUG"] == "1" { print("HIERARCHY\n" + app.debugDescription) }

        // Editing the page's address: the caret put at its end, part of it changed (same tab).
        let address = field.value as? String ?? ""
        let copy = app.buttons["field.copy"]
        let end = copy.exists ? copy.frame.minX - field.frame.minX - 10 : field.frame.width - 58
        field.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: end, dy: field.frame.height / 2)).tap()
        pause(0.4)
        field.typeText(XCUIKeyboardKey.delete.rawValue + "s")
        pause(1.2)
        shot("4b-page-editing")
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: address.count + 2))

        field.typeText("pla")
        pause(1.5)
        shot("5-page-typing")

        // The inline completion: the start of the visited page's host, the rest drawn selected
        // after it. One Backspace takes the completion, three more the letters.
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 3) + "loc")
        pause(1.2)
        shot("5b-inline-completion")
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 4))

        // The empty field's options: Browse for Me armed, then dictation (scripted).
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 3))
        let browse = app.buttons["field.browse"]
        if browse.waitFor(timeout: 1) {
            browse.tap()
            pause(0.6)
            shot("5a-browse-armed")
            browse.tap()
        }

        // Close the search (the sheet's handle, or Cancel under a top bar), then open the page
        // sheet (More, or a long press on the pill where More sits in the system bar).
        let close = app.buttons["search.close"]
        let cancel = app.buttons["search.cancel"]
        if close.exists, close.isHittable { close.tap() } else if cancel.exists { cancel.tap() } else {
            app.tapOutsideOverlay()
        }
        pause(1.2)
        shot("5b-closed")
        let more = app.buttons["more"]
        let pill = app.buttons["addressPill"]
        if (more.exists && more.isHittable) || pill.exists {
            if more.exists, more.isHittable { more.tap() } else { pill.press(forDuration: 0.8) }
            pause(1.2)
            shot("6-page-sheet")
            let host = app.buttons["pageSheet.address"]
            if host.waitFor(timeout: 2) {
                host.tap()
                pause(1.2)
                shot("7-edit-address")
            }
        }
    }

    /// Open Copied Link in each of its states: another app's link (the system Paste button at the
    /// row's end, `-PlainFixtureForeignLink`) alone, above recents and favorites, over a page, and
    /// the rows after typing; then a long link Plain copied itself (its address, no Paste).
    /// The Paste button must sit whole inside its row on every screen and text size.
    func testCaptureCopiedLink() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        tag = environment["PLAIN_CAPTURE_TAG"] ?? "copied"
        let server = try TestServer()
        try server.start()
        defer { server.stop() }

        let view = try XCTUnwrap(findAppScreen(server), "no screenshot shows the test page's bands where they are")
        print("COPIEDROW screen \(view.screen), turned \(view.turns) quarters from its tag")

        func checkPaste(_ app: XCUIApplication, _ name: String) {
            let row = app.descendants(matching: .any)["focus.copiedLink.row"]
            XCTAssertTrue(row.waitFor(timeout: 3), "\(name): Open Copied Link with Paste")
            let paste = row.descendants(matching: .any).matching(NSPredicate(format: "label == %@ OR label == %@", "Paste", "Pegar")).firstMatch
            guard row.exists, paste.exists else { return XCTFail("\(name): no Paste button in the row") }
            // The rows end at the keyboard and scroll under it. On a small phone on its side
            // (iPhone mini) favorites and the field leave the row half under the keyboard, where
            // the pixels below are the keys': scroll it up into sight first, as a person would.
            let keyboard = app.keyboards.firstMatch
            for _ in 0..<4 where keyboard.exists && row.frame.maxY > keyboard.frame.minY - 2 {
                let top = keyboard.frame.minY
                let start = app.windowPoint(.zero).withOffset(CGVector(
                    dx: row.frame.minX + 40 - app.windowFrame.minX, dy: min(row.frame.midY, top - 8) - app.windowFrame.minY
                ))
                start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -min(120, top / 2))),
                            withVelocity: .slow, thenHoldForDuration: 0.5)
                print("COPIEDROW \(name): scrolled the row up from under the keyboard at \(top): row \(row.frame)")
            }
            let inner = row.frame.insetBy(dx: 4, dy: 0)
            XCTAssertTrue(inner.contains(paste.frame), "\(name): Paste \(paste.frame) is cut by its row \(row.frame)")
            // The frame says nothing of a clip: the pixels do. The capsule's left cap is drawn
            // (it differs from the row's paper just left of the button), as its right cap is.
            let frame = paste.frame
            let shot = upright(XCUIScreen.screens[view.screen].screenshot().image, turns: view.turns)
            XCTAssertTrue(holdsWindow(of: app, shot), "\(name): the screen turned since the test began: \(shot.size), window \(app.windowFrame)")
            let paper = color(shot, CGPoint(x: frame.minX - 3, y: frame.midY))
            // 4 pt inside each end, on the capsule's middle line: its fill, clear of the label.
            let leftCap = color(shot, CGPoint(x: frame.minX + 4, y: frame.midY))
            let rightCap = color(shot, CGPoint(x: frame.maxX - 4, y: frame.midY))
            XCTAssertGreaterThan(distance(leftCap, paper), 0.08, "\(name): Paste's left end is not drawn (cut)")
            XCTAssertGreaterThan(distance(rightCap, paper), 0.08, "\(name): Paste's right end is not drawn")
            print("COPIEDROW \(name): row \(row.frame) paste \(frame) paper \(paper) left \(leftCap) right \(rightCap)")
        }

        // Another app's link, nothing else kept: the row alone.
        var app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainFixtureForeignLink"]
        app.launch()
        var field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 10))
        pause(1.5)
        checkPaste(app, "alone")
        shot("cl-1-alone")
        app.terminate()

        // Above recent pages and favorites, then over a page, then typing.
        app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainFixtureForeignLink", "-PlainSeedFavorites", "-PlainSeedHistory", "-PlainTestSummaries"]
        app.launch()
        field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 10))
        pause(1.5)
        checkPaste(app, "first")
        shot("cl-2-first")
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 15))
        pause(1.5)
        app.buttons["addressPill"].tap()
        pause(1.5)
        checkPaste(app, "page")
        shot("cl-3-page")
        field.typeText(XCUIKeyboardKey.delete.rawValue + "loc")
        pause(1.2)
        shot("cl-4-inline-completion")
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 4) + "pla")
        pause(1.2)
        shot("cl-5-typing")
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 3))
        let browse = app.buttons["field.browse"]
        if browse.waitFor(timeout: 1) {
            browse.tap()
            pause(0.8)
            shot("cl-6-browse-armed")
        }
        app.terminate()

        // A long link Plain copied itself: its address on the second line, no Paste.
        app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainSeedHistory"]
        app.launch()
        field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 10))
        let long = "/echo/2026/12/09/a-very-long-article-address-with-many-words-in-its-path-that-never-ends/index.html"
        field.typeText(server.address(long) + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Echo"].waitFor(timeout: 15))
        pause(1)
        app.buttons["addressPill"].tap()
        let copy = app.buttons["field.copy"]
        XCTAssertTrue(copy.waitFor(timeout: 2))
        copy.tap()
        field.typeText(server.address("/b") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 15))
        pause(1)
        app.buttons["addressPill"].tap()
        XCTAssertTrue(app.buttons["focus.copiedLink"].waitFor(timeout: 3), "Open Copied Link with its address")
        pause(1.2)
        shot("cl-7-known-long")
    }

    /// Holds the sheet open over a page and shoots every 3 s for 36 s, while the script folds,
    /// unfolds or rotates the device (`MARK hold` in the log says when it started).
    func testCaptureHoldOpen() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        tag = environment["PLAIN_CAPTURE_TAG"] ?? "hold"
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainSeedFavorites", "-PlainSeedHistory"]
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 10))
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 15))
        pause(1)
        app.buttons["addressPill"].tap()
        pause(1.5)
        print("MARK hold")
        let rotates = environment["PLAIN_CAPTURE_ROTATE"] == "1"
        for step in 0..<12 {
            shot(String(format: "hold-%02d", step))
            if rotates, step == 2 { XCUIDevice.shared.orientation = .landscapeLeft }
            if rotates, step == 5 { XCUIDevice.shared.orientation = .portrait }
            pause(3)
        }
        // After it all: the sheet still closes to the resting pill.
        let close = app.buttons["search.close"]
        let cancel = app.buttons["search.cancel"]
        if close.exists, close.isHittable { close.tap() } else if cancel.exists, cancel.isHittable { cancel.tap() }
        pause(1.5)
        shot("hold-closed")
    }

    /// The same states with no touch at all: Command-L opens, Command-period closes. For the simulator's
    /// resizable window (the stand-in for the Duo's inner screen where Device Hub can't be
    /// driven), where XCUITest's taps miss: the window reports its frames at a third of their size.
    func testCaptureByKeyboard() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        tag = environment["PLAIN_CAPTURE_TAG"] ?? "keys"
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainSeedFavorites", "-PlainSeedHistory", "-PlainTestSummaries"]
        if let corner = environment["PLAIN_CAPTURE_CORNER"] { app.launchArguments += ["-PlainStatusCorner", corner] }
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 20))
        pause(2)
        shot("1-start-focus")
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 15))
        pause(2)
        shot("2-page")
        // Closed, the sheet is out of the hierarchy's reach.
        XCTAssertFalse(app.otherElements["searchCard"].exists, "the sheet is gone after the first close")
        print("MARK open")
        try app.typeKeyReachingPlain("l", modifierFlags: .command)
        pause(0.05)
        shot("3-page-focus-first-frames")
        XCTAssertTrue(field.waitFor(timeout: 5), "Command-L opened the search sheet")
        pause(1.2)
        shot("4-page-focus")
        field.typeText("pla")
        pause(1.5)
        shot("5-page-typing")
        print("MARK close")
        try app.typeKeyReachingPlain(".", modifierFlags: .command)
        pause(1.5)
        shot("6-closed")
        XCTAssertFalse(app.keyboards.firstMatch.exists, "Command-period closed the search sheet")
        try app.typeKeyReachingPlain("l", modifierFlags: .command)
        pause(1.5)
        // Held open while the window is resized from outside (a fold, a rotation).
        print("MARK hold")
        for step in 0..<10 {
            shot(String(format: "hold-%02d", step))
            pause(3)
        }
        try app.typeKeyReachingPlain(".", modifierFlags: .command)
        pause(1.5)
        shot("hold-closed")
    }

    /// The sheet under a top bar, by touch: Cancel and a tap on the dimmed page each close it, and
    /// a swipe down leaves it open (it has no handle; docs/decisions.md, "a top bar's sheet has no
    /// swipe"). Runs in the simulator's resizable window too (`PLAIN_TAP_SCALE`).
    func testCaptureDropdownTouch() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        tag = environment["PLAIN_CAPTURE_TAG"] ?? "touch"
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainSeedFavorites", "-PlainSeedHistory"]
        if let corner = environment["PLAIN_CAPTURE_CORNER"] { app.launchArguments += ["-PlainStatusCorner", corner] }
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 20))
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 15))
        pause(1.5)
        // On a phone the sheet rises from the bottom, with a handle and no Cancel: its ways out
        // are SearchSheetTests'.
        try XCTSkipUnless(app.chromeOnTop, "no top bar in this window, so no Cancel")
        let pill = app.buttons["addressPill"]
        let keyboard = app.keyboards.firstMatch
        func open(_ name: String) {
            tap(pill, app)
            XCTAssertTrue(keyboard.waitFor(timeout: 4), "\(name): the tap opened the sheet")
            pause(1)
        }
        func closed(_ name: String) {
            let gone = NSPredicate { _, _ in !keyboard.exists }
            let result = fastWait(for: [XCTNSPredicateExpectation(predicate: gone, object: nil)], timeout: 4)
            XCTAssertEqual(result, .completed, "\(name) closed the sheet")
            pause(1)
            shot(name)
        }
        open("cancel")
        shot("1-open")
        tap(app.buttons["search.cancel"], app)
        closed("2-after-cancel")
        open("page")
        // The dimmed page beside the card, at the window's leading edge.
        app.windowPoint(.zero).withOffset(CGVector(dx: 40, dy: 320)).tap()
        closed("3-after-page-tap")
        open("swipe")
        let frame = app.otherElements["searchCard"].frame
        let window = app.windowFrame
        let start = app.windowPoint(.zero).withOffset(CGVector(
            dx: (frame.midX - window.minX) * tapScale, dy: (frame.minY - window.minY + 120 / tapScale) * tapScale
        ))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 260)))
        pause(1)
        shot("4-after-swipe")
        XCTAssertTrue(keyboard.exists && app.buttons["search.cancel"].exists, "a swipe down leaves a top bar's sheet open")
        tap(app.buttons["search.cancel"], app)
        closed("5-after-swipe-cancel")
    }

    /// The sheet over split panes and beside the open side pane (the Duo's inner screen).
    func testCaptureSplitAndSidePane() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        tag = environment["PLAIN_CAPTURE_TAG"] ?? "split"
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.introSeen()
        if let corner = environment["PLAIN_CAPTURE_CORNER"] { app.launchArguments += ["-PlainStatusCorner", corner] }
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 10))
        // Panes need both size classes regular (docs/state-rules.md, "Open in Other Pane"): a large
        // phone on its side is as wide, but under 500 pt high.
        let window = app.windows.firstMatch.frame.size
        try XCTSkipUnless(
            window.width * tapScale >= 900 && window.height * tapScale >= 600, "needs a window two panes fit in (window is \(window))"
        )
        let pill = app.buttons["addressPill"]
        func go(_ path: String, _ heading: String) {
            if !(field.exists && field.hasKeyboardFocus) { tap(pill, app) }
            field.typeText(server.address(path) + "\n")
            XCTAssertTrue(app.webViews.staticTexts[heading].waitFor(timeout: 10))
        }
        func pageMenu(_ item: String) {
            press(pill, app)
            XCTAssertTrue(app.buttons[item].waitFor(timeout: 3), "\(item) is not in the page menu")
            tap(app.buttons[item], app)
        }
        func focusShot(_ name: String) {
            pause(1)
            tap(pill, app)
            pause(1.5)
            shot(name)
            field.typeText("pla")
            pause(1.2)
            shot(name + "-typing")
            let cancel = app.buttons["search.cancel"]
            tap(cancel.exists ? cancel : app.buttons["search.close"], app)
            pause(1.2)
            shot(name + "-closed")
        }
        go("/a", "Page A")
        app.openTabsMenu()
        tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("New Tab"))).firstMatch, app)
        go("/b", "Page B")
        pageMenu("menu.otherPane")
        focusShot("split")
        pageMenu("menu.closePane")
        pause(1)
        tap(app.buttons["more"].firstMatch, app)
        if app.buttons["menu.sidePane"].waitFor(timeout: 3) {
            tap(app.buttons["menu.sidePane"], app)
            focusShot("sidepane")
        }
    }

    /// The screen that shows the app, and how many quarter turns clockwise its screenshots need,
    /// after their own orientation tag, to put the pixels where the elements' frames are. The tag
    /// alone is not enough: the Duo's inner screen held in portrait by Device Hub (upside down for
    /// its panel) gives a picture that is upside down and tagged `.up`. So a page with two bands of
    /// known colors is looked for in each turn the window fits in. Nil when no turn, or
    /// more than one, shows both bands in their frames. The device must not turn afterwards.
    private func findAppScreen(_ server: TestServer) -> (screen: Int, turns: Int)? {
        let app = XCUIApplication.introSeen()
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 10))
        app.go(to: server.address("/upright"), heading: "Magenta Band")
        pause(1.5)
        let magenta = app.webViews.staticTexts["Magenta Band"].frame, green = app.webViews.staticTexts["Green Band"].frame
        var found: [(screen: Int, turns: Int)] = []
        for (index, screen) in XCUIScreen.screens.enumerated() {
            let image = screen.screenshot().image
            for turns in 0..<4 {
                let shot = upright(image, turns: turns)
                guard holdsWindow(of: app, shot) else { continue }
                let first = color(shot, CGPoint(x: magenta.midX, y: magenta.midY))
                let second = color(shot, CGPoint(x: green.midX, y: green.midY))
                print("COPIEDROW screen \(index) tag \(image.imageOrientation.rawValue) turns \(turns): \(first) \(second)")
                if min(first[0], first[2]) > first[1] + 0.4, second[1] > max(second[0], second[2]) + 0.4 { found.append((index, turns)) }
            }
        }
        return found.count == 1 ? found[0] : nil
    }

    /// Whether the app's window (the whole screen, or an iPad's smaller window) fits in `image`.
    private func holdsWindow(of app: XCUIApplication, _ image: UIImage) -> Bool {
        CGRect(origin: .zero, size: image.size).insetBy(dx: -3, dy: -3).contains(app.windowFrame)
    }

    /// `image` drawn as its orientation tag says, then turned clockwise by `turns` quarters.
    private func upright(_ image: UIImage, turns: Int) -> UIImage {
        if image.imageOrientation == .up, turns == 0 { return image }
        let size = turns.isMultiple(of: 2) ? image.size : CGSize(width: image.size.height, height: image.size.width)
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            context.cgContext.translateBy(x: size.width / 2, y: size.height / 2)
            context.cgContext.rotate(by: CGFloat(turns) * .pi / 2)
            image.draw(at: CGPoint(x: -image.size.width / 2, y: -image.size.height / 2))
        }
    }

    /// The color at a point (in screen points) of an upright picture, as red, green and blue from 0 to 1.
    private func color(_ upright: UIImage, _ point: CGPoint) -> [CGFloat] {
        guard let cg = upright.cgImage else { return [0, 0, 0] }
        let scale = CGFloat(cg.width) / upright.size.width
        let x = min(max(Int(point.x * scale), 0), cg.width - 1)
        let y = min(max(Int(point.y * scale), 0), cg.height - 1)
        var pixel = [UInt8](repeating: 0, count: 4)
        let space = CGColorSpaceCreateDeviceRGB()
        let drawn = pixel.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(
                data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(cg, in: CGRect(x: -x, y: y - cg.height + 1, width: cg.width, height: cg.height))
            return true
        }
        guard drawn else { return [0, 0, 0] }
        return pixel.prefix(3).map { CGFloat($0) / 255 }
    }

    private func distance(_ a: [CGFloat], _ b: [CGFloat]) -> CGFloat {
        zip(a, b).map { abs($0 - $1) }.max() ?? 0
    }

    /// The simulator's resizable window reports its frames at a third of their size while touches
    /// land in real points (`PLAIN_TAP_SCALE=3` there): a tap goes to the frame's center, scaled.
    private var tapScale: CGFloat {
        CGFloat(Double(ProcessInfo.processInfo.environment["PLAIN_TAP_SCALE"] ?? "") ?? 1)
    }

    private func point(_ element: XCUIElement, _ app: XCUIApplication) -> XCUICoordinate {
        // Element frames are in screen points; the offset is from the window's origin.
        let frame = element.frame
        let window = app.windowFrame
        return app.windowPoint(.zero)
            .withOffset(CGVector(dx: (frame.midX - window.minX) * tapScale, dy: (frame.midY - window.minY) * tapScale))
    }

    private func tap(_ element: XCUIElement, _ app: XCUIApplication) {
        if tapScale == 1 { element.tap() } else { point(element, app).tap() }
    }

    private func press(_ element: XCUIElement, _ app: XCUIApplication) {
        if tapScale == 1 { element.press(forDuration: 1.0) } else { point(element, app).press(forDuration: 1.0) }
    }

    /// Every screen that shows something (the Duo's inner screen when it is open), named by size.
    private func shot(_ name: String) {
        attachEveryScreen("\(tag)-\(name)")
    }
}
