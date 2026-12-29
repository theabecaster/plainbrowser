import XCTest

/// A chat that fills the window, and every way in and out of it (owner, TestFlight 2026-12-18, the
/// Duo's inner screen: "i am on chat full screen and press the tab switch button on the address bar
/// then the bar is gone, this experience is confusing"). On a wide screen (the Duo's inner screen,
/// an iPad) a chat fills the window as the side pane at Full Width, under the top bar; on a phone
/// and the Duo's outer screen it is Messages' full-screen surface.
///
/// The `testAudit…` captures walk each control and gesture from that state, shots apart in time
/// (on request only: `TEST_RUNNER_PLAIN_CAPTURE=1`, which `scripts/matrix.sh` sets):
/// `scripts/matrix.sh --rows duo-inner,duo-outer,17 -only-testing:PlainUITests/ChatFullScreenTests`.
/// What the three classes below share: the server, the way in and the shots. (A protocol, not a
/// base class: `scripts/lib/check_select.py` finds UI test classes by `class X: XCTestCase`.)
@MainActor
protocol ChatFullScreenSteps: XCTestCase {
    var server: TestServer! { get set }
    /// The device's orientation before a test turned it, put back after.
    var startOrientation: UIDeviceOrientation? { get set }
}

@MainActor
extension ChatFullScreenSteps {
    func startServer() throws {
        continueAfterFailure = false
        server = try TestServer()
        try server.start()
    }

    func stopServer() {
        if let orientation = startOrientation { XCUIDevice.shared.orientation = orientation }
        server?.stop()
    }

    // MARK: Pieces

    /// The way in, then `act`, with shots of the state before and at 0.15 s, 0.6 s and 2 s after.
    func audit(_ name: String, settle: Bool = true, _ act: (XCUIApplication) -> Void) throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try enterFullScreenChat(wideOnly: false)
        shot(app, "audit-\(name)-0before")
        act(app)
        for (index, wait) in [0.15, 0.45, 1.4].enumerated() {
            pause(wait)
            shot(app, "audit-\(name)-\(index + 1)after")
        }
        if settle {
            pause(1.5)
            shot(app, "audit-\(name)-4rest")
        }
        app.terminate()
    }

    /// Two pages in one tab (A, then B: Back has somewhere to go), Messages opened from the bar on
    /// its first chat, and the chat filling the window: Full Width beside the page where the pane
    /// shows, the full-screen surface elsewhere.
    func enterFullScreenChat(wideOnly: Bool, extra: [String] = []) throws -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainNoLaunchSearch"] + extra
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        let wide = app.windows.firstMatch.frame.width >= 600
        if wideOnly { try XCTSkipUnless(wide, "needs a wide screen (the side pane)") }
        app.go(to: server.address("/a"), heading: "Page A")
        app.go(to: server.address("/b"), heading: "Page B")
        let messages = app.buttons["bar.messages"].firstMatch
        XCTAssertTrue(messages.waitForHittable(5), "the bar's Messages")
        // The bar settles as the page finishes loading (the pill's Reload comes in): a tap in
        // that moment can land beside the button, so a second one follows if nothing opened.
        pause(0.5)
        tap(app, messages)
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        if !list.waitFor(timeout: 5) { tap(app, messages) }
        XCTAssertTrue(list.waitFor(timeout: 15), "Messages' list")
        pause(1)
        let rows = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'messages.pinned' OR identifier == 'messages.row'"))
        XCTAssertTrue(rows.firstMatch.waitFor(timeout: 10), "a chat's row")
        tap(app, rows.allElementsBoundByIndex.first { $0.isHittable } ?? rows.firstMatch)
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 30), "the chat")
        pause(1)
        let expand = app.buttons["sidePane.expand"].firstMatch
        if expand.exists, expand.isHittable {
            if expand.label == "Full Width" { tap(app, expand) }
            let pane = app.otherElements["sidePane"].firstMatch
            let width = app.windows.firstMatch.frame.width
            XCTAssertTrue(waitUntil(timeout: 5) { abs(pane.frame.width - width) <= 1 }, "the chat has the whole width")
        } else if wideOnly {
            XCTFail("the pane's Full Width button")
        }
        pause(1.2)
        return app
    }

    func tapIfThere(_ app: XCUIApplication, _ query: XCUIElement) {
        let element = query.firstMatch
        guard element.exists else { return }
        tap(app, element)
    }

    /// A tap at the element's frame in the window (the Duo's inner screen reports the app's frame
    /// in the screen's portrait axes).
    func tap(_ app: XCUIApplication, _ element: XCUIElement) {
        let window = app.windows.firstMatch
        let frame = element.frame
        guard window.exists, !frame.isEmpty else { return element.tap() }
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.midX - window.frame.minX, dy: frame.midY - window.frame.minY)).tap()
    }

    /// Every screen (the Duo lists both; the sheets step keeps the one that shows something).
    func shot(_ app: XCUIApplication, _ name: String) {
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
}

/// The switcher from a chat at Full Width (wide screens; elsewhere it skips).
@MainActor
final class ChatFullScreenTests: XCTestCase, ChatFullScreenSteps {
    var server: TestServer!
    var startOrientation: UIDeviceOrientation?
    override func setUp() async throws { try startServer() }
    override func tearDown() async throws { stopServer() }

    // MARK: The switcher from a full-width chat

    /// Tabs on the top bar over a Full Width chat: the switcher opens over the chat (it takes a
    /// touch: Done answers), and Done comes back to the chat as it was, the bar with it. Before
    /// the fix the switcher opened under the pane: the bar faded out, the chat stayed, and a tap
    /// where Done was landed in the chat.
    func testTabsOverAFullWidthChatShowsTheSwitcherAndDoneComesBack() throws {
        let app = try enterFullScreenChat(wideOnly: true)
        let window = app.windows.firstMatch.frame
        let pane = app.otherElements["sidePane"].firstMatch
        tap(app, app.tabsButton)
        let done = app.buttons["galleryDone"].firstMatch
        XCTAssertTrue(done.waitFor(timeout: 3), "the switcher's Done")
        pause(1)
        // A real touch where Done is drawn: under the pane it went to the chat.
        tap(app, done)
        XCTAssertTrue(done.waitForAbsence(timeout: 3), "Done took the touch: the switcher was on top")
        XCTAssertTrue(app.buttons["addressPill"].firstMatch.waitForHittable(3), "the bar is back")
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.exists, "back on the chat")
        XCTAssertEqual(pane.frame.width, window.width, accuracy: 1, "the chat still fills the window")
        app.terminate()
    }

    /// A card picked from that switcher is a page asked for: its page shows, and the chat steps
    /// back beside it (state rules, "The page with the pane over the whole width").
    func testACardPickedOverAFullWidthChatShowsItsPage() throws {
        let app = try enterFullScreenChat(wideOnly: true)
        let window = app.windows.firstMatch.frame
        let pane = app.otherElements["sidePane"].firstMatch
        tap(app, app.tabsButton)
        let card = app.descendants(matching: .any).matching(identifier: "tabCard").firstMatch
        XCTAssertTrue(card.waitFor(timeout: 3), "the page's card")
        pause(1)
        tap(app, card)
        XCTAssertTrue(app.buttons["galleryDone"].firstMatch.waitForAbsence(timeout: 3), "the card took the touch")
        XCTAssertTrue(app.webViews.staticTexts["Page B"].firstMatch.waitForHittable(3), "the page shows")
        XCTAssertTrue(waitUntil(timeout: 3) { pane.frame.width < window.width - 100 }, "the chat stepped back beside it (\(pane.frame))")
        XCTAssertTrue(app.buttons["addressPill"].firstMatch.waitForHittable(3), "the bar is back")
        app.terminate()
    }

    /// Back on the top bar over a Full Width chat moves the page, so the page comes into view
    /// with it: the chat steps back beside it (before, Back went back out of sight).
    func testBackOverAFullWidthChatShowsThePageItMoves() throws {
        let app = try enterFullScreenChat(wideOnly: true)
        let window = app.windows.firstMatch.frame
        let pane = app.otherElements["sidePane"].firstMatch
        tap(app, app.buttons["back"].firstMatch)
        XCTAssertTrue(app.webViews.staticTexts["Page A"].firstMatch.waitForHittable(5), "the page went back, in view")
        XCTAssertTrue(waitUntil(timeout: 3) { pane.frame.width < window.width - 100 }, "the chat stepped back beside it (\(pane.frame))")
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.exists, "the chat stays open")
        app.terminate()
    }

    /// The pill over a Full Width chat: the field is the page's, so the page comes forward with
    /// it (the chat steps back beside it) and the field opens as usual.
    func testThePillOverAFullWidthChatBringsThePageForward() throws {
        let app = try enterFullScreenChat(wideOnly: true)
        let window = app.windows.firstMatch.frame
        let pane = app.otherElements["sidePane"].firstMatch
        tap(app, app.buttons["addressPill"].firstMatch)
        XCTAssertTrue(app.textFields["searchField"].firstMatch.waitFor(timeout: 3), "the field opens")
        XCTAssertTrue(waitUntil(timeout: 3) { pane.frame.width < window.width - 100 }, "the chat stepped back (\(pane.frame))")
        app.terminate()
    }

    /// More over a Full Width chat: a page item (Reload) brings the page forward, then acts; an
    /// item that needs no page (Settings) acts in place, the chat still filling the window.
    func testMoreOverAFullWidthChatBringsThePageForwardOnlyForPageItems() throws {
        let app = try enterFullScreenChat(wideOnly: true)
        let window = app.windows.firstMatch.frame
        let pane = app.otherElements["sidePane"].firstMatch
        tap(app, app.buttons["more"].firstMatch)
        let settings = app.buttons["menu.settings"].firstMatch
        XCTAssertTrue(settings.waitFor(timeout: 3), "More's Settings")
        tap(app, settings)
        XCTAssertTrue(app.otherElements["settingsSheet"].firstMatch.waitFor(timeout: 5), "Settings opens")
        XCTAssertEqual(pane.frame.width, window.width, accuracy: 1, "the chat still fills the window under Settings")
        app.terminate()

        let again = try enterFullScreenChat(wideOnly: true)
        let pane2 = again.otherElements["sidePane"].firstMatch
        tap(again, again.buttons["more"].firstMatch)
        let reload = again.buttons["menu.reload"].firstMatch
        XCTAssertTrue(reload.waitFor(timeout: 3), "More's Reload")
        tap(again, reload)
        XCTAssertTrue(waitUntil(timeout: 4) { pane2.frame.width < window.width - 100 }, "Reload brought the page forward (\(pane2.frame))")
        XCTAssertTrue(again.webViews.staticTexts["Page B"].firstMatch.waitForHittable(5), "the page shows")
        again.terminate()
    }

    // MARK: Full Width and back

    /// The chat beside the page, at Full Width and beside it again: every line on screen is drawn
    /// as it was before. Short lines of the user's own keep their height at both widths and only
    /// move sideways: left at the wide column's edge, they were out of the pane, with empty room
    /// where they belong (owner, TestFlight 2026-12-28, the Duo's inner screen).
    func testEveryRowIsInItsPlaceAfterFullWidthAndBack() throws {
        let app = try enterFullScreenChat(wideOnly: true)
        let window = app.windows.firstMatch.frame
        let pane = app.otherElements["sidePane"].firstMatch
        let expand = app.buttons["sidePane.expand"].firstMatch
        func beside() {
            tap(app, expand)
            XCTAssertTrue(waitUntil(timeout: 5) { pane.frame.width < window.width - 100 }, "the chat is beside the page")
            pause(1.5)
        }
        beside()
        let field = app.descendants(matching: .any)["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitForHittable(5), "the message field")
        tap(app, field)
        let lines = (10..<28).map { "Row \($0)" }
        for (index, line) in lines.enumerated() {
            field.typeText(index % 5 == 3 ? line + " takes several lines beside the page and fewer over the whole width" : line)
            tap(app, app.buttons["chat.composer.send"].firstMatch)
        }
        let last = row(lines.last!, in: app)
        XCTAssertTrue(last.waitFor(timeout: 10), "the last line sent")
        pause(2)
        let before = drawn(lines, in: app)
        shot(app, "width-1beside")
        // Three have room over the keyboard on the open Duo's landscape screen.
        XCTAssertGreaterThan(before.count, 2, "the lines on screen")
        for (line, picture) in before {
            // A picture of nothing (the Duo's other screen, dark) would match any other.
            XCTAssertGreaterThan((picture.max() ?? 0) - (picture.min() ?? 0), 0.4, "\(line) is seen before the change")
        }
        let divider = app.descendants(matching: .any)["sidePane.divider"].firstMatch
        /// The divider's handle, dragged to `x` in the window.
        func drag(to x: CGFloat) {
            let from = window.origin, handle = divider.frame
            let start = app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: handle.midX - from.x, dy: handle.midY - from.y))
            start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: x - handle.midX, dy: 0)), withVelocity: 600, thenHoldForDuration: 0.2)
        }
        for (way, rest) in [("after a rest", 1.5), ("at once", 0.1), ("by the divider", 1.5)] {
            if way == "by the divider" { drag(to: window.minX + 4) } else { tap(app, expand) }
            XCTAssertTrue(waitUntil(timeout: 5) { abs(pane.frame.width - window.width) <= 1 }, "the chat has the whole width")
            pause(rest)
            shot(app, "width-2full-\(way)")
            beside()
            shot(app, "width-3back-\(way)")
            let list = app.descendants(matching: .any)["chat.messages"].firstMatch.frame
            XCTAssertLessThanOrEqual(list.width, pane.frame.width + 1, "\(way): the column fits its pane")
            let after = drawn(lines, in: app)
            for (line, picture) in before {
                guard let now = after[line], now.count == picture.count else {
                    XCTFail("\(way): \(line) is not on screen as it was")
                    continue
                }
                let off = zip(picture, now).reduce(0) { $0 + abs($1.0 - $1.1) } / Double(max(1, picture.count))
                print("WIDTH \(way) \(line) off \(off)")
                XCTAssertLessThan(off, 0.05, "\(way): \(line) is drawn elsewhere")
            }
        }
        app.terminate()
    }

    private func row(_ line: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'chat.bubble.own' AND label CONTAINS %@", line)).firstMatch
    }

    /// The light of each line's row on screen, a value a point, for the rows whole in view.
    private func drawn(_ lines: [String], in app: XCUIApplication) -> [String: [Double]] {
        let list = app.descendants(matching: .any)["chat.messages"].firstMatch.frame
        let window = app.windows.firstMatch.frame.size
        // The screen the app is on: an open Duo lists the outer one too, dark (as
        // `CountdownHoldTests`).
        let taken = XCUIScreen.screens.lazy.compactMap { screen -> UIImage? in
            let shot = screen.screenshot()
            return UIImage(data: shot.pngRepresentation, scale: shot.image.scale)
        }.first { abs($0.size.width - window.width) < 2 && abs($0.size.height - window.height) < 2 }
        guard let taken else {
            XCTFail("no screen's picture is the app's window (\(window))")
            return [:]
        }
        // Drawn upright into pixels of the test's own, one a point: on the open Duo a picture's
        // `cgImage` lies sideways, and a cut of it is another part of the screen.
        let width = Int(window.width), height = Int(window.height)
        var data = [UInt8](repeating: 0, count: width * height * 4)
        data.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(
                data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return }
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            UIGraphicsPushContext(context)
            taken.draw(in: CGRect(x: 0, y: 0, width: width, height: height))
            UIGraphicsPopContext()
        }
        // The open Duo turned to portrait hands its picture over upside down and says it is upright
        // (as scripts/matrix.sh has it): read from the other end.
        let turned = isDuoDevice && height > width && taken.imageOrientation == .up
        func light(_ x: Int, _ y: Int) -> Double {
            let pixel = turned ? (height - 1 - y) * width + width - 1 - x : y * width + x
            return Double(data[pixel * 4 + 1]) / 255
        }
        var found: [String: [Double]] = [:]
        for line in lines {
            let element = row(line, in: app)
            guard element.exists else { continue }
            let place = element.frame.integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
            guard list.contains(place.insetBy(dx: 1, dy: 1)) else { continue }
            found[line] = (Int(place.minY)..<Int(place.maxY)).flatMap { y in
                (Int(place.minX)..<Int(place.maxX)).map { light($0, y) }
            }
        }
        return found
    }
}

/// The Duo's outer screen: Messages fills the window beside the vertical bar, whose page buttons
/// rest, dim in their places; Messages, selected, is the way back (owner, 2026-12-22). Elsewhere
/// (no vertical bar) they skip.
@MainActor
final class ChatFullScreenOuterTests: XCTestCase, ChatFullScreenSteps {
    var server: TestServer!
    var startOrientation: UIDeviceOrientation?
    override func setUp() async throws { try startServer() }
    override func tearDown() async throws { stopServer() }

    /// The page's buttons in the vertical bar that work on Page B (Forward has nowhere to go).
    private static let pageButtons = ["back", "tabs", "newTab", "more"]

    private func enterOuter(extra: [String] = []) throws -> XCUIApplication {
        let app = try enterFullScreenChat(wideOnly: false, extra: extra)
        let narrow = app.windows.firstMatch.frame.width < 600
        try XCTSkipUnless(isDuoDevice && narrow, "needs the Duo's vertical bar (the outer screen)")
        XCTAssertTrue(app.tabsButton.exists, "the vertical bar stays beside Messages")
        return app
    }

    private func chat(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["chat.conversation"].firstMatch
    }

    /// Every page button is in the bar and off, Messages on and selected.
    private func assertRests(_ app: XCUIApplication, _ when: String) {
        for id in Self.pageButtons + ["forward"] {
            let button = app.buttons[id].firstMatch
            XCTAssertTrue(waitUntil(timeout: 3) { button.exists && !button.isEnabled }, "\(id) rests \(when)")
        }
        let messages = app.buttons["bar.messages"].firstMatch
        XCTAssertTrue(messages.isEnabled && messages.isSelected, "Messages is on and selected \(when)")
    }

    /// Every page button works again (Forward as the page has it), Messages no longer selected.
    private func assertWorks(_ app: XCUIApplication, _ when: String) {
        for id in Self.pageButtons {
            let button = app.buttons[id].firstMatch
            XCTAssertTrue(waitUntil(timeout: 3) { button.exists && button.isEnabled }, "\(id) works \(when)")
        }
    }

    /// Beside a chat the page's buttons take no tap and no hold, and nothing moves; Messages goes
    /// back to the page, and they work.
    func testThePagesButtonsRestBesideMessagesAndComeBack() throws {
        let app = try enterOuter()
        assertRests(app, "beside a chat")
        let all = Self.pageButtons + ["forward", "bar.messages"]
        let places = all.map { app.buttons[$0].firstMatch.frame }
        for id in Self.pageButtons {
            tap(app, app.buttons[id].firstMatch)
            pause(0.6)
            XCTAssertTrue(chat(app).isHittable, "a tap on \(id) does nothing")
        }
        for id in ["tabs", "newTab", "back"] {
            let frame = app.buttons[id].firstMatch.frame, window = app.windows.firstMatch
            window.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: frame.midX - window.frame.minX, dy: frame.midY - window.frame.minY))
                .press(forDuration: 1.2)
            pause(0.4)
            for item in ["menu.newTab", "newTabMenu.private", "history.-1"] {
                XCTAssertFalse(app.buttons[item].firstMatch.exists, "a hold on \(id) opens no menu (\(item))")
            }
            XCTAssertTrue(chat(app).isHittable, "a hold on \(id) does nothing")
        }
        tap(app, app.buttons["bar.messages"].firstMatch)
        XCTAssertTrue(chat(app).waitForAbsence(timeout: 5), "Messages went down")
        assertWorks(app, "back on the page")
        XCTAssertFalse(app.buttons["bar.messages"].firstMatch.isSelected)
        XCTAssertEqual(all.map { app.buttons[$0].firstMatch.frame }, places, "the bar kept its shape")
        XCTAssertTrue(app.webViews.staticTexts["Page B"].firstMatch.waitForHittable(5), "the page is where it was")
        tap(app, app.buttons["back"].firstMatch)
        XCTAssertTrue(app.webViews.staticTexts["Page A"].firstMatch.waitForHittable(5), "Back moves it")
        app.terminate()
    }

    /// A link from another app closes Messages: the page's buttons work with it.
    func testALinkFromOutsideBringsThePagesButtonsBack() throws {
        let app = try enterOuter()
        assertRests(app, "beside a chat")
        let scheme = try XCTUnwrap(Bundle(for: Self.self).object(forInfoDictionaryKey: "PlainLinkScheme") as? String)
        var link = try XCTUnwrap(URLComponents(string: "\(scheme)://open"))
        link.queryItems = [URLQueryItem(name: "url", value: "http://" + server.address("/long")), URLQueryItem(name: "from", value: "app")]
        // To the running app (`app.open` would launch it again).
        XCUIDevice.shared.system.open(try XCTUnwrap(link.url))
        let confirm = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"]
        XCTAssertTrue(waitUntil(timeout: 15) {
            if confirm.exists { confirm.tap() }
            return app.webViews.staticTexts["Long Read"].firstMatch.exists
        }, "the link's page")
        for id in ["tabs", "newTab", "more"] {
            let button = app.buttons[id].firstMatch
            XCTAssertTrue(waitUntil(timeout: 3) { button.exists && button.isEnabled }, "\(id) works on the link's page")
        }
        app.terminate()
    }

    /// Unfolded with the chat open, the top bar's buttons work beside it; folded again they rest;
    /// turned and back too; and Messages brings them back. The job folds and turns the Duo through
    /// Device Hub, as for `DuoReturnLayoutTests` (`TEST_RUNNER_PLAIN_DUO_STEPS=1`); elsewhere it skips.
    func testUnfoldingAndFoldingWithAChatOpen() throws {
        try XCTSkipUnless(isDuoDevice && ProcessInfo.processInfo.environment["PLAIN_DUO_STEPS"] == "1", "the Duo, folded by the job through Device Hub")
        let app = try enterOuter()
        assertRests(app, "before the unfold")
        step(app, 1, "O") { app.windows.firstMatch.frame.width >= 600 }
        XCTAssertTrue(waitUntil(timeout: 5) { app.windows.firstMatch.frame.width >= 600 }, "the inner screen")
        XCTAssertTrue(chat(app).exists, "the chat is in the pane")
        assertWorks(app, "unfolded")
        step(app, 2, "C") { app.windows.firstMatch.frame.width < 600 }
        XCTAssertTrue(waitUntil(timeout: 5) { app.windows.firstMatch.frame.width < 600 }, "the outer screen")
        XCTAssertTrue(chat(app).waitForHittable(5), "the chat fills the window again")
        assertRests(app, "folded with the chat open")
        step(app, 3, "R,R,R,R")
        assertRests(app, "turned all the way round")
        tap(app, app.buttons["bar.messages"].firstMatch)
        XCTAssertTrue(chat(app).waitForAbsence(timeout: 5), "Messages went down")
        assertWorks(app, "back on the page")
        shot(app, "fold-4-page")
        app.terminate()
    }

    /// Asks the job for `steps`, then waits for `done` (a busy Device Hub takes its time), or for
    /// the time the steps take where nothing on screen tells.
    private func step(_ app: XCUIApplication, _ n: Int, _ steps: String, until done: (() -> Bool)? = nil) {
        print("DUOSTEP \(n) \(steps)")
        if let done {
            _ = waitUntil(timeout: 90, done)
            pause(3)
        } else {
            pause(Double(steps.split(separator: ",").count) * 8 + 4)
        }
        shot(app, "fold-\(n)")
    }

    /// With the keyboard up the vertical bar is short: Messages, the way back, stays.
    func testMessagesStaysInTheShortBarWhileTyping() throws {
        let app = try enterOuter()
        let field = app.descendants(matching: .any)["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 3))
        tap(app, field)
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5), "the keyboard")
        pause(1)
        XCTAssertTrue(app.buttons["bar.messages"].firstMatch.waitForHittable(3), "Messages stays in the short bar")
        XCTAssertTrue(app.buttons["bar.messages"].firstMatch.isEnabled)
        app.terminate()
    }
}

/// The audit's captures (on request only): each control and gesture from a chat filling the window.
@MainActor
final class ChatFullScreenCaptureTests: XCTestCase, ChatFullScreenSteps {
    var server: TestServer!
    var startOrientation: UIDeviceOrientation?
    override func setUp() async throws { try startServer() }
    override func tearDown() async throws { stopServer() }

    // MARK: Audit captures (on request only)

    /// The bar beside Messages, step by step: the page, the list, a chat, its keyboard, the page
    /// again; then the places that are sheets (they cover the bar): Messages' Passport, Settings,
    /// History, Reading List and Favorites.
    func testBarBesideMessages() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try enterFullScreenChat(wideOnly: false)
        try XCTSkipUnless(isDuoDevice && app.windows.firstMatch.frame.width < 600, "the Duo's outer screen")
        shot(app, "rest-3-chat")
        tap(app, app.descendants(matching: .any)["chat.composer.field"].firstMatch)
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5), "the keyboard")
        pause(1)
        shot(app, "rest-4-keyboard")
        app.terminate()

        let list = XCUIApplication.introSeen()
        list.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainNoLaunchSearch"]
        list.launch()
        XCTAssertTrue(list.waitForFirstScreen())
        list.go(to: server.address("/a"), heading: "Page A")
        list.go(to: server.address("/b"), heading: "Page B")
        pause(1)
        shot(list, "rest-1-page")
        tap(list, list.buttons["bar.messages"].firstMatch)
        XCTAssertTrue(list.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 15), "Messages' list")
        pause(1.5)
        shot(list, "rest-2-list")
        let back = list.buttons["bar.messages"].firstMatch
        XCTAssertTrue(back.waitForHittable(3), "Messages, the way back")
        tap(list, back)
        XCTAssertTrue(list.descendants(matching: .any)["messages.list"].firstMatch.waitForAbsence(timeout: 5), "back on the page")
        pause(1)
        shot(list, "rest-5-page-again")
        for place in ["menu.settings", "menu.history", "menu.readingList", "menu.editFavorites"] {
            tap(list, list.buttons["more"].firstMatch)
            let item = list.buttons[place].firstMatch
            XCTAssertTrue(item.waitFor(timeout: 5), place)
            tap(list, item)
            pause(1.5)
            shot(list, "sheet-" + place.dropFirst(5))
            list.buttons["Done"].firstMatch.tap()
            pause(1)
        }
        list.terminate()

        let account = XCUIApplication.introSeen()
        account.launchArguments += ["-PlainPassport", "home", "-PlainNoLaunchSearch"]
        account.launch()
        XCTAssertTrue(account.descendants(matching: .any)["passport"].firstMatch.waitFor(timeout: 20), "the Passport")
        pause(1.5)
        shot(account, "sheet-passport")
        account.terminate()
    }

    func testAudit01Rest() throws { try audit("rest") { _ in } }

    func testAudit02Tabs() throws {
        try audit("tabs") { app in
            guard app.tabsButton.exists else { return XCTContext.runActivity(named: "no Tabs button") { _ in } }
            self.tap(app, app.tabsButton)
        }
    }

    func testAudit03TabsThenDone() throws {
        try audit("tabs-done", settle: false) { app in
            guard app.tabsButton.exists else { return }
            self.tap(app, app.tabsButton)
            pause(1.5)
            self.shot(app, "audit-tabs-done-gallery")
            let done = app.buttons["galleryDone"].firstMatch
            if done.waitFor(timeout: 2) { self.tap(app, done) }
        }
    }

    func testAudit04Back() throws { try audit("back") { app in self.tapIfThere(app, app.buttons["back"]) } }

    func testAudit05Pill() throws { try audit("pill") { app in self.tapIfThere(app, app.buttons["addressPill"]) } }

    func testAudit06More() throws { try audit("more") { app in self.tapIfThere(app, app.buttons["more"]) } }

    func testAudit07MessagesButton() throws { try audit("messages") { app in self.tapIfThere(app, app.buttons["bar.messages"]) } }

    func testAudit08NewTab() throws { try audit("newtab") { app in self.tapIfThere(app, app.buttons["newTab"]) } }

    func testAudit09Composer() throws {
        try audit("composer") { app in
            self.tapIfThere(app, app.descendants(matching: .any)["chat.composer.field"])
        }
    }

    func testAudit10ChatBack() throws { try audit("chatback") { app in self.tapIfThere(app, app.buttons["chat.back"]) } }

    func testAudit11Rotate() throws {
        try audit("rotate") { _ in
            let now = XCUIDevice.shared.orientation
            self.startOrientation = now
            XCUIDevice.shared.orientation = now.isPortrait ? .landscapeLeft : .portrait
        }
    }

    func testAudit12PillSwipe() throws {
        try audit("pillswipe") { app in
            let pill = app.buttons["addressPill"].firstMatch
            guard pill.exists, pill.isHittable else { return }
            pill.swipeRight()
        }
    }

    func testAudit13PillSwipeUp() throws {
        try audit("pillswipeup") { app in
            let pill = app.buttons["addressPill"].firstMatch
            guard pill.exists, pill.isHittable else { return }
            pill.swipeUp()
        }
    }

    func testAudit14LeadingEdge() throws {
        try audit("leadingedge") { app in
            let window = app.windows.firstMatch
            let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.5))
            start.press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5)))
        }
    }

    func testAudit15TrailingEdge() throws {
        try audit("trailingedge") { app in
            let window = app.windows.firstMatch
            let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.995, dy: 0.5))
            start.press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5)))
        }
    }

    func testAudit16ShowPage() throws {
        try audit("showpage") { app in self.tapIfThere(app, app.buttons["sidePane.expand"]) }
    }

    func testAudit17TabsHold() throws {
        try audit("tabshold") { app in
            guard app.tabsButton.exists, app.tabsButton.isHittable else { return }
            app.tabsButton.press(forDuration: 1)
        }
    }

    func testAudit18Forward() throws { try audit("forward") { app in self.tapIfThere(app, app.buttons["forward"]) } }

    /// The new flow as a strip, the motion at 15 % so the shots follow it: Tabs over the chat,
    /// the switcher fading in over it, Done, and the chat with its bar back.
    func testAudit19StripTabsAndDone() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try enterFullScreenChat(wideOnly: false, extra: ["-PlainAnimationSpeed", "0.15"])
        guard app.tabsButton.exists else { return app.terminate() }
        shot(app, "strip-00")
        tap(app, app.tabsButton)
        for frame in 1...10 { shot(app, String(format: "strip-%02d", frame)) }
        let done = app.buttons["galleryDone"].firstMatch
        if done.waitFor(timeout: 5) { pause(2); tap(app, done) }
        for frame in 11...22 { shot(app, String(format: "strip-%02d", frame)) }
        app.terminate()
    }
}

@MainActor
private extension XCUIElement {
    /// True as soon as the element is there and takes a touch, false after `timeout`.
    func waitForHittable(_ timeout: TimeInterval) -> Bool {
        waitUntil(timeout: timeout) { exists && isHittable }
    }
}
