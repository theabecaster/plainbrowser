import XCTest

/// Frameless mode (docs/research/frameless-plan.md): the push of the address off its edge, the page
/// alone on screen, and the tap on the bottom edge that brings the bars back.
@MainActor
final class FramelessTests: XCTestCase {
    private var server: TestServer!
    /// The finished watches `staysAlone` has seen.
    private var watches = 0
    /// Across the class: the job knows a fold by its number.
    private static var folds = 0

    /// `makePath`: a path that has the server's own address in it.
    private func launch(
        _ path: String = "/long", heading: String = "Long Read", isPrivate: Bool = false, behind: String? = nil, _ extra: [String] = [],
        makePath: ((TestServer) -> String)? = nil
    ) throws -> XCUIApplication {
        continueAfterFailure = false
        server = try startTestServer()
        let path = makePath?(server) ?? path
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainIntroSeen", "YES", "-PlainPaneProbe", isPrivate ? "-PlainOpenPrivate" : "-PlainOpen",
                                ([behind, path].compactMap { $0 }.map { "http://" + server.address($0) }).joined(separator: ",")] + extra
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

    /// Down the page, a little up again for the bar, and the push.
    private func goIn(_ app: XCUIApplication) {
        app.webViews.firstMatch.swipeUp(velocity: .fast)
        let start = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.4))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 130)), withVelocity: 400, thenHoldForDuration: 0.1)
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) }, "a move up brings the bar")
        // At rest: nothing takes a bar that still moves.
        pause(0.5)
        push(app, reach(app))
    }

    private func enter(_ app: XCUIApplication) {
        goIn(app)
        XCTAssertTrue(waitUntil(timeout: 3) { !self.barShows(app) }, "nothing of the bar shows")
    }

    /// In, both ends of the page, and back by the bottom edge.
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

    /// The first push after a launch folds its paper in, however quick the finger is, and so do the next ones. Its
    /// shader was never compiled before, as after an update.
    func testTheFirstPushHasItsPaper() throws {
        for isPrivate in [false, true] {
            let kind = isPrivate ? "private" : "regular"
            let app = try launch(isPrivate: isPrivate, ["-PlainPaperCold"])
            let since = Date(), isAsked = app.waitForNote("framelessPaper.asked", after: 0, timeout: 15), asked = Date().timeIntervalSince(since)
            XCTAssertTrue(isAsked, "\(kind): asked for before anybody pushes")
            let isMade = app.waitForNote("framelessPaper.made", after: 0, timeout: 15), made = Date().timeIntervalSince(since)
            print("[paper] \(kind) asked \(isAsked) \(String(format: "%.1f", asked)) s, made \(isMade) \(String(format: "%.1f", made)) s")
            XCTAssertTrue(isMade, "\(kind): made before anybody pushes")
            for time in 1...2 {
                flick(app)
                XCTAssertTrue(waitUntil(timeout: 4) { !self.barShows(app) }, "\(kind) \(time): in")
                XCTAssertTrue(app.waitForNote("framelessFold.in.paper", after: time - 1, timeout: 4), "\(kind) \(time): with paper")
                pause(1.5)
                tapEdge(app)
                XCTAssertTrue(waitUntil(timeout: 4) { self.barShows(app) }, "\(kind) \(time): back")
                XCTAssertTrue(app.waitForNote("framelessFold.back.paper", after: time - 1, timeout: 4), "\(kind) \(time): with paper")
                pause(1)
            }
            XCTAssertEqual(app.noted("framelessPaper.made"), 1, "\(kind): made once, and kept")
            app.terminate()
        }
    }

    /// A push that ends before its paper is made: the bars leave alone and the paper joins them on that same way.
    /// It prints when each flick came, for the films.
    func testAPushThatBeatsThePaperGetsItOnItsWay() throws {
        for isPrivate in [false, true] {
            let kind = isPrivate ? "private" : "regular"
            let app = try launch(isPrivate: isPrivate, ["-PlainPaperTakes", "0.3"])
            pause(1)
            print("[paper] \(kind) joined at=\(Date().timeIntervalSince1970)")
            flick(app)
            XCTAssertTrue(app.waitForNote("framelessFold.in.joined", after: 0, timeout: 4), "\(kind): on the same way")
            XCTAssertEqual(app.noted("framelessFold.in.notReady"), 1, "\(kind): the push was first")
            XCTAssertTrue(waitUntil(timeout: 4) { !self.barShows(app) }, "\(kind): in")
            pause(1.5)
            tapEdge(app)
            XCTAssertTrue(waitUntil(timeout: 4) { self.barShows(app) }, "\(kind): back")
            XCTAssertTrue(app.waitForNote("framelessFold.back.paper", after: 0, timeout: 4), "\(kind): with paper")
            app.terminate()
        }
    }

    /// Which ways in and back had their paper, launch by launch and after all that throws it away. For
    /// `scripts/matrix.sh --record`: it prints when each flick came, to find it in the film.
    func testCaptureThePaperOfEveryPush() throws { try captureThePaperOfEveryPush(isPrivate: false) }
    func testCaptureThePaperOfEveryPrivatePush() throws { try captureThePaperOfEveryPush(isPrivate: true) }

    private func captureThePaperOfEveryPush(isPrivate: Bool) throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        addTeardownBlock { await MainActor.run { XCUIDevice.shared.orientation = .portrait } }
        func goThere(_ app: XCUIApplication, _ what: String, push: () -> Void) {
            func paper(_ way: String) -> [Int] { ["paper", "notReady", "occupied"].map { app.noted("framelessFold.\(way).\($0)") ?? 0 } }
            func said(_ way: String, since before: [Int]) -> String {
                let new = zip(paper(way), before).map { $0 - $1 }
                return "paper \(new[0]) notReady \(new[1]) occupied \(new[2])"
            }
            let into = paper("in"), back = paper("back")
            print("[paper] \(what) at=\(Date().timeIntervalSince1970)")
            push()
            _ = waitUntil(timeout: 4) { !self.barShows(app) }
            pause(1.5)
            print("[paper] \(what) in: \(said("in", since: into))")
            tapEdge(app)
            _ = waitUntil(timeout: 4) { self.barShows(app) }
            pause(1)
            print("[paper] \(what) back: \(said("back", since: back))")
        }
        let kind = isPrivate ? "private" : "regular"
        /// A Debug build in a busy simulator makes it many times slower than a phone does.
        func waitForPaper(_ app: XCUIApplication, after made: Int, _ what: String) {
            let since = Date(), isMade = app.waitForNote("framelessPaper.made", after: made, timeout: 15)
            print("[paper] \(kind) \(what): made \(isMade) after \(String(format: "%.1f", Date().timeIntervalSince(since))) s")
        }
        let app = try launch(isPrivate: isPrivate)
        waitForPaper(app, after: 0, "launch")
        for time in ["first", "second"] { goThere(app, "\(kind) \(time)") { self.flick(app) } }
        let made = app.noted("framelessPaper.made") ?? 0
        leaveAppAndReturn(app)
        waitForPaper(app, after: made, "return")
        goThere(app, "\(kind) back from another app") { self.flick(app) }
        app.terminate()
        let menu = try launch(isPrivate: isPrivate)
        goThere(menu, "\(kind) Hide Controls first") { self.hideControlsFromMore(menu) }
        XCUIDevice.shared.orientation = .landscapeLeft
        pause(3)
        goThere(menu, "\(kind) turned") { self.flick(menu) }
        XCUIDevice.shared.orientation = .portrait
        pause(3)
        let look = XCUIDevice.shared.appearance
        XCUIDevice.shared.appearance = look == .dark ? .light : .dark
        pause(3)
        goThere(menu, "\(kind) other appearance") { self.flick(menu) }
        XCUIDevice.shared.appearance = look
        menu.terminate()
    }

    /// The way in and back on a private page, for `scripts/matrix.sh --record`: the paper that folds
    /// is coal.
    func testCaptureInAndBackInPrivate() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try launch(isPrivate: true)
        print("[frameless-private] in at=\(Date().timeIntervalSince1970)")
        enter(app)
        pause(3)
        shot("private")
        print("[frameless-private] back at=\(Date().timeIntervalSince1970)")
        tapEdge(app)
        XCTAssertTrue(waitUntil(timeout: 10) { self.barShows(app) }, "a tap on the bottom edge brings the bar back")
        pause(3)
        shot("private-back")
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
        let app = try launch()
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
        let app = try launch()
        pause(0.7)
        let onTop = isBarOnTop(app), whole = pill(app).frame
        let small = onTop ? app.buttons["topBand"].firstMatch : pill(app)
        func isSmall() -> Bool { small.exists && small.frame.height < (onTop ? 80 : 40) && small.waitForStableFrame() }
        func shrink() {
            // A page still busy from its load takes only the end of a drag, and the bar comes back: once more then.
            for _ in 0..<3 {
                let start = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.7))
                start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -100)), withVelocity: 200, thenHoldForDuration: 0.3)
                if waitUntil(timeout: 3, isSmall) { return }
            }
            XCTFail("the small bar")
        }
        func push(_ distance: CGFloat) {
            // On the address, where a person pushes. On an iPad a touch that begins in the 32 pt status row
            // above it does not push the bar, and the middle of the band lies in that row.
            let start = small.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: onTop ? 1 : 0.5)).withOffset(CGVector(dx: 0, dy: onTop ? -14 : 0))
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
        push(min(30, (onTop ? place.maxY - 14 : window.maxY - place.midY) - 2))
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

    /// The lesson of the push comes once the bar and the page are still, with its words where a tap on them is the
    /// page's. The dips leave the address and the page where they were. A push ends the lesson for good.
    func testTheTipComesAndAPushEndsIt() throws {
        let app = try launch("/frameless", heading: "Frameless Page", ["-PlainFramelessTip"])
        let onTop = isBarOnTop(app), place = pill(app).frame, rest = pagePlace(app)
        XCTAssertTrue(app.waitForNote("framelessTip", after: 0, timeout: 6), "it comes by itself")
        let words = app.staticTexts["Push the address bar \(onTop ? "up" : "down") to hide controls"].firstMatch
        XCTAssertTrue(words.waitFor(timeout: 1))
        shot("tip")
        XCTAssertTrue(onTop ? words.frame.minY > place.maxY : words.frame.maxY < place.minY, "beside the bar: \(words.frame), \(place)")
        // Both dips are over, with nothing touched.
        pause(1.5)
        words.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).tap()
        XCTAssertTrue(app.webViews.staticTexts["Taps 1"].waitFor(timeout: 1), "the page gets the tap")
        XCTAssertTrue(app.waitForNote("framelessTipCounted", after: 0, timeout: 7), "it goes after its time")
        XCTAssertTrue(words.waitForNonExistence(timeout: 2))
        XCTAssertEqual(pill(app).frame, place, "the address is where it was")
        XCTAssertEqual(pagePlace(app), rest, "and so is the page")
        pause(2.5)
        XCTAssertEqual(app.noted("framelessTip"), 1, "once in a launch")
        push(app, reach(app))
        XCTAssertTrue(app.waitForNote("framelessTipRetired", after: 0, timeout: 3))
        XCTAssertTrue(waitUntil(timeout: 3) { !self.barShows(app) })
    }

    /// The words of the lesson and the hint about the way back share one place. A push as the lesson has just come, and
    /// one with its words read and still up, both bring the hint.
    func testAPushUnderTheLessonsWordsBringsTheHint() throws {
        for isRead in [false, true] {
            let app = try launch("/frameless", heading: "Frameless Page", ["-PlainFramelessTip"])
            let words = app.staticTexts["Push the address bar \(isBarOnTop(app) ? "up" : "down") to hide controls"].firstMatch
            let hint = app.staticTexts["Tap the bottom edge to show controls"].firstMatch
            // Asked for before: the first push comes right after the words.
            let distance = reach(app)
            XCTAssertTrue(app.waitForNote("framelessTip", after: 0, timeout: 6))
            if isRead {
                pause(2.5)
                XCTAssertTrue(words.exists, "the words are still up")
            }
            push(app, distance)
            XCTAssertTrue(app.waitForNote("framelessHint", after: 0, timeout: 3), "the hint comes, read: \(isRead)")
            XCTAssertEqual((app.noted("framelessTipCounted") ?? 0) > 0, isRead, "pushed before the words could be read, or after")
            XCTAssertTrue(hint.waitFor(timeout: 1) && hint.isHittable, "and is on screen")
            XCTAssertFalse(words.exists)
            XCTAssertTrue(app.waitForNote("framelessHintRead", after: 0, timeout: 4), "for its time")
            XCTAssertTrue(hint.exists)
            shot("hint-after-tip-\(isRead ? "read" : "early")")
            app.terminate()
        }
    }

    /// Its × ends it for this launch, however quick; a scroll that takes the bar away ends it too, and then it comes again.
    func testTheTipGoesWithItsCloseAndWithTheBar() throws {
        let app = try launch("/long", heading: "Long Read", ["-PlainFramelessTip"])
        let close = app.buttons["framelessTip.close"].firstMatch
        XCTAssertTrue(app.waitForNote("framelessTip", after: 0, timeout: 6))
        app.webViews.firstMatch.swipeUp(velocity: .fast)
        XCTAssertTrue(close.waitForNonExistence(timeout: 1), "it goes with the bar")
        if app.noted("framelessTipCounted") ?? 0 == 0 {
            app.webViews.firstMatch.swipeDown(velocity: .fast)
            XCTAssertTrue(app.waitForNote("framelessTip", after: 1, timeout: 8), "nobody could read it: the next still moment has it")
            close.tap()
            XCTAssertTrue(close.waitForNonExistence(timeout: 1))
            pause(3)
            XCTAssertEqual(app.noted("framelessTip"), 2, "closed is closed")
        }
    }

    /// A push belongs to the page it began on: the page goes to another site under the finger, held past the
    /// line, and letting go does nothing.
    func testAPushEndsWithItsPage() throws {
        let app = try launch("/frameless", heading: "Frameless Page")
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
        let app = try launch("/frameless", heading: "Frameless Page", behind: "/long")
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

    /// As a hand does it: a flick, which leaves no time to make anything on the way.
    private func flick(_ app: XCUIApplication) {
        let start = pill(app).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)), way = reach(app)
        start.press(forDuration: 0.02, thenDragTo: start.withOffset(CGVector(dx: 0, dy: isBarOnTop(app) ? -way : way)), withVelocity: 700, thenHoldForDuration: 0)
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
        goIn(app)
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

    /// The page goes to another site by itself under the summary: it is alone there too as the sheet closes, and the
    /// edge brings back that site's bars.
    func testAnotherSiteUnderTheSummaryIsAloneToo() throws {
        // On a wide screen with the sidebar docked, which two tabs show.
        let app = try launch(
            "/frameless-article-leaves", heading: "Frameless Article", behind: "/a",
            ["-PlainTestSummaries", "-PlainFramelessWatch", "-PlainTabLayout", "left", "-PlainSidebar", "expanded"]
        )
        let sidebar = app.otherElements["sideTabs"].firstMatch, hadSidebar = sidebar.exists && sidebar.isHittable
        try needsAPinchThePageFeels(app)
        enter(app)
        pause(2)
        pinchForSummary(app)
        // It leaves 3 s after the pinch.
        pause(5)
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 5))
        staysAlone(app, "another site under the sheet")
        shot("left-under-summary")
        tapEdge(app)
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) }, "with its address")
        XCTAssertEqual(sidebar.exists && sidebar.isHittable, hadSidebar, "and its sidebar")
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

    /// Its own test: a simulator that delivers no keys skips it, and not the edge's checks above. A new tab has the bars
    /// until a page is in it.
    func testEscapeEndsItAndANewTabDoesNot() throws {
        let app = try launch("/long", heading: "Long Read", ["-PlainTestHardwareKeyboard"])
        enter(app)
        try app.typeKeyReachingPlain(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(app.waitForNote("framelessEnded.escape", after: 0, timeout: 2), "Escape ends it")
        enter(app)
        try app.typeKeyReachingPlain("t", modifierFlags: .command)
        XCTAssertTrue(app.waitForNote("framelessPaused.page", after: 0, timeout: 2), "Start has the bars")
        shot("new-tab")
        pause(1)
        app.typeText(server.address("/b") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 10))
        XCTAssertTrue(app.waitForNote("framelessReturned", after: 0, timeout: 5), "and its page is alone")
        XCTAssertTrue(waitUntil(timeout: 2) { !self.barShows(app) })
        shot("new-tab-page")
    }

    /// Another site by a link and by a redirect, back, and a link's new tab: the page is alone all the way, and the
    /// bars are not seen for a frame. Wherever it went, the edge brings them back and a push hides them again.
    func testItGoesAlongToOtherSitesAndTabs() throws {
        let app = try launchWay(to: "/frameless-hop?+", then: "/frameless-inner", ["-PlainFramelessWatch"])
        push(app, reach(app))
        XCTAssertTrue(waitUntil(timeout: 3) { !self.barShows(app) })
        pause(1)
        let page = app.webViews.firstMatch
        for round in 1...2 {
            page.links["Onward"].firstMatch.tap()
            XCTAssertTrue(app.webViews.staticTexts["Short Page"].waitFor(timeout: 10), "over a redirect, on another site")
            staysAlone(app, "another site \(round)")
            guard round == 1 else { break }
            page.buttons["Return"].firstMatch.tap()
            XCTAssertTrue(app.webViews.staticTexts["Link Page"].waitFor(timeout: 10))
            staysAlone(app, "back")
        }
        shot("another-site")
        page.links["Onward"].firstMatch.tap()
        XCTAssertTrue(app.webViews.staticTexts["Inner Page"].waitFor(timeout: 10), "in a new tab")
        staysAlone(app, "a link's new tab")
        shot("new-tab-alone")
        page.buttons["Return"].firstMatch.tap()
        XCTAssertTrue(app.webViews.staticTexts["Short Page"].waitFor(timeout: 10), "that tab closes, and the page before it is there")
        staysAlone(app, "a tab that was loaded")
        page.links["Onward"].firstMatch.tap()
        XCTAssertTrue(app.webViews.staticTexts["Inner Page"].waitFor(timeout: 10))
        staysAlone(app, "a link's new tab again")
        tapEdge(app)
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) }, "the edge ends it there too")
        pause(0.7)
        push(app, reach(app))
        XCTAssertTrue(waitUntil(timeout: 3) { !self.barShows(app) }, "a push hides the bar of a page that scrolls inside itself")
    }

    /// A page that puts the focus in its own search field: where that shows no keyboard it stays alone, and with the
    /// bars back both ways in work. Where the keyboard comes, so do the bars, until it is gone.
    func testAPageThatFocusesItsOwnField() throws {
        let app = try launchWay(to: "/frameless-focus")
        push(app, reach(app))
        XCTAssertTrue(waitUntil(timeout: 3) { !self.barShows(app) })
        pause(1)
        app.webViews.links["Onward"].firstMatch.tap()
        XCTAssertTrue(app.webViews.staticTexts["Focus Page"].waitFor(timeout: 10))
        pause(1.5)
        shot("own-focus")
        if app.keyboards.firstMatch.exists {
            XCTAssertEqual(app.noted("framelessPaused.field"), 1)
            // The check above the keyboard: a tap on this page's text leaves the field as it is.
            let done = app.buttons.matching(NSPredicate(format: "label IN {'Done', 'selected'}")).firstMatch
            XCTAssertTrue(done.exists, "\(app.toolbars.buttons.allElementsBoundByIndex.map(\.label))")
            done.tap()
            XCTAssertTrue(app.waitForNote("framelessReturned", after: 0, timeout: 4), "alone once the keyboard is gone")
        }
        staysAlone(app, "nobody types", watched: false)
        tapEdge(app)
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) })
        pause(0.7)
        push(app, reach(app))
        XCTAssertTrue(waitUntil(timeout: 3) { !self.barShows(app) }, "a push")
        pause(0.7)
        tapEdge(app)
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) })
        pause(0.7)
        app.buttons["more"].firstMatch.tap()
        let row = app.buttons["menu.hideControls"].firstMatch
        XCTAssertTrue(row.waitForStableFrame())
        row.tap()
        pause(1)
        XCTAssertTrue(waitUntil(timeout: 4) { !self.barShows(app) }, "and More's Hide Controls")
    }

    /// A menu that took the focus and was taken out of its page never says that it lost it: the bars it brought go
    /// again once it is closed.
    func testAMenuThatTookTheFocusIsLeft() throws {
        let app = try launch("/frameless-menu", heading: "Menu Page")
        push(app, reach(app))
        XCTAssertTrue(waitUntil(timeout: 3) { !self.barShows(app) })
        pause(1)
        let page = app.webViews.firstMatch
        page.buttons["Open menu"].firstMatch.tap()
        XCTAssertTrue(app.waitForNote("framelessPaused.field", after: 0, timeout: 3), "it may hold a field")
        pause(1)
        page.buttons["Close menu"].firstMatch.tap()
        XCTAssertTrue(app.waitForNote("framelessReturned", after: 0, timeout: 5), "it is gone")
        XCTAssertTrue(waitUntil(timeout: 2) { !self.barShows(app) })
    }

    /// A page that fails has the bars, whose Back is the way on, and the page that leads to is alone again. So is the page
    /// typed into a new tab, which has the bars until then.
    func testAFailedPageAndStartHaveTheBarsForAWhile() throws {
        let app = try launchWay(to: "/frameless-short?")
        push(app, reach(app))
        XCTAssertTrue(waitUntil(timeout: 3) { !self.barShows(app) })
        for round in 0...1 {
            pause(1)
            app.webViews.links["Onward"].firstMatch.tap()
            XCTAssertTrue(app.webViews.staticTexts["Short Page"].waitFor(timeout: 10))
            pause(1)
            app.webViews.links["Onward"].firstMatch.tap()
            XCTAssertTrue(app.waitForNote("framelessPaused.page", after: round, timeout: 10), "nobody answers")
            XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) })
            pause(1)
            guard round == 0 else { break }
            shot("failed")
            app.buttons["back"].firstMatch.tap()
            XCTAssertTrue(app.waitForNote("framelessReturned", after: 0, timeout: 8), "back at a page")
            XCTAssertTrue(waitUntil(timeout: 2) { !self.barShows(app) })
            XCTAssertTrue(app.webViews.staticTexts["Link Page"].exists)
        }
        app.tapNewTab()
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5))
        pause(1)
        app.typeText(server.address("/b") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 10))
        XCTAssertTrue(app.waitForNote("framelessReturned", after: 1, timeout: 6), "a page is there")
        XCTAssertTrue(waitUntil(timeout: 2) { !self.barShows(app) })
        shot("start-and-on")
    }

    /// A page whose load does not end, on another site: a push and More's Hide Controls work while it is under way.
    func testAPageThatNeverEndsItsLoad() throws {
        let app = try launchWay(to: "/frameless-endless")
        pause(1)
        let loads = app.noted("pageLoaded")
        app.webViews.links["Onward"].firstMatch.tap()
        XCTAssertTrue(app.webViews.staticTexts["Endless Page"].waitFor(timeout: 10))
        pause(1)
        push(app, reach(app))
        XCTAssertTrue(waitUntil(timeout: 3) { !self.barShows(app) }, "a push")
        pause(0.7)
        XCTAssertEqual(app.noted("pageLoaded"), loads, "it still loads")
        shot("endless")
        tapEdge(app)
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) })
        pause(0.7)
        app.buttons["more"].firstMatch.tap()
        let row = app.buttons["menu.hideControls"].firstMatch
        XCTAssertTrue(row.waitForStableFrame())
        row.tap()
        pause(1)
        XCTAssertTrue(waitUntil(timeout: 4) { !self.barShows(app) }, "and More's Hide Controls")
        XCTAssertEqual(app.noted("pageLoaded"), loads, "it still loads")
    }

    /// A page has the focus in its own field, and a keyboard is connected: somebody may type now, so the bars come. They
    /// go again as it is taken away.
    func testAKeyboardForAPageThatHasTheFocus() throws {
        let app = try launch("/frameless-focus", heading: "Focus Page", ["-PlainTestKeyboardConnects"])
        try XCTSkipIf(app.keyboards.firstMatch.waitFor(timeout: 2), "here the page's focus brings the keyboard on screen")
        enter(app)
        pause(1)
        XCTAssertFalse(barShows(app))
        let signal = {
            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName("com.theabecaster.plain.test.keyboardConnects" as CFString), nil, nil, true
            )
        }
        // The page loses and takes the focus as it would by a script: entering has forgiven the first one.
        app.webViews.buttons["Focus soon"].firstMatch.tap()
        // With a keyboard connected to the simulator this focus can bring one on screen, and then the bars are right to come.
        try XCTSkipIf(app.keyboards.firstMatch.waitFor(timeout: 3), "here the page's focus brings the keyboard on screen")
        XCTAssertFalse(barShows(app), "its own focus alone brings nothing")
        signal()
        XCTAssertTrue(app.waitForNote("framelessPaused.field", after: 0, timeout: 4), "a keyboard is there")
        XCTAssertTrue(waitUntil(timeout: 3) { self.barShows(app) })
        signal()
        XCTAssertTrue(app.waitForNote("framelessReturned", after: 0, timeout: 5), "it is gone")
        XCTAssertTrue(waitUntil(timeout: 2) { !self.barShows(app) })
    }

    /// A page with a link to `path` on another site. One that ends in a question for an address gets that of `next`
    /// back on this one, or one where nobody answers.
    private func launchWay(to path: String, then next: String? = nil, _ extra: [String] = []) throws -> XCUIApplication {
        let escaped = { (text: String) in text.addingPercentEncoding(withAllowedCharacters: .alphanumerics)! }
        return try launch(heading: "Link Page", extra) { server in
            let here = server.address("")
            let last = path.contains("?") ? escaped(next.map { "http://" + here + $0 } ?? "http://127.0.0.1:49151/") : ""
            return "/frameless-link?" + escaped("http://127.0.0.1" + here.dropFirst("localhost".count) + path + last)
        }
    }

    /// No bar, now and a moment later. `watched`: nor in any frame of this change of page (`-PlainFramelessWatch`), whose
    /// own watch has ended.
    private func staysAlone(_ app: XCUIApplication, _ name: String, watched: Bool = true) {
        if watched { XCTAssertTrue(app.waitForNote("framelessWatched", after: watches, timeout: 8), "\(name): every frame was looked at") }
        pause(1.5)
        XCTAssertFalse(barShows(app), "\(name): alone")
        guard watched else { return }
        XCTAssertEqual(app.noted("framelessBarSeen") ?? 0, 0, "\(name): the bars never showed")
        watches = app.noted("framelessWatched") ?? 0
    }

    /// Find has its own bar, over the page alone. Plain opens it (`-PlainTopWalk`): after a typed
    /// Command-F the simulator shows no keyboard, and its find bar does not close.
    func testFindLeavesItFrameless() throws {
        let app = try launch("/long", heading: "Long Read", ["-PlainTopWalk", "wait,wait,find", "-PlainTopWalkStep", "5"])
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
    /// site's own address, for one that does not and for a field in a frame of the page, and go again after it.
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
        XCTAssertTrue(app.waitForNote("framelessPaused.question", after: 0, timeout: 1), "the address says whose question it is")
        shot("other-app")
        app.alerts.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(app.waitForNote("framelessReturned", after: 0, timeout: 4), "and goes again after the answer")
        XCTAssertTrue(waitUntil(timeout: 2) { !self.barShows(app) })

        // The keys went into a component that shows nothing of its inside: it may be a field.
        page.buttons["Component"].firstMatch.tap()
        XCTAssertTrue(app.waitForNote("framelessPaused.field", after: 0, timeout: 3), "a closed component brings the bar back")
        page.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Taps'")).firstMatch.tap()
        XCTAssertTrue(app.waitForNote("framelessReturned", after: 1, timeout: 4), "it lost the keys")

        page.textFields["Framed field"].firstMatch.tap()
        XCTAssertTrue(app.waitForNote("framelessPaused.field", after: 1, timeout: 3), "a field brings the bar back")
        // The page moves for the keyboard: a tap before that lands somewhere else.
        if app.keyboards.firstMatch.waitFor(timeout: 3) { pause(0.7) }
        shot("field")
        // The text above the keyboard: the count beside the field may have moved off the screen.
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.25)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3), "the keyboard goes with the field")
        XCTAssertTrue(app.waitForNote("framelessReturned", after: 2, timeout: 4), "and it goes after it")
        pause(1)

        // The third time in a row for one page: the bars stay for now, and go again on the next page.
        page.buttons["Component"].firstMatch.tap()
        XCTAssertTrue(app.waitForNote("framelessPaused.field", after: 2, timeout: 3))
        page.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Taps'")).firstMatch.tap()
        pause(1.5)
        XCTAssertTrue(barShows(app), "no more coming and going")
        page.links["Elsewhere"].firstMatch.tap()
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 5))
        XCTAssertTrue(app.waitForNote("framelessReturned", after: 3, timeout: 4), "another site is another page")
        XCTAssertTrue(waitUntil(timeout: 2) { !self.barShows(app) })
        shot("elsewhere")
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
        // The paper is kept, and marks only what the person does.
        XCTAssertEqual(app.noted("framelessFold.back.alone"), 1)
        XCTAssertEqual(app.noted("framelessFold.in.alone"), 1)
        XCTAssertEqual(app.noted("framelessFold.back.paper"), 0)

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
            "/frameless-article", heading: "Frameless Article", ["-PlainTopWalk", "wait,wait,reader,readerclose", "-PlainTopWalkStep", "5"]
        )
        enter(app)
        XCTAssertTrue(app.waitForNote("framelessPaused.reader", after: 0, timeout: 20))
        XCTAssertTrue(waitUntil(timeout: 2) { self.barShows(app) }, "its way out is in the bar")
        shot("reader")
        XCTAssertTrue(app.waitForNote("framelessReturned", after: 0, timeout: 12), "the reader is closed")
        XCTAssertTrue(waitUntil(timeout: 2) { !self.barShows(app) })
    }

    /// A question that names no site, with the bars here for a field and Find over them: the address is there.
    func testAQuestionHasItsAddressAlsoWithFindOpen() throws {
        let app = try launch(
            "/frameless-asks-late", heading: "Frameless Page", ["-PlainTopWalk", "wait,wait,find", "-PlainTopWalkStep", "5"]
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
                // In at its top: further down it keeps every drag to itself, so none would bring the bar.
                push(app, reach(app))
                XCTAssertTrue(waitUntil(timeout: 3) { !self.barShows(app) })
                pause(1)
                app.webViews.firstMatch.swipeUp(velocity: .fast)
            } else {
                enter(app)
            }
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

    /// A way in or back that is cut off (turned round at once, the window turned, the app left) leaves no paper
    /// and no picture on screen and never holds the bar, and an ordinary scroll still moves the bar.
    func testCutOffFoldsNeverHoldTheBar() throws { try cutOff([]) }

    /// The same under Reduce Motion.
    func testCutOffCrossfadesNeverHoldTheBar() throws { try cutOff(["-PlainReduceMotion"]) }

    private func cutOff(_ motion: [String]) throws {
        addTeardownBlock { await MainActor.run { XCUIDevice.shared.orientation = .portrait } }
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
    }

    /// The same for a private page that is locked meanwhile.
    func testACutUnderThePrivateShieldLeavesNothing() throws {
        let locked = try launch("/long", heading: "Long Read", isPrivate: true, ["-PlainPrivateLock", "faceID", "-PlainPrivateLockAnswer", "unlock"])
        enterAndCut(locked, "away", "under the private shield")
    }

    private func enterAndCut(_ app: XCUIApplication, _ cut: String, _ what: String) {
        goIn(app)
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
        let app = try launch("/frameless", heading: "Frameless Page")
        try staysThroughAnotherBar(app, toCompact: { self.fold(app, "Closed") }, toWide: { self.fold(app, "Open") })
    }

    /// The same for an iPad window made narrow and wide again.
    func testAnIPadWindowMadeNarrowStaysFrameless() throws {
        try skipUnlessIPad()
        try XCTSkipIf(isMatrixWindowRow, "the row holds its window's size")
        let app = try launch("/frameless", heading: "Frameless Page")
        addTeardownBlock { @MainActor in self.widenWindow(of: app) }
        // Its lines wrap again at every width on the way: the page drifts, and the paragraph stays on screen.
        try staysThroughAnotherBar(app, within: 300, toCompact: { self.narrowWindow(of: app) }, toWide: { self.widenWindow(of: app) })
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

    private func staysThroughAnotherBar(_ app: XCUIApplication, within points: CGFloat? = nil, toCompact: @escaping () -> Void, toWide: @escaping () -> Void) throws {
        // It stands at a fixed distance under the page's top edge.
        let mark = app.webViews.links["Elsewhere"].firstMatch
        enter(app)
        pause(3)
        for (name, change) in [("compact", toCompact), ("wide", toWide), ("compact-again", toCompact)] {
            let window = app.windows.firstMatch, top = window.frame.minY, before = try XCTUnwrap(readingLine(app, below: top + 40)), markBefore = mark.frame.minY
            let hint = app.staticTexts["Tap the bottom edge to show controls"].firstMatch, hadHint = hint.exists
            change()
            waitForTheSwitch(app)
            shot(name)
            XCTAssertFalse(barShows(app), "\(name): no bar comes back")
            // Under the page's own edge, as with the bars: the Duo's outer screen covers 82 points of the page's top.
            let y = line(before.label, in: app).frame.minY, markAfter = mark.frame.minY
            print("FRAMELESS \(name): \(before.label.prefix(12)) from \(before.y - top) to \(y - window.frame.minY) in \(window.frame.size), the page's edge moved \(markAfter - window.frame.minY - markBefore + top)")
            // Through a fold `ReadingPlaceTests.testAFoldKeepsTheLineFrameless` measures the line that is held.
            if let points { XCTAssertEqual(y - markAfter, before.y - markBefore, accuracy: points, "\(name): the same paragraph at the top") }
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
                let accuracy = max(points ?? 20, abs(app.webViews.firstMatch.frame.width - width) > 1 ? 35 : 0)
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

        // Slowed down, the way in takes longer than the fold. The push waits for no other motion.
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
