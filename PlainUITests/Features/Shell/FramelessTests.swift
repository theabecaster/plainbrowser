import XCTest

/// Frameless mode (docs/research/frameless-plan.md): the icon that comes up as the bar goes away
/// while reading, the page alone on screen, and the tap on the bottom edge that brings the bars back.
@MainActor
final class FramelessTests: XCTestCase {
    private var server: TestServer!
    /// Across the class: the job knows a fold by its number.
    private static var folds = 0

    private func launch(_ path: String = "/long", heading: String = "Long Read", isPrivate: Bool = false, behind: String? = nil, iconAgain: Bool = true, _ extra: [String] = []) throws -> XCUIApplication {
        continueAfterFailure = false
        server = try startTestServer()
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainIntroSeen", "YES", "-PlainPaneProbe", isPrivate ? "-PlainOpenPrivate" : "-PlainOpen",
                                ([behind, path].compactMap { $0 }.map { "http://" + server.address($0) }).joined(separator: ",")] + extra
        // The icon comes once on a site; the tests of the way in and back take it many times.
        if iconAgain { app.launchArguments.append("-PlainFramelessIconAgain") }
        app.launch()
        XCTAssertTrue(app.webViews.staticTexts[heading].waitFor(timeout: 20), "the page did not load")
        XCTAssertTrue(app.webViews.staticTexts[heading].waitForStableFrame(), "the page settled at its top")
        return app
    }

    private func barShows(_ app: XCUIApplication) -> Bool {
        let pill = app.buttons["addressPill"].firstMatch
        guard pill.exists else { return false }
        // On its way off the screen it has no point to tap, and asking for one fails the test.
        let frame = pill.frame
        guard app.windows.firstMatch.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) else { return false }
        return pill.isHittable
    }

    private func tapEdge(_ app: XCUIApplication) {
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 1)).withOffset(CGVector(dx: 0, dy: -36)).tap()
    }

    private func shot(_ name: String) {
        for screen in XCUIScreen.screens {
            // The size names the screen for `scripts/matrix.sh` (the Duo has two).
            let picture = screen.screenshot()
            let attachment = XCTAttachment(screenshot: picture)
            attachment.name = "frameless-\(name)-\(Int(picture.image.size.width))x\(Int(picture.image.size.height))"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    /// The first paragraph with its top on screen, and where.
    private func readingLine(_ app: XCUIApplication, below top: CGFloat = 200) -> (label: String, y: CGFloat)? {
        app.webViews.firstMatch.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Paragraph'"))
            .allElementsBoundByIndex.prefix(60).map { (label: $0.label, y: $0.frame.minY) }.first { $0.y > top }
    }

    /// The paragraph by its start: a query takes no more than 128 characters.
    private func line(_ label: String, in app: XCUIApplication) -> XCUIElement {
        app.webViews.firstMatch.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", String(label.prefix(16)))).firstMatch
    }

    private func enter(_ app: XCUIApplication) {
        app.webViews.firstMatch.swipeUp(velocity: .fast)
        let icon = app.buttons["framelessButton"]
        let isUp = icon.waitFor(timeout: 5)
        if !isUp { shot("no-icon") }
        let probe = app.descendants(matching: .any)["duo.paneProbe"].firstMatch
        XCTAssertTrue(isUp, "the icon comes up with the pause; \(isUp ? "" : probe.value as? String ?? "")")
        shot("icon")
        icon.tap()
        XCTAssertTrue(icon.waitForNonExistence(timeout: 3), "the icon goes with the bars")
        XCTAssertFalse(barShows(app), "nothing of the bar shows")
    }

    /// The icon with the hidden bar, in, both ends of the page, and back by the bottom edge.
    func testInBothEndsAndBack() throws {
        let app = try launch()
        enter(app)
        let page = app.webViews.firstMatch
        XCTAssertTrue(waitUntil(timeout: 5) { app.webViews.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Paragraph'")).firstMatch.exists })
        pause(1.5)
        shot("frameless")
        for _ in 0..<14 { page.swipeUp(velocity: .fast) }
        XCTAssertFalse(barShows(app), "the page's end brings nothing back")
        shot("end")
        for _ in 0..<16 where !app.webViews.staticTexts["Long Read"].isHittable { page.swipeDown(velocity: .fast) }
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].isHittable, "the page's top")
        XCTAssertFalse(barShows(app), "the page's top brings nothing back")
        shot("top")
        page.swipeUp(velocity: .slow)
        pause(1.5)
        // The topmost one: each paragraph above another adds its own new lines to that one's way.
        let before = try XCTUnwrap(readingLine(app, below: 40))
        let width = page.frame.width
        tapEdge(app)
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) }, "a tap on the bottom edge brings the bar back")
        pause(0.5)
        shot("back")
        let after = line(before.label, in: app).frame.minY
        // Where the page gives a column back (the Duo's outer screen) its lines wrap again: the line
        // read stays on screen near its place. Elsewhere nothing moves.
        let accuracy: CGFloat = abs(page.frame.width - width) > 1 ? 35 : 1
        XCTAssertEqual(after, before.y, accuracy: accuracy, "the lines being read stay where they were")
    }

    /// Only a clean tap on the bottom edge is the way back: a scroll that begins there, a long press
    /// and a swipe along it leave Plain frameless, and one tap after them brings the bar back.
    func testOnlyATapOnTheEdgeComesBack() throws {
        let app = try launch()
        enter(app)
        pause(1.5)
        let window = app.windows.firstMatch
        func edge(_ x: CGFloat) -> XCUICoordinate {
            window.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 1)).withOffset(CGVector(dx: 0, dy: -36))
        }
        let before = try XCTUnwrap(readingLine(app))
        edge(0.4).press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5)))
        pause(1)
        XCTAssertFalse(barShows(app), "a scroll from the edge is the page's")
        XCTAssertLessThan(line(before.label, in: app).frame.minY, before.y - 50, "and it scrolls")
        edge(0.3).press(forDuration: 0.05, thenDragTo: edge(0.7))
        pause(0.5)
        XCTAssertFalse(barShows(app), "a swipe along the edge does nothing")
        edge(0.4).press(forDuration: 1)
        pause(0.5)
        XCTAssertFalse(barShows(app), "a long press is the page's")
        shot("long-press")
        // Whatever the long press selected goes with a tap on the page.
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        pause(0.5)
        edge(0.4).tap()
        XCTAssertTrue(waitUntil(timeout: 2) { self.barShows(app) }, "the first tap brings the bar back")
    }

    /// Passed over three times in a row, the icon comes by itself once on a site, whatever the bar and the pages do
    /// after it, and once more where Plain ended the mode itself. More has the same way in.
    func testTheIconComesOncePerSite() throws {
        let app = try launch("/frameless", heading: "Frameless Page", iconAgain: false, ["-framelessIcon.passedOverInARow", "3"])
        let page = app.webViews.firstMatch, icon = app.buttons["framelessButton"]
        read(app)
        XCTAssertTrue(app.waitForNote("framelessOffer", after: 0, timeout: 4), "the first time on the site")
        XCTAssertTrue(icon.waitForNonExistence(timeout: 10), "it leaves by itself")
        page.swipeDown(velocity: .fast)
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) })
        pause(0.7)
        page.swipeUp(velocity: .fast)
        XCTAssertTrue(waitUntil(timeout: 3) { !self.barShows(app) })
        app.webViews.firstMatch.swipeDown(velocity: .fast)
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) })
        pause(0.7)
        app.submit(server.address("/frameless"))
        XCTAssertTrue(app.webViews.staticTexts["Frameless Page"].waitFor(timeout: 10))
        pause(1)
        page.swipeUp(velocity: .fast)
        XCTAssertTrue(waitUntil(timeout: 3) { !self.barShows(app) })
        pause(2)
        XCTAssertEqual(app.noted("framelessOffer"), 1, "not for the bar's next hide, nor for the site's next page")
        app.webViews.firstMatch.swipeDown(velocity: .fast)
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) })

        hideControlsFromMore(app)
        page.links["Elsewhere"].firstMatch.tap()
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 5))
        XCTAssertTrue(app.waitForNote("framelessOffer", after: 1, timeout: 3), "Plain ended it: the icon comes back once")
        XCTAssertTrue(icon.waitForNonExistence(timeout: 8))
        app.submit(server.address("/long").replacingOccurrences(of: "localhost", with: "127.0.0.1"))
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 10))
        pause(1)
        page.swipeUp(velocity: .fast)
        XCTAssertTrue(waitUntil(timeout: 3) { !self.barShows(app) })
        pause(2)
        XCTAssertEqual(app.noted("framelessOffer"), 2, "and not on the next page there")
    }

    /// Nothing comes between quick flicks. With the first pause it does, saying what it is; a scroll takes it away
    /// and, that soon, the next pauses have it again, three times in all; a tap on the page leaves it. Taken once it is
    /// the circle. Each new page has it.
    func testTheIconComesWithAPause() throws {
        var app = try launch(iconAgain: false)
        let icon = app.buttons["framelessButton"]
        if try flicks(app, 4) { XCTAssertEqual(app.noted("framelessOffer") ?? 0, 0, "not while the page moves") }
        XCTAssertTrue(offered(app, after: 0), "with the pause")
        read(app)
        XCTAssertFalse(icon.exists, "a scroll takes it away")
        XCTAssertTrue(offered(app, after: 1), "the next pause")
        XCTAssertGreaterThan(icon.frame.width, 100, "with its words")
        XCTAssertGreaterThanOrEqual(icon.frame.height, 44)
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).tap()
        pause(0.5)
        XCTAssertTrue(icon.exists, "a tap on the page leaves it")
        shot("words")
        pause(1.5)
        read(app)
        XCTAssertFalse(icon.exists)
        pause(2)
        XCTAssertEqual(app.noted("framelessOffer"), 2, "it was there to be read")
        app.terminate()

        // Reduce Motion: it fades, and rests and goes as ever.
        app = try launch(iconAgain: false, ["-PlainReduceMotion"])
        read(app)
        XCTAssertTrue(offered(app, after: 0))
        XCTAssertTrue(icon.waitForNonExistence(timeout: 9), "gone after its time")
        app.terminate()

        app = try launch(iconAgain: false, ["-framelessIcon.wasTaken", "YES"])
        read(app)
        XCTAssertTrue(app.waitForNote("framelessOffer", after: 0, timeout: 4))
        XCTAssertEqual(icon.frame.width, 48, accuracy: 1, "the circle")
        shot("circle")
        XCTAssertTrue(icon.waitForNonExistence(timeout: 8), "it leaves by itself")
        app.webViews.firstMatch.swipeDown(velocity: .fast)
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) })
        pause(0.7)
        app.submit(server.address("/frameless"))
        XCTAssertTrue(app.webViews.staticTexts["Frameless Page"].waitFor(timeout: 10))
        pause(1)
        read(app)
        XCTAssertTrue(app.waitForNote("framelessOffer", after: 1, timeout: 4), "the site's next page")
    }

    /// It stands above what the page holds in place, on a page that still loads too, whatever scrolls by below it. The
    /// page's own move takes it away. Passed over ten times in a row it never comes by itself again; More still has it.
    func testTheIconKeepsOutOfTheWay() throws {
        var app = try launch("/frameless-chat", heading: "With a Chat", iconAgain: false)
        let icon = app.buttons["framelessButton"]
        func standsAboveTheChat(_ name: String, after count: Int) {
            XCTAssertTrue(offered(app, after: count), name)
            XCTAssertTrue(icon.waitForStableFrame())
            let place = icon.frame
            shot(name)
            let chat = app.webViews.buttons["Chat"].firstMatch.frame
            XCTAssertLessThanOrEqual(place.maxY, chat.minY, "\(name): \(place) over \(chat)")
            XCTAssertGreaterThan(place.maxY, chat.minY - 20, "\(name): just above it")
        }
        read(app)
        // On a phone on its side the chat reaches up to the screen's middle: no icon comes there.
        if app.windows.firstMatch.frame.height < 500 {
            XCTAssertTrue(app.waitForNote("framelessNoRoom", after: 0, timeout: 6), "no room for it")
            XCTAssertFalse(icon.exists)
            return
        }
        standsAboveTheChat("above-a-chat", after: 0)
        app.webViews.firstMatch.swipeDown(velocity: .fast)
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) })
        // At a larger page size the page counts in other pixels.
        app.openSiteSettings()
        XCTAssertTrue(app.buttons["menu.zoomIn"].waitFor(timeout: 3))
        for _ in 0..<3 { app.buttons["menu.zoomIn"].tap() }
        for _ in 0..<2 where app.otherElements["pageSheet"].exists {
            // The menu covers the middle of a small screen.
            if app.chromeOnTop { app.tapOutsideOverlay() } else { app.tapInWindow(CGVector(dx: 0.05, dy: 0.1)) }
            pause(0.7)
        }
        app.submit(server.address("/frameless-moves"))
        XCTAssertTrue(app.webViews.staticTexts["It Moves"].waitFor(timeout: 10))
        pause(1)
        read(app)
        XCTAssertTrue(offered(app, after: 1), "with links and a frame below it")
        // It rises 12 pt into place.
        XCTAssertTrue(icon.waitForStableFrame())
        XCTAssertEqual(icon.frame.maxY, app.windows.firstMatch.frame.maxY - 52, accuracy: 1, "at its usual place")
        shot("over-links")
        XCTAssertTrue(icon.waitForNonExistence(timeout: 4), "the page moved by itself: the icon goes before its time")
        // A wide pane lays a page this large out again as its load ends, and the icon goes with that.
        if app.windows.firstMatch.frame.width < 700 {
            app.webViews.firstMatch.swipeDown(velocity: .fast)
            XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) })
            app.submit(server.address("/frameless-chat"))
            XCTAssertTrue(app.webViews.staticTexts["With a Chat"].waitFor(timeout: 10))
            pause(1)
            read(app)
            standsAboveTheChat("above-a-larger-chat", after: 2)
        }
        app.terminate()

        app = try launch(iconAgain: false, ["-framelessIcon.passedOverInARow", "10"])
        read(app)
        XCTAssertTrue(waitUntil(timeout: 3) { !self.barShows(app) })
        pause(2)
        XCTAssertEqual(app.noted("framelessOffer") ?? 0, 0, "it gave up")
        app.webViews.firstMatch.swipeDown(velocity: .fast)
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) })
        hideControlsFromMore(app)
        tapEdge(app)
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) }, "the bottom edge brings it back")
    }

    /// What a page does as it is asked for a place: a narrow button of its own is seen, and a shift is waited out.
    func testTheIconFindsItsPlace() throws {
        let app = try launch("/frameless-narrow", heading: "One Narrow Button", iconAgain: false)
        let icon = app.buttons["framelessButton"]
        read(app)
        XCTAssertTrue(offered(app, after: 0))
        pause(0.5)
        XCTAssertLessThanOrEqual(icon.frame.maxY, app.webViews.buttons["Narrow"].firstMatch.frame.minY, "above the narrow button")
        shot("above-a-narrow-button")
        app.webViews.firstMatch.swipeDown(velocity: .fast)
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) })

        app.submit(server.address("/frameless-shifts"))
        XCTAssertTrue(app.webViews.staticTexts["It Shifts"].waitFor(timeout: 10))
        pause(1)
        read(app)
        // The page shifts within the first second.
        pause(2.5)
        XCTAssertTrue(icon.exists, "the shift did not lose it")
        shot("after-a-shift")
    }

    /// The words in a private tab, in Spanish and at the largest text: at most 60 % of the page's width, else the circle.
    func testTheIconsWordsFit() throws {
        let largest = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        let spanish = ["-AppleLanguages", "(es-419)", "-AppleLocale", "es_MX"]
        for (name, extra, isPrivate) in [
            ("default", [], false), ("largest", largest, false), ("private", [], true), ("spanish", spanish, false),
            ("spanish-largest", largest + spanish, false), ("right-to-left", ["-AppleTextDirection", "YES", "-NSForceRightToLeftWritingDirection", "YES"], false),
        ] {
            let app = try launch(isPrivate: isPrivate, extra)
            read(app)
            let icon = app.buttons["framelessButton"]
            XCTAssertTrue(icon.waitFor(timeout: 5), name)
            pause(0.5)
            print("FRAMELESS words \(name): \(icon.frame) in \(app.windows.firstMatch.frame.size)")
            XCTAssertLessThanOrEqual(icon.frame.width, app.webViews.firstMatch.frame.width * 0.6 + 1, name)
            if name == "spanish" { XCTAssertGreaterThan(icon.frame.width, 100, "with its words on every iPhone") }
            XCTAssertGreaterThanOrEqual(icon.frame.height, 44, name)
            if name == "right-to-left" { XCTAssertLessThan(icon.frame.midX, app.windows.firstMatch.frame.midX, "at the trailing side") }
            shot("words-\(name)")
            app.terminate()
        }
    }

    /// Flicks 0.35 s apart, in one event record: XCUITest's own swipes each wait until the page has stopped.
    ///
    /// False on the open Duo: such touches do not move on its inner screen, so XCTest's own swipes stand in, with
    /// pauses between them.
    private func flicks(_ app: XCUIApplication, _ count: Int) throws -> Bool {
        let window = app.windows.firstMatch
        // The record below knows the screen upright only (a narrow window on an iPad on its side).
        let screen = XCUIScreen.main.screenshot().image.size
        if window.frame.width > window.frame.height || screen.width > screen.height {
            for _ in 0..<count { app.webViews.firstMatch.swipeUp(velocity: .fast) }
            return false
        }
        func point(_ y: CGFloat) -> CGPoint { window.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: y)).screenPoint }
        // Short ones: the icon stays away from the page's last screen.
        let low = point(0.75), high = point(0.5)
        typealias MakeRecord = @convention(c) (NSObject, Selector, NSString, Int) -> NSObject
        typealias MakePath = @convention(c) (NSObject, Selector, CGPoint, Double) -> NSObject
        typealias Move = @convention(c) (NSObject, Selector, CGPoint, Double) -> Void
        typealias Lift = @convention(c) (NSObject, Selector, Double) -> Void
        typealias Send = @convention(c) (NSObject, Selector, UnsafeMutablePointer<NSError?>?) -> Bool
        func call<T>(_ object: NSObject, _ name: String, as type: T.Type) throws -> (T, Selector) {
            let selector = NSSelectorFromString(name)
            guard object.responds(to: selector) else { throw XCTSkip("no \(name) in this XCTest") }
            return (unsafeBitCast(object.method(for: selector), to: type), selector)
        }
        func new(_ name: String) throws -> NSObject {
            let made = (NSClassFromString(name) as? NSObject.Type)?.perform(NSSelectorFromString("alloc"))
            return try XCTUnwrap(made?.takeUnretainedValue() as? NSObject, name)
        }
        let blank = try new("XCSynthesizedEventRecord")
        let (make, makeName) = try call(blank, "initWithName:interfaceOrientation:", as: MakeRecord.self)
        let record = make(blank, makeName, "flicks", UIInterfaceOrientation.portrait.rawValue)
        for index in 0..<count {
            let start = Double(index) * 0.45, bare = try new("XCPointerEventPath")
            let (touch, touchName) = try call(bare, "initForTouchAtPoint:offset:", as: MakePath.self)
            let path = touch(bare, touchName, low, start)
            let (move, moveName) = try call(path, "moveToPoint:atOffset:", as: Move.self)
            for step in 1...5 {
                move(path, moveName, CGPoint(x: low.x, y: low.y + (high.y - low.y) * CGFloat(step) / 5), start + Double(step) * 0.02)
            }
            let (lift, liftName) = try call(path, "liftUpAtOffset:", as: Lift.self)
            lift(path, liftName, start + 0.1)
            record.perform(NSSelectorFromString("addPointerEventPath:"), with: path)
        }
        let (send, sendName) = try call(record, "synthesizeWithError:", as: Send.self)
        XCTAssertTrue(send(record, sendName, nil), "the flicks")
        return true
    }

    /// The icon came with a pause.
    private func offered(_ app: XCUIApplication, after count: Int) -> Bool { app.waitForNote("framelessOffer", after: count, timeout: 6) }

    /// A drag that leaves the page still.
    private func read(_ app: XCUIApplication) {
        let start = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.75))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -300)), withVelocity: 600, thenHoldForDuration: 0.1)
    }

    private func hideControlsFromMore(_ app: XCUIApplication) {
        pause(0.7)
        let more = app.buttons["more"].firstMatch
        XCTAssertTrue(more.waitFor(timeout: 3))
        more.tap()
        let row = app.buttons["menu.hideControls"].firstMatch
        XCTAssertTrue(row.waitFor(timeout: 3), "More has it")
        XCTAssertTrue(row.waitForStableFrame())
        shot("more")
        row.tap()
        XCTAssertTrue(waitUntil(timeout: 4) { app.staticTexts["Tap the bottom edge to show controls"].exists }, "frameless, with its hint")
        XCTAssertFalse(barShows(app))
        shot("from-more")
    }

    /// The address pushed off its own edge hides the controls: down at the bottom, up at the top. A push that
    /// stops short or is cut off as the window turns leaves everything where it was.
    func testPushingTheAddressOffItsEdge() throws {
        let app = try launch(iconAgain: false)
        addTeardownBlock { await MainActor.run { XCUIDevice.shared.orientation = .portrait } }
        pause(0.7)
        let place = pill(app).frame
        let rest = pagePlace(app)
        func isBack(_ what: String) {
            XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) && abs(self.pill(app).frame.midY - place.midY) < 1 }, "\(what): the bar is back")
            pause(0.5)
            XCTAssertEqual(pagePlace(app), rest, "\(what): the page is where it was")
            XCTAssertFalse(app.staticTexts["Tap the bottom edge to show controls"].exists, what)
        }
        push(app, 18)
        isBack("short")
        shot("push-short")
        // The window turns under the finger, past the line: it is not the push that began any more. The
        // simulated Duo doesn't turn its window for this.
        let upright = XCUIDevice.shared.orientation, size = app.windows.firstMatch.frame.size
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { XCUIDevice.shared.orientation = .landscapeLeft }
        push(app, reach(app), hold: 2)
        let turned = app.windows.firstMatch.frame.size != size
        if turned { XCTAssertFalse(app.staticTexts["Tap the bottom edge to show controls"].waitFor(timeout: 1), "a turn ends the push") }
        XCUIDevice.shared.orientation = upright.isValidInterfaceOrientation ? upright : .portrait
        pause(1.5)
        if turned {
            isBack("cut off by a turn")
            push(app, reach(app))
        }
        XCTAssertTrue(waitUntil(timeout: 4) { app.staticTexts["Tap the bottom edge to show controls"].exists }, "a push hides the controls")
        XCTAssertFalse(barShows(app))
        shot("push-in")
        pause(1)
        tapEdge(app)
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) && abs(self.pill(app).frame.midY - place.midY) < 1 }, "and the bottom edge brings them back")
        pause(0.5)
        XCTAssertEqual(pagePlace(app), rest, "back: the page is where it was")
        shot("push-back")
        // The same page, as often as it is wanted.
        for round in 2...3 {
            push(app, reach(app))
            XCTAssertTrue(waitUntil(timeout: 4) { !self.barShows(app) }, "push \(round)")
            pause(1.5)
            tapEdge(app)
            XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) }, "back \(round)")
            pause(0.7)
        }
    }

    /// The small pill and a top bar's slim band take the push too: short, they are back as they were; past its
    /// line the page is alone. Their tap still brings the whole bar.
    func testPushingTheSmallBarOffItsEdge() throws {
        let app = try launch(iconAgain: false)
        pause(0.7)
        let onTop = isBarOnTop(app), whole = pill(app).frame
        let small = onTop ? app.buttons["topBand"].firstMatch : pill(app)
        func shrink() {
            let start = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.7))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -100)), withVelocity: 200, thenHoldForDuration: 0.3)
            XCTAssertTrue(waitUntil(timeout: 3) { small.exists && small.frame.height < (onTop ? 80 : 40) && small.waitForStableFrame() }, "the small bar")
        }
        func push(_ distance: CGFloat) {
            // The band is the page's width: its middle may lie under the camera.
            let start = small.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 0.02, thenDragTo: start.withOffset(CGVector(dx: 0, dy: onTop ? -distance : distance)), withVelocity: 120, thenHoldForDuration: 0.3)
        }
        shrink()
        let place = small.frame, rest = pagePlace(app)
        shot("small")
        push(11)
        pause(1)
        XCTAssertEqual(small.frame.midY, place.midY, accuracy: 1, "short: the small bar is back")
        XCTAssertEqual(small.frame.height, place.height, accuracy: 1)
        XCTAssertEqual(pagePlace(app), rest, "and the page never moved")
        let window = app.windows.firstMatch.frame
        push(min(30, (onTop ? place.midY : window.maxY - place.midY) - 2))
        XCTAssertTrue(waitUntil(timeout: 4) { app.staticTexts["Tap the bottom edge to show controls"].exists }, "the push hides it")
        XCTAssertFalse(small.exists && small.isHittable)
        shot("small-pushed")
        pause(1)
        tapEdge(app)
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) && abs(self.pill(app).frame.midY - whole.midY) < 1 }, "the whole bar is back")
        pause(0.7)
        shrink()
        small.tap()
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) && abs(self.pill(app).frame.height - whole.height) < 1 }, "a tap is the way to the whole bar")
        XCTAssertFalse(app.textFields["searchField"].exists)
    }

    /// A push belongs to the page it began on: the page goes to another site under the finger, held past the
    /// line, and letting go does nothing.
    func testAPushEndsWithItsPage() throws {
        let app = try launch("/frameless", heading: "Frameless Page", iconAgain: false)
        pause(0.7)
        let place = pill(app).frame
        app.webViews.firstMatch.buttons["Leave soon"].firstMatch.tap()
        push(app, reach(app), hold: 3)
        XCTAssertTrue(app.webViews.staticTexts["Page B"].exists, "the page went under the finger")
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) && abs(self.pill(app).frame.midY - place.midY) < 1 }, "the bar is back")
        XCTAssertFalse(app.staticTexts["Tap the bottom edge to show controls"].waitFor(timeout: 1), "and not frameless")
    }

    /// The axis is decided first: a tap that slips a little opens the field, a sideways swipe that begins
    /// aslant changes the tab, and up from a bottom bar is All Tabs. The page gets none of it.
    func testTheAddressKeepsItsTapAndItsSwipes() throws {
        let app = try launch("/frameless", heading: "Frameless Page", behind: "/long", iconAgain: false)
        pause(0.7)
        let way: CGFloat = isBarOnTop(app) ? -1 : 1
        func drag(_ x: CGFloat, _ y: CGFloat, _ speed: XCUIGestureVelocity) {
            let start = pill(app).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 0.02, thenDragTo: start.withOffset(CGVector(dx: x, dy: way * y)), withVelocity: speed, thenHoldForDuration: 0)
        }
        let rest = pagePlace(app)
        push(app, 18)
        pause(1)
        XCTAssertTrue(app.webViews.staticTexts["Taps 0"].exists, "the page never got the push")
        XCTAssertEqual(pagePlace(app), rest)
        // A flick: it carries the page past its half.
        drag(app.windows.firstMatch.frame.width * 0.3, 22, 1500)
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 5), "aslant and mostly sideways: the tab before")
        XCTAssertTrue(barShows(app))
        pause(0.7)
        drag(1, 6, 200)
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5), "a slipping tap opens the field")
        app.terminate()
        guard way > 0 else { return }
        app.launch()
        XCTAssertTrue(app.webViews.staticTexts["Frameless Page"].waitForStableFrame())
        pause(0.7)
        // From its middle: nearer the bottom edge a drag resizes an iPad window (docs/testing.md).
        let middle = pill(app).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: -200)), withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(app.scrollViews["tabGallery"].waitFor(timeout: 5), "up is still All Tabs")
    }

    private func pill(_ app: XCUIApplication) -> XCUIElement { app.buttons["addressPill"].firstMatch }

    private func isBarOnTop(_ app: XCUIApplication) -> Bool { pill(app).frame.midY < app.windows.firstMatch.frame.midY }

    /// Slow, and held at its end: the distance decides, not a flick.
    private func push(_ app: XCUIApplication, _ distance: CGFloat, hold: TimeInterval = 0.3) {
        let start = pill(app).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.02, thenDragTo: start.withOffset(CGVector(dx: 0, dy: isBarOnTop(app) ? -distance : distance)), withVelocity: 120, thenHoldForDuration: hold)
    }

    /// Past the push's line, and still on the screen.
    private func reach(_ app: XCUIApplication) -> CGFloat {
        let y = pill(app).frame.midY
        return min(44, (isBarOnTop(app) ? y : app.windows.firstMatch.frame.maxY - y) - 2)
    }

    /// The page's offset, in tenths of a point, and its obscured top.
    private func pagePlace(_ app: XCUIApplication) -> [String] {
        let value = app.descendants(matching: .any)["duo.paneProbe"].firstMatch.value as? String ?? ""
        return value.split(whereSeparator: { ",;:".contains($0) }).filter { $0.hasPrefix("y=") || $0.hasPrefix("top=") || $0.hasPrefix("start=") }.map(String.init)
    }

    /// The hint about the way back is there on the first way in, whatever an early tap on the edge did,
    /// keeps its time while the page still coasts, and is done once it was read and the edge used.
    func testTheHintStaysUntilItWasReadAndTheEdgeUsed() throws {
        let app = try launch()
        let hint = app.staticTexts["Tap the bottom edge to show controls"].firstMatch
        app.webViews.firstMatch.swipeUp(velocity: .fast)
        let icon = app.buttons["framelessButton"]
        XCTAssertTrue(icon.waitFor(timeout: 5), "the icon")
        icon.tap()
        tapEdge(app)
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) }, "a tap at once brings the bar back")
        XCTAssertEqual(app.noted("framelessHintRead") ?? 0, 0, "before the hint could be read")

        let shown = app.noted("framelessHint") ?? 0
        // The bar is at rest: a scroll that begins while it still comes back leaves it there.
        pause(0.7)
        enter(app)
        XCTAssertTrue(app.waitForNote("framelessHint", after: shown, timeout: 3), "the hint comes again")
        XCTAssertTrue(hint.waitFor(timeout: 1) && hint.isHittable, "and is on screen")
        shot("hint")
        XCTAssertTrue(app.waitForNote("framelessHintRead", after: 0, timeout: 5), "the coasting page left it its time")
        XCTAssertTrue(hint.exists, "it is still there")
        tapEdge(app)
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) }, "the edge brings the bar back")

        pause(0.7)
        enter(app)
        pause(1.5)
        XCTAssertFalse(hint.exists, "read and used: it is done")
        XCTAssertEqual(app.noted("framelessHint") ?? 0, shown + 1)
        shot("hint-done")
    }

    /// The pinch's summary comes and goes over a frameless page: the bars never show, not for a frame,
    /// the lines stay, and one tap on the edge still brings the bars back.
    func testTheSummaryLeavesItFrameless() throws {
        let app = try launch("/frameless-article", heading: "Frameless Article", ["-PlainTestSummaries", "-PlainFramelessWatch"])
        enter(app)
        // The scroll and the way in are over; Reader has checked the page.
        pause(2)
        let before = try XCTUnwrap(readingLine(app))
        // On a phone on its side the sheet is the whole screen, and only Done closes it.
        let ways = app.windows.firstMatch.frame.height < 500 ? ["done"] : ["done", "swipe"]
        for (round, way) in ways.enumerated() {
            pinchForSummary(app)
            XCTAssertTrue(app.staticTexts["The short answer"].waitFor(timeout: 15))
            shot("summary-\(way)")
            if way == "done" {
                app.buttons["Done"].firstMatch.tap()
            } else {
                let sheet = app.otherElements["summarySheet"]
                let top = (sheet.exists ? sheet : app.windows.firstMatch).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.05))
                top.press(forDuration: 0.05, thenDragTo: top.withOffset(CGVector(dx: 0, dy: 600)), withVelocity: .fast, thenHoldForDuration: 0)
            }
            XCTAssertTrue(app.waitForNote("framelessWatched", after: round, timeout: 6), "\(way): the sheet went, and every frame was looked at")
            XCTAssertEqual(app.noted("framelessBarSeen") ?? 0, 0, "\(way): the bars never showed")
            XCTAssertFalse(barShows(app), "\(way): still frameless")
            XCTAssertEqual(line(before.label, in: app).frame.minY, before.y, accuracy: 1, "\(way): the lines stay")
            shot("after-\(way)")
        }
        tapEdge(app)
        XCTAssertTrue(app.waitForNote("framelessEnded.edge", after: 0, timeout: 3), "one tap on the edge is the way back")
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) })
    }

    /// Under the summary there is no address: a question that names no site is answered with Cancel, unseen,
    /// and one that does shows over it.
    func testAQuestionWithoutASiteIsNotAskedOverTheSummary() throws {
        let app = try launch("/frameless-article-asks", heading: "Frameless Article", ["-PlainTestSummaries"])
        try needsAPinchThePageFeels(app)
        enter(app)
        pause(2)
        pinchForSummary(app)
        XCTAssertTrue(app.alerts.firstMatch.waitFor(timeout: 15))
        XCTAssertTrue(app.alerts.staticTexts["Still here"].exists, "the question before it was never shown")
        shot("asked-over-summary")
        app.alerts.buttons["OK"].firstMatch.tap()
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["The short answer"].waitForNonExistence(timeout: 3))
        XCTAssertFalse(barShows(app), "still frameless")
    }

    /// The page goes to another site by itself under the summary: its bars and address are in place as
    /// the sheet closes, with nothing left to move.
    func testAnotherSiteUnderTheSummaryHasItsBars() throws {
        // On a wide screen with the sidebar docked, which two tabs show.
        let app = try launch(
            "/frameless-article-leaves", heading: "Frameless Article", behind: "/a",
            ["-PlainTestSummaries", "-PlainTabLayout", "left", "-PlainSidebar", "expanded"]
        )
        let sidebar = app.otherElements["sideTabs"].firstMatch, hadSidebar = sidebar.exists && sidebar.isHittable
        try needsAPinchThePageFeels(app)
        enter(app)
        pause(2)
        pinchForSummary(app)
        XCTAssertTrue(app.waitForNote("framelessEnded.origin", after: 0, timeout: 10), "another site ends it, under the sheet")
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 5))
        XCTAssertTrue(waitUntil(timeout: 2) { self.barShows(app) }, "with its address")
        let pill = app.buttons["addressPill"].firstMatch.frame
        XCTAssertEqual(sidebar.exists && sidebar.isHittable, hadSidebar, "and its sidebar")
        shot("left-under-summary")
        pause(0.7)
        XCTAssertEqual(app.buttons["addressPill"].firstMatch.frame, pill, "and nothing moves any more")
    }

    /// On a phone on its side XCTest's pinch over the whole window reaches Plain but not the page, without frameless
    /// too, and it finds no place for one on a line of a scrolled page: the page's own step never starts there.
    private func needsAPinchThePageFeels(_ app: XCUIApplication) throws {
        try XCTSkipIf(app.windows.firstMatch.frame.height < 500, "no pinch reaches the page on a phone on its side")
    }

    private func pinchForSummary(_ app: XCUIApplication) {
        // The page is the whole window. On the iPhone Duo, XCUITest finds no place for a pinch on a part of a page.
        app.windows.firstMatch.pinch(withScale: 0.4, velocity: -1)
        XCTAssertTrue(app.staticTexts["Summary"].waitFor(timeout: 4), "the pinch summarizes the page")
    }

    /// Its own test: a simulator that delivers no keys skips it, and not the edge's checks above.
    func testEscapeAndANewTabEndIt() throws {
        let app = try launch("/long", heading: "Long Read", ["-PlainTestHardwareKeyboard"])
        enter(app)
        try app.typeKeyReachingPlain(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(app.waitForNote("framelessEnded.escape", after: 0, timeout: 2), "and so does Escape")
        // A new tab ends it itself, and not the search sheet that comes after it.
        enter(app)
        try app.typeKeyReachingPlain("t", modifierFlags: .command)
        XCTAssertTrue(app.waitForNote("framelessEnded.tab", after: 0, timeout: 2), "a new tab has its bars")
        shot("new-tab")
    }

    /// Find has its own bar, over the page alone. Plain opens it (`-PlainTopWalk`): after a typed
    /// Command-F the simulator shows no keyboard, and its find bar does not close.
    func testFindLeavesItFrameless() throws {
        let app = try launch("/long", heading: "Long Read", ["-PlainTopWalk", "wait,wait,find", "-PlainTopWalkStep", "3"])
        try XCTSkipIf(pill(app).frame.midY < 200, "under a top bar Find is a pane beside the page")
        enter(app)
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 20), "the find bar with its keyboard")
        pause(1)
        XCTAssertFalse(barShows(app), "over the page alone")
        shot("find")
        app.typeText("Paragraph\n")
        // The hint has a Close too.
        app.buttons.matching(NSPredicate(format: "label IN {'Done', 'Close'} AND identifier != 'framelessHint.close'")).firstMatch.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
        pause(1)
        shot("find-closed")
        XCTAssertFalse(barShows(app), "and still frameless after it")
        tapEdge(app)
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) }, "the bar is there once it is asked for")
    }

    /// A question that says whose it is leaves the page alone, under a summary too. The bars are back, with the
    /// site's own address, for one that does not, for a field in a frame of the page and for another site.
    func testWhatThePageAsksForBringsTheBarsBack() throws {
        let app = try launch("/frameless", heading: "Frameless Page")
        let page = app.webViews.firstMatch
        enter(app)
        page.buttons["Ask"].firstMatch.tap()
        XCTAssertTrue(app.alerts.firstMatch.waitFor(timeout: 3))
        shot("question")
        app.alerts.buttons["OK"].firstMatch.tap()
        XCTAssertTrue(app.alerts.firstMatch.waitForNonExistence(timeout: 3))
        pause(0.5)
        XCTAssertFalse(barShows(app), "it names its site: still frameless")

        page.buttons["Other app"].firstMatch.tap()
        XCTAssertTrue(app.alerts["Open this link in another app?"].waitFor(timeout: 3))
        XCTAssertTrue(app.waitForNote("framelessEnded.bar", after: 0, timeout: 1), "the address says whose question it is")
        shot("other-app")
        app.alerts.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(app.waitForNote("framelessReturned", after: 0, timeout: 4), "and goes again after the answer")
        XCTAssertTrue(waitUntil(timeout: 2) { !self.barShows(app) })

        // The keys went into a component that shows nothing of its inside: it may be a field.
        page.buttons["Component"].firstMatch.tap()
        XCTAssertTrue(app.waitForNote("framelessEnded.field", after: 0, timeout: 3), "a closed component brings the bar back")
        page.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Taps'")).firstMatch.tap()
        XCTAssertTrue(app.waitForNote("framelessReturned", after: 1, timeout: 4), "it lost the keys")

        // The third time in a row for one page: the bars stay.
        page.textFields["Framed field"].firstMatch.tap()
        XCTAssertTrue(app.waitForNote("framelessEnded.field", after: 1, timeout: 3), "a field brings the bar back")
        // The page moves for the keyboard: a tap before that lands somewhere else.
        if app.keyboards.firstMatch.waitFor(timeout: 3) { pause(0.7) }
        shot("field")
        // The text above the keyboard: the count beside the field may have moved off the screen.
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.25)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3), "the keyboard goes with the field")
        pause(1.5)
        XCTAssertTrue(barShows(app), "no more coming and going")

        enter(app)
        page.links["Elsewhere"].firstMatch.tap()
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 5))
        XCTAssertTrue(barShows(app), "another site shows with its address")
        shot("elsewhere")
        // Plain ended it, not the person: the icon comes back by itself, over the bar, at the page's top.
        let icon = app.buttons["framelessButton"]
        XCTAssertTrue(icon.waitFor(timeout: 3), "the icon comes back with the new page")
        shot("again")
        icon.tap()
        XCTAssertTrue(waitUntil(timeout: 3) { !self.barShows(app) }, "and hides the bar from there")
        pause(1.5)
        shot("again-in")
        tapEdge(app)
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) }, "the bottom edge brings it back")
        pause(0.5)
        shot("again-back")
    }

    /// The bars are here while a field has the keys, and go again after it; not once the person has used them.
    func testItComesBackAfterAField() throws {
        let app = try launch("/frameless", heading: "Frameless Page")
        let page = app.webViews.firstMatch
        enter(app)
        pause(1)
        page.textFields["Framed field"].firstMatch.tap()
        XCTAssertTrue(app.waitForNote("framelessPaused.field", after: 0, timeout: 3))
        let window = app.windows.firstMatch.frame
        XCTAssertTrue(waitUntil(timeout: 3) { window.contains(self.pill(app).frame) }, "the bar is in its place, a phone's under the keyboard")
        if app.keyboards.firstMatch.waitFor(timeout: 3) { pause(0.7) }
        shot("paused")
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.25)).tap()
        XCTAssertTrue(app.waitForNote("framelessReturned", after: 0, timeout: 4), "the field is left")
        XCTAssertTrue(waitUntil(timeout: 2) { !self.barShows(app) })
        pause(0.5)
        shot("returned")

        // It takes the keys and shows no keyboard: the bar can be touched meanwhile.
        page.buttons["Component"].firstMatch.tap()
        XCTAssertTrue(app.waitForNote("framelessPaused.field", after: 1, timeout: 3))
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) })
        let address = pill(app).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        address.press(forDuration: 0.05, thenDragTo: address.withOffset(CGVector(dx: 40, dy: 0)))
        page.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Taps'")).firstMatch.tap()
        pause(1.5)
        XCTAssertEqual(app.noted("framelessReturned"), 1, "the bars are in use: they stay")
        XCTAssertTrue(barShows(app))
    }

    /// The reader has the bars, and the page is alone again after it.
    func testItComesBackAfterTheReader() throws {
        let app = try launch(
            "/frameless-article", heading: "Frameless Article", ["-PlainTopWalk", "wait,wait,reader,readerclose", "-PlainTopWalkStep", "3"]
        )
        enter(app)
        XCTAssertTrue(app.waitForNote("framelessPaused.reader", after: 0, timeout: 20))
        XCTAssertTrue(waitUntil(timeout: 2) { self.barShows(app) }, "its way out is in the bar")
        shot("reader")
        XCTAssertTrue(app.waitForNote("framelessReturned", after: 0, timeout: 8), "the reader is closed")
        XCTAssertTrue(waitUntil(timeout: 2) { !self.barShows(app) })
    }

    /// A question that names no site, with the bars here for a field and Find over them: the address is there.
    func testAQuestionHasItsAddressAlsoWithFindOpen() throws {
        let app = try launch(
            "/frameless-asks-late", heading: "Frameless Page", ["-PlainTopWalk", "wait,wait,find", "-PlainTopWalkStep", "4"]
        )
        try XCTSkipIf(isBarOnTop(app), "under a top bar Find is a pane beside the page")
        enter(app)
        app.webViews.firstMatch.buttons["Component"].firstMatch.tap()
        XCTAssertTrue(app.waitForNote("framelessPaused.field", after: 0, timeout: 3))
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 20), "Find is open")
        XCTAssertTrue(app.alerts["Open this link in another app?"].waitFor(timeout: 20))
        XCTAssertTrue(pill(app).exists && app.windows.firstMatch.frame.contains(pill(app).frame), "with its address")
        shot("asked-with-find")
        XCTAssertFalse(app.keyboards.firstMatch.exists, "Find gave way")
        app.alerts.buttons["Cancel"].firstMatch.tap()
    }

    /// A page a few points below its top goes up with the bars too. Left behind, it jumped 0.9 s later, under a
    /// tap on its way to a link.
    func testAPageNearItsTopGoesUpWithTheBar() throws {
        let app = try launch("/frameless", heading: "Frameless Page")
        try XCTSkipUnless(isBarOnTop(app), "a bottom bar takes nothing from the page's top")
        let page = app.webViews.firstMatch
        let from = page.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.7))
        from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -20)), withVelocity: 60, thenHoldForDuration: 0.4)
        hideControlsFromMore(app)
        let link = page.links["Elsewhere"].firstMatch, y = link.frame.minY
        pause(1.5)
        XCTAssertEqual(link.frame.minY, y, accuracy: 20, "in its place as the hint shows")
    }

    /// The way back is Plain's own: a page that takes every touch cannot hold it, and no page gets the
    /// tap. The one after it finds the bar scrolling as ever.
    func testThePageNeverGetsTheWayBack() throws {
        let app = try launch("/frameless", heading: "Frameless Page")
        for path in ["/frameless", "/frameless-greedy"] {
            if path != "/frameless" {
                app.submit(server.address(path))
                XCTAssertTrue(app.webViews.staticTexts["Frameless Page"].waitFor(timeout: 10))
                pause(1)
            }
            enter(app)
            pause(1)
            tapEdge(app)
            XCTAssertTrue(waitUntil(timeout: 2) { self.barShows(app) }, "\(path): one tap brings the bar back")
            XCTAssertTrue(app.webViews.staticTexts["Taps 0"].exists, "\(path): the page never got it")
        }
        // On a phone with a Home button the address comes up right under the finger.
        pause(0.7)
        app.buttons["more"].firstMatch.tap()
        let row = app.buttons["menu.hideControls"].firstMatch
        XCTAssertTrue(row.waitFor(timeout: 3) && row.waitForStableFrame())
        row.tap()
        XCTAssertTrue(waitUntil(timeout: 3) { !self.barShows(app) })
        pause(1)
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 1)).withOffset(CGVector(dx: 0, dy: -30)).doubleTap()
        XCTAssertTrue(waitUntil(timeout: 2) { self.barShows(app) })
        XCTAssertFalse(app.textFields["searchField"].waitFor(timeout: 1), "a double tap brings the bar back and no more")
    }

    /// A way in or back that is cut off (turned round at once, the window turned, the app left, a private
    /// page locked) leaves no paper and no picture on screen and never holds the bar, with the paper and
    /// under Reduce Motion, and an ordinary scroll still moves the bar.
    func testCutOffCrossfadesNeverHoldTheBar() throws {
        addTeardownBlock { await MainActor.run { XCUIDevice.shared.orientation = .portrait } }
        for motion in [["-PlainReduceMotion"], []] {
            let app = try launch("/long", heading: "Long Read", motion)
            for cut in ["tap", "turn", "away"] {
                enterAndCut(app, cut, "\(motion) \(cut)")
                // The next way in starts from the page's top, however many went before.
                app.webViews.firstMatch.swipeDown(velocity: .fast)
            }
            app.webViews.firstMatch.swipeUp(velocity: .fast)
            XCTAssertTrue(waitUntil(timeout: 3) { !self.barShows(app) }, "an ordinary scroll still hides the bar")
            app.webViews.firstMatch.swipeDown(velocity: .fast)
            XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) }, "and brings it back")
            app.terminate()
        }
        let locked = try launch("/long", heading: "Long Read", isPrivate: true, ["-PlainPrivateLock", "faceID", "-PlainPrivateLockAnswer", "unlock"])
        enterAndCut(locked, "away", "under the private shield")
    }

    private func enterAndCut(_ app: XCUIApplication, _ cut: String, _ what: String) {
        app.webViews.firstMatch.swipeUp(velocity: .fast)
        let icon = app.buttons["framelessButton"]
        XCTAssertTrue(icon.waitFor(timeout: 5), "\(what): the icon")
        icon.tap()
        switch cut {
        case "turn":
            XCUIDevice.shared.orientation = .landscapeLeft
            pause(1.5)
            XCUIDevice.shared.orientation = .portrait
            pause(1.5)
        case "away":
            leaveAppAndReturn(app)
            // The system still slides the app in, and keeps a tap for itself until it is there.
            pause(1.5)
        default: break
        }
        if cut != "tap" { XCTAssertTrue(waitUntil(timeout: 5) { self.motionIsGone(app) }, "\(what): nothing is left of the way in") }
        tapEdge(app)
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) }, "\(what): the bar is back")
        XCTAssertTrue(waitUntil(timeout: 3) { self.motionIsGone(app) }, "\(what): nothing is left of the way back")
    }

    private func motionIsGone(_ app: XCUIApplication) -> Bool {
        (app.descendants(matching: .any)["duo.paneProbe"].firstMatch.value as? String)?.contains("paper=false") == true
    }

    /// Turned both ways while frameless, on a screen whose bar stays the same kind: still frameless,
    /// the same lines on screen, and the bottom edge still brings the bars back.
    func testTurningStaysFrameless() throws {
        let app = try launch()
        addTeardownBlock { await MainActor.run { XCUIDevice.shared.orientation = .portrait } }
        enter(app)
        pause(1.5)
        let before = try XCTUnwrap(readingLine(app))
        let held = XCUIDevice.shared.orientation
        let start = held.isValidInterfaceOrientation ? held : .portrait
        for (name, orientation) in [("turned", start.isLandscape ? .portrait : .landscapeLeft), ("turned-back", start)] as [(String, UIDeviceOrientation)] {
            XCUIDevice.shared.orientation = orientation
            pause(2)
            shot(name)
            XCTAssertFalse(barShows(app), "\(name): no bar comes back")
            let line = line(before.label, in: app).frame
            XCTAssertTrue(app.windows.firstMatch.frame.intersects(line), "\(name): the lines being read are still on screen")
        }
        tapEdge(app)
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) }, "the bottom edge brings the bar back")
        pause(0.5)
        shot("turned-out")
    }

    /// Folded and unfolded, the page stays alone on the new screen, at the same paragraph and with the hint in
    /// its place, and the bottom edge brings back that screen's own bars. The job folds the Duo through Device
    /// Hub (`TEST_RUNNER_PLAIN_DUO_STEPS=1`, as for `DuoReturnLayoutTests`); elsewhere it skips.
    func testFoldingStaysFrameless() throws {
        try skipUnlessFolded()
        let app = try launch()
        staysThroughAnotherBar(app, toCompact: { self.fold(app, "Closed") }, toWide: { self.fold(app, "Open") })
    }

    /// The same for an iPad window made narrow and wide again.
    func testAnIPadWindowMadeNarrowStaysFrameless() throws {
        try skipUnlessIPad()
        try XCTSkipIf(isMatrixWindowRow, "the row holds its window's size")
        let app = try launch()
        addTeardownBlock { @MainActor in self.widenWindow(of: app) }
        // Its lines wrap again at every width on the way: the page drifts, and the paragraph stays on screen.
        staysThroughAnotherBar(app, within: 300, toCompact: { self.narrowWindow(of: app) }, toWide: { self.widenWindow(of: app) })
    }

    /// A page that changes between its desktop and its mobile site reloads under its own picture: until that is
    /// done its lines are nowhere yet. Still for a second, as the page is asked before its reload begins.
    private func waitForTheSwitch(_ app: XCUIApplication) {
        let probe = app.descendants(matching: .any)["duo.paneProbe"].firstMatch
        var since = Date()
        XCTAssertTrue(waitUntil(timeout: 20) {
            if (probe.value as? String)?.contains("switching=false") != true { since = Date() }
            return Date().timeIntervalSince(since) > 1
        }, "the page has the site for its width")
    }

    private func staysThroughAnotherBar(_ app: XCUIApplication, within points: CGFloat = 20, toCompact: @escaping () -> Void, toWide: @escaping () -> Void) {
        enter(app)
        pause(3)
        for (name, change) in [("compact", toCompact), ("wide", toWide), ("compact-again", toCompact)] {
            let window = app.windows.firstMatch, top = window.frame.minY, before = readingLine(app, below: top + 40)
            let hint = app.staticTexts["Tap the bottom edge to show controls"].firstMatch, hadHint = hint.exists
            change()
            waitForTheSwitch(app)
            shot(name)
            XCTAssertFalse(barShows(app), "\(name): no bar comes back")
            if let before {
                let y = line(before.label, in: app).frame.minY - window.frame.minY
                print("FRAMELESS \(name): \(before.label.prefix(12)) from \(before.y - top) to \(y) in \(window.frame.size)")
                XCTAssertEqual(y, before.y - top, accuracy: points, "\(name): the same paragraph at the top")
            }
            XCTAssertEqual(hint.exists, hadHint, "\(name): the hint")
            if hadHint {
                XCTAssertTrue(window.frame.insetBy(dx: 0, dy: 20).contains(hint.frame), "\(name): \(hint.frame)")
                XCTAssertEqual(hint.frame.midX, window.frame.midX, accuracy: 30, name)
            }
            let alone = readingLine(app, below: window.frame.minY + 40), width = app.webViews.firstMatch.frame.width
            tapEdge(app)
            XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) }, "\(name): the edge brings the bar back")
            pause(1.5)
            // The first time on a new screen nothing is known of its column: the launch began with nothing kept.
            if let alone {
                let y = line(alone.label, in: app).frame.minY
                print("FRAMELESS \(name)-back: \(alone.label.prefix(12)) from \(alone.y) to \(y)")
                // Beside a column the paragraph wraps to one line more: the line at the reading edge stays, its first moves.
                let accuracy = abs(app.webViews.firstMatch.frame.width - width) > 1 ? max(points, 35) : points
                XCTAssertEqual(y, alone.y, accuracy: accuracy, "\(name): the same paragraph with the bars back")
            }
            shot("\(name)-back")
            XCTAssertEqual(isBarOnTop(app), name == "wide", "\(name): this screen's own bar")
            guard name != "compact-again" else { break }
            app.buttons["more"].firstMatch.tap()
            let row = app.buttons["menu.hideControls"].firstMatch
            XCTAssertTrue(row.waitForStableFrame())
            row.tap()
            // Asked for its point to tap while it leaves the screen, the bar fails the test.
            pause(1)
            XCTAssertTrue(waitUntil(timeout: 4) { !self.barShows(app) })
            pause(2)
        }
    }

    /// A field with the keys keeps the bars through a fold, the new screen's, until it is left, with or without
    /// a keyboard on screen. An alert or a sheet stays over a page that is alone when it closes. A held push is
    /// taken back, and a running motion lands where it was going.
    func testAFoldInTheMiddleOfSomething() throws {
        try skipUnlessFolded()
        var app = try launch("/frameless-fields", heading: "Frameless Page")
        let page = app.webViews.firstMatch
        enter(app)
        pause(1)
        foldsInAField(app, "Page field", "Closed", round: 0)
        page.buttons["Ask"].firstMatch.tap()
        XCTAssertTrue(app.alerts.firstMatch.waitFor(timeout: 3))
        fold(app, "Open")
        XCTAssertTrue(app.alerts.firstMatch.exists)
        shot("unfolded-under-an-alert")
        app.alerts.buttons.firstMatch.tap()
        pause(1)
        XCTAssertFalse(barShows(app), "alone again")
        foldsInAField(app, "Quiet field", "Closed", round: 1)
        tapEdge(app)
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) })
        fold(app, "Open")

        // The finger holds the address past the line while the Duo folds.
        let entered = app.noted("framelessHint") ?? 0
        requestFold("Closed")
        push(app, reach(app), hold: 20)
        XCTAssertLessThan(app.windows.firstMatch.frame.width, 600, "folded under the finger")
        pause(1.5)
        XCTAssertTrue(barShows(app), "the push is taken back")
        XCTAssertFalse(isBarOnTop(app))
        XCTAssertEqual(app.noted("framelessHint") ?? 0, entered, "and hides nothing")
        shot("folded-in-a-push")
        app.terminate()

        app = try launch("/frameless-article", heading: "Frameless Article", ["-PlainTestSummaries"])
        enter(app)
        pause(2)
        pinchForSummary(app)
        XCTAssertTrue(app.staticTexts["The short answer"].waitFor(timeout: 15))
        fold(app, "Open")
        XCTAssertTrue(app.staticTexts["The short answer"].exists)
        shot("unfolded-under-a-sheet")
        app.buttons["Done"].firstMatch.tap()
        pause(1.5)
        XCTAssertFalse(barShows(app), "alone under the sheet too")
        shot("after-the-sheet")
        app.terminate()

        // Slowed down, the way in takes longer than the fold. By a push: it waits for no other motion.
        app = try launch("/long", heading: "Long Read", ["-PlainAnimationSpeed", "0.01"])
        push(app, reach(app))
        XCTAssertTrue(waitUntil(timeout: 3) { !self.motionIsGone(app) }, "on its way")
        fold(app, "Closed")
        XCTAssertTrue(motionIsGone(app), "landed")
        XCTAssertFalse(barShows(app), "where it was going")
        shot("folded-in-a-motion")
        // As the next test finds it.
        fold(app, "Open")
    }

    private func foldsInAField(_ app: XCUIApplication, _ field: String, _ state: String, round: Int) {
        app.webViews.firstMatch.textFields[field].firstMatch.tap()
        XCTAssertTrue(app.waitForNote("framelessPaused.field", after: round, timeout: 3), field)
        pause(1)
        let name = field.lowercased().replacingOccurrences(of: " ", with: "-")
        if round == 1 { XCTAssertFalse(app.keyboards.firstMatch.exists, "\(field): no keyboard is up") }
        fold(app, state)
        XCTAssertEqual(app.noted("framelessReturned") ?? 0, round, "\(field): it still has the keys")
        XCTAssertTrue(app.windows.firstMatch.frame.contains(pill(app).frame), "\(field): this screen's bar")
        shot("folded-in-\(name)")
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.25)).tap()
        XCTAssertTrue(app.waitForNote("framelessReturned", after: round, timeout: 4), "\(field): it is left")
        XCTAssertTrue(waitUntil(timeout: 2) { !self.barShows(app) }, field)
    }

    private func skipUnlessFolded() throws {
        let steps = ProcessInfo.processInfo.environment["PLAIN_DUO_STEPS"] == "1"
        try XCTSkipUnless(isDuoDevice && steps, "the Duo, opened and folded by the job through Device Hub")
    }

    private func requestFold(_ state: String) {
        Self.folds += 1
        print("DUOSTEP \(Self.folds) \(state)")
    }

    /// Asks the job for the fold and waits for it.
    private func fold(_ app: XCUIApplication, _ state: String) {
        requestFold(state)
        XCTAssertTrue(waitUntil(timeout: 90) { (app.windows.firstMatch.frame.width >= 600) == (state == "Open") }, "\(state)")
        pause(3)
    }
}
