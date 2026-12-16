import XCTest

/// The bar's Messages button under fast taps (owner, 2026-12-09: "if I press the message button
/// fast I can end up having no message tab open [while] the button shows open; it's broken when I
/// tap it fast"). The button shows the window's one state for Messages and nothing else
/// (docs/state-rules.md, principle 9, "A control never stores the state it shows"), so after any
/// run of taps the button, the state and the screen agree, the last tap wins (an odd count ends
/// open, an even one closed), nothing is left half way, and the page takes touches again once
/// Messages is gone. A test here fails if the button's face ever differs from the state, at rest
/// or at any frame on the way.
///
/// The gapped runs are pressed by the app (`-PlainMessagesTaps`): XCUITest waits for the app to
/// be idle before each tap, so it cannot tap inside a running transition at a chosen gap. The
/// no-wait runs are also done with real touches (`tap(withNumberOfTaps:)`).
/// Every form: a phone (the full-screen surface), the Duo closed (the surface beside the vertical
/// bar), an iPad or the Duo open (the side pane), upright and on its side. Reduce Motion: the same
/// tests on a `scripts/matrix.sh` row with Reduce Motion on (`17-motion`).
@MainActor
final class MessagesButtonTapsTests: XCTestCase {
    private var server: TestServer!

    /// Counts 2 to 5 at no gap and at 50, 120 and 250 ms, two longer runs, a single tap, and the
    /// page asked back (Done, the pane's close) while Messages is still arriving or leaving.
    private static let script = ([0, 50, 120, 250].flatMap { gap in (2...5).map { "\($0)@\(gap)" } }
        + ["7@80", "8@30", "1@0", "1@0d90", "3@60d40", "2@70d60"]).joined(separator: ";")

    override func setUp() async throws {
        continueAfterFailure = true
        server = try TestServer()
        try server.start()
    }

    override func tearDown() async throws {
        XCUIDevice.shared.orientation = .portrait
        server?.stop()
    }

    func testFastTapsEndOnTheLastTap() throws {
        let app = launch(["-PlainMessagesTaps", Self.script])
        check(finish(app, runs: Self.script))
        app.terminate()
    }

    func testFastTapsEndOnTheLastTapOnItsSide() throws {
        try skipIfDuoRotation()
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = launch(["-PlainMessagesTaps", Self.script])
        check(finish(app, runs: Self.script))
        app.terminate()
    }

    /// The window turns while the button is tapped: the first run of taps starts upright and ends
    /// on its side, the second the other way.
    func testFastTapsWhileTheWindowTurns() throws {
        try skipIfDuoRotation()
        // Two runs: an iPad takes its time to turn, and a test has two minutes.
        runInterrupted(
            ["14@220", "10@300"],
            prepareRetry: { index in
                XCUIDevice.shared.orientation = index == 0 ? .portrait : .landscapeLeft
            },
            interrupt: { _, index in
                XCUIDevice.shared.orientation = index == 0 ? .landscapeLeft : .portrait
            }
        )
    }

    /// The app leaves the screen while Messages is on its way, and comes back: nothing is left
    /// half way, and the button still shows the state.
    /// Every interrupted run must report the return (`away=0`).
    func testLeavingTheAppMidWay() throws {
        runInterrupted(["14@220", "14@220"], requireReturn: true) { app, _ in
            leaveAppAndReturn(app)
        }
    }

    /// The app leaves the screen while the side pane slides and comes back: the bar's buttons work at
    /// once (a slide's hold on the bar never outlives the slide). Beside the page only: elsewhere
    /// Messages does not slide a pane.
    func testTheBarWorksAtOnceAfterLeavingMidSlide() throws {
        runInterrupted(
            ["14@220"],
            requireReturn: true,
            interrupt: { app, _ in
                leaveAppAndReturn(app)
            },
            afterReturn: { app in
                let report = app.descendants(matching: .any)["debug.messagesTaps"].firstMatch
                let text = report.value as? String ?? ""
                // No side pane slides on a phone or the Duo closed; the other tests cover those forms.
                guard text.contains("form=pane") else { return }

                let tabs = app.tabsButton
                let messages = app.buttons["bar.messages"].firstMatch
                XCTAssertFalse(self.messagesOnScreen(app), "Messages is closed at the script's end")
                XCTAssertTrue(tabs.isHittable, "the Tabs button is in reach after the return")
                XCTAssertTrue(messages.isHittable, "the Messages button is in reach after the return")
                guard tabs.isHittable, messages.isHittable else { return }

                tabs.tap()
                let galleryDone = app.buttons["galleryDone"].firstMatch
                let openedTabs = galleryDone.waitFor(timeout: 3)
                XCTAssertTrue(openedTabs, "Tabs works at once after the return")
                if openedTabs {
                    galleryDone.tap()
                    pause(1.5)
                }

                messages.tap()
                let openedMessages = waitUntil(timeout: 3) { self.messagesOnScreen(app) }
                XCTAssertTrue(openedMessages, "Messages works at once after the return")
                if openedMessages {
                    if messages.isHittable {
                        messages.tap()
                    } else {
                        app.buttons["messages.done"].firstMatch.tap()
                    }
                    pause(1.5)
                    XCTAssertFalse(self.messagesOnScreen(app), "and closes again")
                }
            }
        )
    }

    /// A swipe that sends Messages away while it is still arriving, and at rest: beside the page
    /// the divider flung to the edge (refused while the pane still moves, and then nothing
    /// changes anywhere); over the window, Done. Whatever happens, the button shows the state.
    func testASwipeAwayWhileMessagesArrives() throws {
        let script = "1@0s40;1@0s150;1@0s900;3@60s40"
        let app = launch(["-PlainMessagesTaps", script])
        check(finish(app, runs: script))
        app.terminate()
    }

    /// A tap while Messages is still on its way out: the divider's close still settling beside
    /// the page (the pane), Done's leave still running over the window. The tap opens it again,
    /// from where it is, and the button shows it throughout.
    func testATapWhileMessagesLeaves() throws {
        let script = "1@0s1500t60;1@0s1500t250;1@0s1500t60t60"
        let app = launch(["-PlainMessagesTaps", script])
        check(finish(app, runs: script))
        app.terminate()
    }

    /// Beside the page, the button pressed while the divider settles to another width: the pane
    /// turns toward the edge from where it is; pressed again while that close settles, it turns
    /// back. Over the window the divider step does nothing, and the taps toggle as ever.
    func testATapWhileTheDividerSettles() throws {
        let script = "1@0w1500d60;1@0w1500d60t60;1@0w1500d250t60"
        let app = launch(["-PlainMessagesTaps", script])
        let text = finish(app, runs: script)
        check(text)
        for line in text.split(separator: "\n") where line != "done" {
            let parts = line.split(separator: " ")
            func value(_ key: String) -> String? {
                parts.first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) }
            }
            // Under Reduce Motion the divider crossfades and finishes at once, with no spring settle.
            if value("form") == "pane", !UIAccessibility.isReduceMotionEnabled {
                XCTAssertEqual(value("w"), "1", "the divider was settling when the next step came (\(line))")
            }
        }
        app.terminate()
    }

    /// Done tapped where it is drawn while Messages still rises over the window (a phone, the Duo
    /// closed): the touch goes to Done as seen, and a touch where Done will rest does nothing
    /// (codex review, 2026-12-10). XCUITest waits for the app to be idle before a tap, so the
    /// script sends both touches through the window's own routing (`D`). Beside the page there
    /// is no rise to tap through: Done closes the pane.
    func testDoneWhereItIsDrawnWhileMessagesRises() throws {
        let script = "1@0D40;1@0D80;1@0D120"
        let app = launch(["-PlainMessagesTaps", script])
        let text = finish(app, runs: script)
        check(text)
        for line in text.split(separator: "\n") where line != "done" {
            let parts = line.split(separator: " ")
            func value(_ key: String) -> String? {
                parts.first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) }
            }
            XCTAssertEqual(value("owner"), "0", "Done closed Messages (\(line))")
            if value("form") == "surface" {
                // Under Reduce Motion (`17-motion`) Messages fades in place: Done is where it rests.
                let fired = UIAccessibility.isReduceMotionEnabled ? "firedInPlace" : "fired"
                XCTAssertEqual(value("done"), fired, "the touch reached Done where it was drawn, not where it rests (\(line))")
            } else {
                XCTAssertEqual(value("done"), "rest", "beside the page Done closes the pane (\(line))")
            }
        }
        app.terminate()
    }

    /// Messages that looks still takes a tap: once it is within 1 pt of its place, a finger on a
    /// row reaches the row, while its spring may still be settling (lead, 2026-12-16: the Plain
    /// Team run lost a first tap on its row 5 times in 6 to the arrival's shield). Leaving, the
    /// list never takes a touch while it moves away. XCUITest cannot tap inside the arrival, so
    /// the script routes the touch through the window (`L`, `M`).
    func testMessagesThatLooksStillTakesATap() throws {
        let script = "1@0L0;1@0L0d0M40"
        let app = launch(["-PlainMessagesTaps", script])
        let text = finish(app, runs: script)
        check(text)
        let lines = text.split(separator: "\n").filter { $0 != "done" }
        XCTAssertEqual(lines.count, 2, text)
        func value(_ key: String, _ line: Substring) -> String? {
            line.split(separator: " ").first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) }
        }
        guard lines.count == 2, value("form", lines[0]) == "surface", !UIAccessibility.isReduceMotionEnabled else { return }
        XCTAssertEqual(value("done", lines[0]), "list", "a row that looks still takes the tap, its spring still running (\(lines[0]))")
        XCTAssertEqual(value("done", lines[1]), "page", "while Messages still moves away, a touch on its row goes to the page under it (\(lines[1]))")
        XCTAssertEqual(value("owner", lines[1]), "0", "Done closed Messages (\(lines[1]))")
    }

    /// Messages says when taps reach it: `arriving` while it slides in, then `settled` (the
    /// value a UI test waits for before it taps, never a fixed wait).
    func testMessagesSaysWhenItHasSettled() throws {
        let app = launch([])
        app.buttons["bar.messages"].firstMatch.tap()
        let surface = app.descendants(matching: .any)["messages"].firstMatch
        XCTAssertTrue(surface.waitFor(timeout: 10), "Messages")
        // Over the whole window it ends `settled`; beside the page (the pane: no arrival, no
        // shield) it never says `arriving`.
        let overWindow = surface.frame.width >= app.windows.firstMatch.frame.width - 1
        let settled = NSPredicate(format: overWindow ? "value == 'settled'" : "NOT (value == 'arriving')")
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: settled, evaluatedWith: surface)], timeout: 5), .completed,
                       "Messages settled (over the window: \(overWindow), value: \(String(describing: surface.value)))")
        app.terminate()
    }

    /// A finger down on Done where it is drawn while Messages rises, lifted after Messages came
    /// to rest: the tap still ends on Done and Messages closes (codex review, 2026-12-10: the
    /// rest took the shield away and the press with it). The presses fall inside Reduce
    /// Motion's 0.2 s fade too. Beside the page Done closes the pane.
    func testDoneHeldAcrossTheArrivalsEnd() throws {
        let script = "1@0H60U1200;1@0H110U900"
        let app = launch(["-PlainMessagesTaps", script])
        let text = finish(app, runs: script)
        check(text)
        for line in text.split(separator: "\n") where line != "done" {
            let parts = line.split(separator: " ")
            func value(_ key: String) -> String? {
                parts.first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) }
            }
            XCTAssertEqual(value("owner"), "0", "Done closed Messages (\(line))")
            let expected = value("form") == "surface" ? "firedAfterRest" : "rest"
            XCTAssertEqual(value("done"), expected, "the press held across the rest ended on Done (\(line))")
        }
        app.terminate()
    }

    /// Show Website in the post viewer, pressed while the viewer still opens (the local server
    /// stands in for the platform). Beside the page the press lands during the viewer's fade:
    /// the page becomes a tab at once, the change of place leaves from the screen as drawn (no
    /// jump to full opacity: codex review, 2026-12-10), the website loads in that tab and
    /// Messages stays. Over the page (a phone, the Duo closed) the press lands once the zoom has
    /// landed, and Messages closes for the page.
    func testShowWebsiteWhileTheViewerOpens() throws {
        let origin = "http://" + server.address("")
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "conversation:3", "-PlainPostViewTestSite", origin,
            "-PlainFixturePost", origin + "/post/www.instagram.com/p/ABC123/", "-PlainShowWebsiteAfter", "60",
        ]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 30), "the chat")
        // Beside a side pane the launch's new tab keeps its address field focused over the pane.
        if app.keyboards.firstMatch.exists {
            app.closeSearchSheet()
            pause(1)
        }
        let card = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Ivy Tran")).firstMatch
        XCTAssertTrue(card.waitFor(timeout: 10), "the post's card")
        card.tap()
        XCTAssertTrue(app.webViews.staticTexts["Post Website ABC123"].waitFor(timeout: 20), "Show Website loads the post's page")
        let pressed = app.descendants(matching: .any)["debug.showWebsite"].firstMatch
        XCTAssertTrue(pressed.waitFor(timeout: 5), "the press happened")
        let said = pressed.value as? String ?? ""
        let picture = app.descendants(matching: .any)["debug.showWebsite.picture"].firstMatch.value as? String
        XCTAssertFalse(app.descendants(matching: .any)["postViewer"].firstMatch.exists, "the viewer is gone")
        XCTAssertEqual(app.descendants(matching: .any)["postViewer.promoted"].firstMatch.value as? String, "same",
                       "the viewer's page became the tab with nothing loaded on the way")
        attachScreenInUse(app, "show-website-mid-opening")
        if said.contains("form=pane") {
            XCTAssertTrue(said.contains("phase=opening"), "pressed while the viewer still faded in: \(said)")
            let opacity = said.split(separator: " ").first { $0.hasPrefix("opacity=") }.flatMap { Double($0.dropFirst(8)) }
            XCTAssertTrue(opacity.map { $0 > 0 && $0 < 1 } ?? false, "the viewer was part-faded at the press: \(said)")
            XCTAssertEqual(picture, "screen", "the change of place left from the screen as drawn: \(said)")
            let messages = app.descendants(matching: .any)["chat.conversation"].firstMatch
            XCTAssertTrue(messages.exists && messages.isHittable, "beside the page Messages stays")
        } else {
            XCTAssertTrue(said.contains("form=surface"), "the press reported its form: \(said)")
            XCTAssertFalse(messagesOnScreen(app), "over the page Messages closes for it")
        }
        app.terminate()
    }

    /// A window that widens with a post open over the chat (an unfold, an iPad resize), while
    /// the card's zoom runs and with the viewer at rest: the post goes with Messages into the
    /// page area beside the pane, never away (Codex second round, 2026-12-10: the zoom's end
    /// discarded it). A test cannot unfold at a chosen moment, so the app lays the window out
    /// narrow until the post opens, then widens it (`-PlainStartNarrow`); the layout and all
    /// that follows it are the real ones. `zoom-full`: the pane was left at the whole width, so
    /// the page area must come back in sight (Codex r30). The chat found beside the viewer also
    /// shows the viewer is not modal there: a modal one hides it from the accessibility tree.
    /// Wide windows only (the Duo's inner screen, an iPad).
    func testWideningKeepsThePostOpen() throws {
        for when in ["zoom", "rest", "zoom-full"] {
            let origin = "http://" + server.address("")
            let app = XCUIApplication.introSeen()
            app.launchArguments += [
                "-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "conversation:3", "-PlainPostViewTestSite", origin,
                "-PlainFixturePost", origin + "/post/www.instagram.com/p/ABC123/", "-PlainStartNarrow",
                "-PlainWidenWhen", when == "rest" ? "rest" : "zoom",
            ]
            if when == "zoom-full" { app.launchArguments.append("-PlainPaneTakesOver") }
            app.launch()
            let window = app.windows.firstMatch
            XCTAssertTrue(window.waitFor(timeout: 10))
            try XCTSkipUnless(window.frame.width >= 600, "needs a wide window: the Duo's inner screen or an iPad (window is \(Int(window.frame.width)) pt wide)")
            let chat = app.descendants(matching: .any)["chat.conversation"].firstMatch
            XCTAssertTrue(chat.waitFor(timeout: 30), "the chat, over the window laid out narrow (\(when))")
            if app.keyboards.firstMatch.exists {
                app.closeSearchSheet()
                pause(1)
            }
            let card = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Ivy Tran")).firstMatch
            XCTAssertTrue(card.waitFor(timeout: 10), "the post's card (\(when))")
            app.tapMiddle(of: card)
            let widened = app.descendants(matching: .any)["debug.widen"].firstMatch
            XCTAssertTrue(widened.waitFor(timeout: 10), "the window widened (\(when))")
            let said = widened.value as? String ?? ""
            XCTAssertTrue(said.contains(when == "rest" ? "phase=shown zoom=0" : "zoom=1"), "widened at the moment asked for: \(said)")
            let viewer = app.descendants(matching: .any)["postViewer"].firstMatch
            let bar = app.buttons["bar.messages"].firstMatch
            let close = app.buttons["postViewer.close"].firstMatch
            let beside = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard viewer.exists, chat.exists, bar.exists, close.exists, app.showsInWindow(viewer), app.showsInWindow(chat) else { return false }
                // The post fills the page area under the bar, which stays in reach (state-rules,
                // "The post viewer"): its header's controls start below the bar. The chat is the
                // pane's, beside it.
                return viewer.frame.width < window.frame.width - 100 && !chat.frame.intersects(viewer.frame.insetBy(dx: 2, dy: 2))
                    && close.frame.minY >= bar.frame.maxY - 1
            }, object: nil)
            XCTAssertEqual(fastWait(for: [beside], timeout: 10), .completed,
                           "the post stays open, beside the pane's chat, under the bar (\(when)): viewer \(viewer.frame), chat \(chat.frame), bar button \(bar.frame), close \(close.frame)")
            attachScreenInUse(app, "widened-\(when)")
            // The page under the post (the start page) is out of VoiceOver's reach while covered.
            let coveredPage = app.buttons["start.privateTab"].firstMatch
            XCTAssertFalse(coveredPage.exists, "the page the post covers leaves the accessibility tree (\(when))")
            // Close still works where it is now, and leaves the chat.
            app.tapMiddle(of: close)
            let closed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !viewer.exists && app.showsInWindow(chat) }, object: nil)
            XCTAssertEqual(fastWait(for: [closed], timeout: 10), .completed, "Close leaves the chat beside the page (\(when))")
            XCTAssertTrue(coveredPage.waitFor(timeout: 5), "the page is VoiceOver's again once the post closes (\(when))")
            app.terminate()
        }
    }

    /// A window that narrows under a sheet with a post open beside the chat (a fold, an iPad
    /// resize, while the post's Share is up): Messages cannot show over the window under the
    /// sheet, so it closes, and the post, which is Messages', goes with it. Before, the layout
    /// pass moved the post over Messages first, and it stayed there over the page with Messages
    /// closed (independent round 27). A test cannot fold at a chosen moment, so the app lays the
    /// window out narrow once Share is up, then puts the sheet away (`-PlainNarrowUnderSheet`).
    /// Wide windows only (the Duo's inner screen, an iPad).
    func testNarrowingUnderASheetTakesThePostWithMessages() throws {
        let origin = "http://" + server.address("")
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "conversation:3", "-PlainPostViewTestSite", origin,
            "-PlainFixturePost", origin + "/post/www.instagram.com/p/ABC123/", "-PlainNarrowUnderSheet",
        ]
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitFor(timeout: 10))
        try XCTSkipUnless(window.frame.width >= 600, "needs a wide window: the Duo's inner screen or an iPad (window is \(Int(window.frame.width)) pt wide)")
        let chat = app.descendants(matching: .any)["chat.conversation"].firstMatch
        XCTAssertTrue(chat.waitFor(timeout: 30), "the chat beside the page")
        if app.keyboards.firstMatch.exists {
            app.closeSearchSheet()
            // The chat moves as the keyboard leaves: the card is found once it has.
            XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "the search sheet closed")
            pause(1)
        }
        let card = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Ivy Tran")).firstMatch
        XCTAssertTrue(card.waitFor(timeout: 10), "the post's card")
        app.tapMiddle(of: card)
        let viewer = app.descendants(matching: .any)["postViewer"].firstMatch
        let more = app.buttons["postViewer.more"].firstMatch
        XCTAssertTrue(more.waitFor(timeout: 10) && app.showsInWindow(viewer), "the post beside the chat")
        pause(1)
        more.tap()
        let share = app.buttons["Share…"].firstMatch
        XCTAssertTrue(share.waitFor(timeout: 5), "the post's menu has Share")
        share.tap()
        let narrowed = app.descendants(matching: .any)["debug.narrow"].firstMatch
        XCTAssertTrue(narrowed.waitFor(timeout: 20), "the window narrowed under the Share sheet")
        let said = narrowed.value as? String ?? ""
        XCTAssertTrue(said.contains("open=false"), "under a sheet, Messages closed: \(said)")
        XCTAssertTrue(said.contains("viewer=closed"), "and the post went with it: \(said)")
        pause(1)
        attachScreenInUse(app, "narrowed-under-sheet")
        XCTAssertFalse(viewer.exists, "no post is left over the page")
        XCTAssertFalse(messagesOnScreen(app), "Messages is closed")
        app.terminate()
    }

    /// Real touches, no wait between them: two, three, four and five taps on the button. Where
    /// the button keeps its place and stays in reach while Messages is open (beside the Duo's
    /// vertical bar) every tap must arrive and the last one win. Where it moves or is covered
    /// when Messages opens (the pane narrows the bar, a phone's surface covers it) later touches
    /// never reach another bar control while the pane slides, and the button still shows what is
    /// there.
    func testRealTapsWithNoWait() throws {
        let app = launch([])
        let button = app.buttons["bar.messages"].firstMatch
        XCTAssertTrue(button.waitFor(timeout: 20), "the bar has Messages")
        pause(1.5)
        // One plain tap says which kind of bar this is: does the button stay under the finger?
        let place = button.frame
        button.tap()
        pause(2)
        XCTAssertTrue(messagesOnScreen(app), "a tap opens Messages")
        let stays = button.exists && button.isHittable && button.frame == place
        if button.exists, button.isHittable { button.tap() } else { app.buttons["messages.done"].firstMatch.tap() }
        pause(1.5)
        XCTAssertFalse(messagesOnScreen(app), "and the page comes back")
        for count in 2...5 {
            XCTAssertTrue(button.exists && button.isHittable, "\(count) taps: the button is in the bar")
            guard button.exists, button.isHittable else { break }
            button.tap(withNumberOfTaps: count, numberOfTouches: 1)
            pause(2)
            let shown = messagesOnScreen(app)
            let other = otherScreen(app)
            XCTAssertNil(other, "\(count) taps on Messages opened \(other ?? "")")
            if other == "the tab gallery" {
                app.buttons["galleryDone"].firstMatch.tap()
                pause(1.5)
            }
            // A phone's full-screen Messages covers the bar, and its Done goes back. Beside the
            // page (an iPad, the Duo open) no other bar control takes a touch while the pane
            // slides (rule C), so no search or gallery may open; the keyboard branch only
            // recovers so later counts still run.
            guard button.exists, button.isHittable else {
                XCTAssertFalse(stays, "\(count) taps: the button left a bar it stays in")
                if !shown, app.keyboards.firstMatch.exists {
                    app.closeSearchSheet()
                    pause(1.5)
                    XCTAssertTrue(button.exists && button.isHittable, "\(count) taps: the bar is back after the search")
                    XCTAssertEqual(button.isSelected, messagesOnScreen(app), "\(count) taps: the button shows what is on screen")
                    if messagesOnScreen(app) { button.tap(); pause(1.5) }
                    continue
                }
                XCTAssertTrue(shown, "\(count) taps: the bar is covered only by Messages")
                app.buttons["messages.done"].firstMatch.tap()
                pause(1.5)
                XCTAssertFalse(messagesOnScreen(app), "\(count) taps: Done goes back to the page")
                continue
            }
            XCTAssertEqual(button.isSelected, shown, "\(count) taps: the button shows what is on screen")
            if stays { XCTAssertEqual(shown, count % 2 == 1, "\(count) taps: every tap arrives, the last one wins") }
            if shown {
                button.tap()
                pause(1.5)
            }
            XCTAssertFalse(messagesOnScreen(app), "\(count) taps: closed for the next run")
            XCTAssertFalse(button.isSelected, "\(count) taps: the button shows the page")
        }
        app.terminate()
    }

    /// A link tapped in a chat (owner, 2026-12-09: "it stays on the Messages sheet; it should
    /// dismiss then and just show me the link I clicked in a tab"). Where Messages covers the
    /// page it closes and the page shows in a new tab; beside the page (the pane) it stays and the
    /// page loads beside it. At rest, while Messages is still arriving, twice in a row, and
    /// after Done. The button shows the state throughout.
    func testALinkFromAChatGivesThePageBack() throws {
        let script = "1@0l900;1@0l90;1@0l900l40l40;1@0d60l40;3@70l300"
        let app = launch(["-PlainMessagesTaps", script, "-PlainMessagesTapsLink", "http://" + server.address("/a")])
        let text = finish(app, runs: script)
        check(text)
        let lines = text.split(separator: "\n").filter { $0 != "done" }
        func tabs(_ line: Substring) -> Int {
            line.split(separator: " ").first { $0.hasPrefix("tabs=") }.flatMap { Int($0.dropFirst(5)) } ?? 0
        }
        // One tab at the start; each link tapped with Messages open opens one. Over the page the
        // first link closes Messages, so the two after it have no chat to be tapped in; beside
        // the page all three open. The fourth run's link comes after Done.
        let wide = lines.first?.contains("form=pane") == true
        XCTAssertEqual(lines.map(tabs), wide ? [2, 3, 6, 6, 7] : [2, 3, 4, 4, 5], "each link opened its tab: \(text)")
        let page = app.webViews.staticTexts["Page A"].waitFor(timeout: 10)
        attachScreenInUse(app, "link-from-chat-end")
        XCTAssertTrue(page, "the link's page is on screen")
        app.terminate()
    }

    /// A comment mention in a chat (owner, TestFlight 2026-12-13: "it opens the site comments and
    /// the new tab but the new tab just stays white"): the thread opens over a new tab, and that
    /// tab loads the card's page, not a blank one.
    func testACommentMentionFromAChatLoadsItsPage() throws {
        let script = "1@0m900"
        let app = launch([
            "-PlainTestComments", "shared", "-PlainTestCommentsHost", "nytimes.com",
            "-PlainMessagesTaps", script, "-PlainMessagesTapsLink", "http://" + server.address("/a"),
        ])
        defer { app.terminate() }
        let text = finish(app, runs: script)
        let line = try XCTUnwrap(text.split(separator: "\n").first { $0 != "done" })
        XCTAssertTrue(line.contains("tabs=2"), "the mention opened a new tab (\(line))")
        let sheet = app.descendants(matching: .any)["siteCommentsSheet"].firstMatch
        XCTAssertTrue(sheet.waitFor(timeout: 30), "the thread opens over the new tab (\(line))")
        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitFor(timeout: 10), "the sheet's Done")
        done.tap()
        XCTAssertTrue(sheet.waitForAbsence(timeout: 10), "the sheet closes")
        let page = app.webViews.staticTexts["Page A"].firstMatch.waitFor(timeout: 30)
        attachScreenInUse(app, "comment-mention-page")
        XCTAssertTrue(page, "the new tab loads the card's page, not a blank one")
    }

    /// Two taps in one turn open and close Messages, a Site Comments link is sent at once, and the
    /// button opens Messages 150 ms later while iOS takes 1.5 s to answer no app (second round 31):
    /// the newer Messages choice stands (Messages stays open), while the late link still opens its
    /// tab behind/beside Messages.
    func testALinkAnsweredLateLeavesMessagesAsLastAsked() throws {
        let script = "2@0c0t150"
        let app = launch([
            "-PlainAppLinkAnswer", "late",
            "-PlainMessagesTaps", script,
            "-PlainMessagesTapsLink", "http://" + server.address("/a"),
        ])
        let text = finish(app, runs: script)
        check(text)
        let line = try XCTUnwrap(text.split(separator: "\n").first { $0 != "done" })
        func value(_ key: String) -> String? {
            line.split(separator: " ").first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) }
        }
        XCTAssertEqual(value("want"), "1", "the last intent was Messages open (\(line))")
        XCTAssertEqual(value("owner"), "1", "Messages stays open after the late link answer (\(line))")
        XCTAssertEqual(value("shown"), "1", "Messages stays on screen (\(line))")
        // One tab at the start; the late link still opened its tab while Messages stayed open.
        XCTAssertEqual(value("tabs"), "2", "the late link opened its tab (\(line))")
        XCTAssertEqual(value("links"), "1/1", "the link check ran and answered before the report (\(line))")
        app.terminate()
    }

    /// Two taps in one turn open and close Messages, a Site Comments link is sent at once, then
    /// Messages opens, takes Full Width once it rests, and switches to History before iOS takes
    /// 3 s to answer no app (Codex r79): the late link still opens its tab, while its pane effect
    /// is skipped so History keeps Full Width as last asked. Pane rows only.
    func testALateLinkOpensButLeavesThePaneAsLastAsked() throws {
        let script = "2@0c0t100F100h100"
        let app = launch([
            "-PlainAppLinkAnswer", "late:3000",
            "-PlainMessagesTaps", script,
            "-PlainMessagesTapsLink", "http://" + server.address("/a"),
        ])
        defer { app.terminate() }
        let text = finish(app, runs: script)
        let line = try XCTUnwrap(text.split(separator: "\n").first { $0 != "done" })
        func value(_ key: String) -> String? {
            line.split(separator: " ").first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) }
        }
        try XCTSkipIf(value("form") == "surface", "needs the side pane: wide windows only (\(line))")
        XCTAssertEqual(value("section"), "history", "the pane stayed on History after the late answer (\(line))")
        XCTAssertEqual(value("full"), "1", "the pane kept Full Width after the late answer (\(line))")
        XCTAssertEqual(value("want"), "0", "History left Messages (\(line))")
        XCTAssertEqual(value("owner"), "0", "Messages is no longer open (\(line))")
        XCTAssertEqual(value("button"), "0", "the button shows Messages closed (\(line))")
        XCTAssertEqual(value("shown"), "0", "Messages is not shown (\(line))")
        XCTAssertEqual(value("mid"), "ok", "the button never differed from the state (\(line))")
        XCTAssertEqual(value("tabs"), "2", "the late link still opened its tab (\(line))")
        XCTAssertEqual(value("links"), "1/1", "the link check ran and answered before the report (\(line))")
        XCTAssertEqual(value("chrome"), "1", "the page's bar is on screen (\(line))")
        XCTAssertEqual(value("gone"), "1", "nothing of Messages is left or still moving (\(line))")
    }

    /// A post card tapped in the side pane whose app check answers late (6 s) while the person
    /// switched the pane to History and back to Messages (second round 31): a control tap first
    /// proves the card opens the post viewer when nothing changes, then the race switches away and
    /// back before iOS answers — content is never dropped by the side-pane gate, so after the late
    /// answer the post still opens in the viewer and Messages stays in the pane. Wide windows only
    /// (where Messages shows in the side pane).
    func testAPostAnsweredLateStillOpensAndMessagesStays() throws {
        let origin = "http://" + server.address("")
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "conversation:3", "-PlainPostViewTestSite", origin,
            "-PlainFixturePost", origin + "/post/www.instagram.com/p/ABC123/", "-PlainAppLinkAnswer", "late:6000",
        ]
        app.launch()
        defer { app.terminate() }
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitFor(timeout: 10))
        try XCTSkipUnless(window.frame.width >= 600, "needs a wide window: the Duo's inner screen or an iPad (window is \(Int(window.frame.width)) pt wide)")
        let chat = app.descendants(matching: .any)["chat.conversation"].firstMatch
        XCTAssertTrue(chat.waitFor(timeout: 30), "the chat beside the page")
        if app.keyboards.firstMatch.exists {
            app.closeSearchSheet()
            XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "the search sheet closed")
            pause(1)
        }
        let card = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Ivy Tran")).firstMatch
        XCTAssertTrue(card.waitFor(timeout: 10), "the post's card")
        let history = app.buttons["sidePane.section.history"].firstMatch
        let messages = app.buttons["sidePane.section.messages"].firstMatch
        XCTAssertTrue(history.waitFor(timeout: 5), "the pane's History section")
        XCTAssertTrue(messages.waitFor(timeout: 5), "the pane's Messages section")
        // Control: tapping the card with nothing else happening opens the viewer after the 6 s answer.
        let viewer = app.descendants(matching: .any)["postViewer"].firstMatch
        app.tapMiddle(of: card)
        XCTAssertTrue(viewer.waitFor(timeout: 12), "the card opens the viewer when nothing changed")
        let close = app.buttons["postViewer.close"].firstMatch
        XCTAssertTrue(close.waitFor(timeout: 5), "the post viewer's close button")
        app.tapMiddle(of: close)
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !viewer.exists && app.showsInWindow(chat) }, object: nil)
        XCTAssertEqual(fastWait(for: [closed], timeout: 10), .completed, "closing the viewer leaves the chat beside the page")
        let offers = app.descendants(matching: .any)["debug.cardOffers"].firstMatch
        XCTAssertTrue(offers.waitFor(timeout: 5), "the card offer counter")
        XCTAssertEqual(offers.value as? String, "started=1 answered=1", "the control tap ran one card offer to completion")
        // Race: tap the card, then switch to History and back to Messages before the 6 s check answers.
        let start = Date()
        app.tapMiddle(of: card)
        XCTAssertTrue(
            waitUntil(timeout: 2) { (offers.value as? String)?.contains("started=2") == true },
            "the second card offer started (\(offers.value as? String ?? "nil"))"
        )
        history.tap()
        XCTAssertTrue(waitUntil(timeout: 2) { history.isSelected }, "the pane switched to History")
        messages.tap()
        XCTAssertTrue(waitUntil(timeout: 2) { messages.isSelected }, "the pane switched back to Messages")
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 5, "the switch landed before iOS answered (\(elapsed) s)")
        XCTAssertEqual(offers.value as? String, "started=2 answered=1", "the second card offer spanned both section changes")
        XCTAssertTrue(
            waitUntil(timeout: 12) { (offers.value as? String)?.contains("answered=2") == true },
            "the second card offer answered (\(offers.value as? String ?? "nil"))"
        )
        XCTAssertTrue(viewer.waitFor(timeout: 5), "the late card answer still opens the post viewer beside Messages")
        XCTAssertTrue(chat.exists, "Messages is still in the pane")
    }

    /// A link's menu while Messages is open (the post viewer's page over a chat): Open in New Tab
    /// brings the page to the front, so Messages over it closes; Open in Background keeps
    /// Messages, and the tab waits behind. Beside the page (the pane) Messages stays for both.
    func testALinksMenuGivesThePageBackOnlyInFront() throws {
        let script = "1@0n900;1@0b900;1@0n90"
        let app = launch(["-PlainMessagesTaps", script, "-PlainMessagesTapsLink", "http://" + server.address("/a")])
        let text = finish(app, runs: script)
        check(text)
        let lines = text.split(separator: "\n").filter { $0 != "done" }
        func value(_ line: Substring, _ key: String) -> String? {
            line.split(separator: " ").first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) }
        }
        XCTAssertEqual(lines.compactMap { value($0, "tabs") }, ["2", "3", "4"], "each item opened its tab: \(text)")
        let wide = lines.first.flatMap { value($0, "form") } == "pane"
        // In the background Messages stays, wherever it shows.
        XCTAssertEqual(lines.dropFirst().first.flatMap { value($0, "owner") }, "1", "Open in Background keeps Messages: \(text)")
        XCTAssertEqual(lines.first.flatMap { value($0, "owner") }, wide ? "1" : "0", "Open in New Tab: \(text)")
        app.terminate()
    }

    /// A link from another app while Messages is open on a chat: over the page, Messages closes
    /// and the page shows; beside the page it stays. Opened again, Messages is on the same chat.
    func testALinkFromOutsideGivesThePageBack() throws {
        let app = launch([])
        let opener = app.buttons["bar.messages"].firstMatch
        XCTAssertTrue(opener.waitFor(timeout: 20), "the bar has Messages")
        opener.tap()
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        XCTAssertTrue(list.waitFor(timeout: 10), "Messages' list")
        // Messages takes no touch while it arrives: the row is tapped once it rests.
        pause(1.5)
        let pinned = app.descendants(matching: .any).matching(identifier: "messages.pinned").firstMatch
        let row = app.descendants(matching: .any).matching(identifier: "messages.row").firstMatch
        if pinned.exists, pinned.isHittable { pinned.tap() } else { row.tap() }
        let chat = app.descendants(matching: .any)["chat.conversation"].firstMatch
        XCTAssertTrue(chat.waitFor(timeout: 10), "Messages is open on a chat")
        pause(1.5)
        let wide = app.descendants(matching: .any)["sidePane"].firstMatch.exists
        var components = URLComponents(string: "\(Self.scheme)://open")!
        components.queryItems = [URLQueryItem(name: "url", value: "http://" + server.address("/a")), URLQueryItem(name: "from", value: "app")]
        XCUIDevice.shared.system.open(components.url!)
        let confirm = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"]
        if confirm.waitFor(timeout: 3) { confirm.tap() }
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 15), "the link's page is on screen")
        pause(1.5)
        let button = app.buttons["bar.messages"].firstMatch
        XCTAssertTrue(button.waitFor(timeout: 5), "the bar is back")
        if wide {
            XCTAssertTrue(messagesOnScreen(app), "beside the page, Messages stays")
            XCTAssertTrue(button.isSelected, "and the button says so")
        } else {
            XCTAssertFalse(messagesOnScreen(app), "over the page, Messages closed")
            XCTAssertFalse(button.isSelected, "and the button says so")
            button.tap()
            XCTAssertTrue(chat.waitFor(timeout: 5), "opened again, Messages is on the same chat")
        }
        attachScreenInUse(app, "link-from-outside")
        app.terminate()
    }

    /// The system's Undo Close Tab while Messages is open (second round 21): the tab it brings
    /// back is a page asked for, whichever way the undo came (a shake here, the way a phone
    /// undoes; ⌘Z, the Edit menu or three fingers reach the same undo). Over the page, Messages
    /// closes and the tab shows; beside the page it stays.
    func testUndoCloseTabGivesThePageBack() throws {
        let app = launch([])
        try app.typeKeyReachingPlain("t", modifierFlags: .command)
        let field = app.textFields["searchField"]
        XCTAssertTrue(waitUntil(timeout: 6) { field.exists && field.hasKeyboardFocus }, "⌘T opens the field")
        field.typeText(server.address("/a") + "\n")
        app.waitForPage("Page A")
        try app.typeKeyReachingPlain("w", modifierFlags: .command)
        app.waitForPage("Long Read")
        let button = app.buttons["bar.messages"].firstMatch
        XCTAssertTrue(button.waitFor(timeout: 10), "the bar has Messages")
        button.tap()
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        XCTAssertTrue(list.waitFor(timeout: 10), "Messages' list")
        pause(1.5)
        let wide = app.descendants(matching: .any)["sidePane"].firstMatch.exists
        // The simulator's Device > Shake: the system asks the window's undo.
        XCTAssertTrue(Self.shakeSimulator(), "the simulator took the shake")
        // The undo's alert has Cancel and Undo. On a simulator's first undo the system then shows
        // its one-time tip ("Undo", "Double-tap with three fingers.", OK only) over the app, and
        // the tab is not back while it shows (tier 1 and the matrix, 2026-12-11: the tip after
        // Undo, on every fresh simulator). Past a tip, if the undo did not go through, one more
        // shake: Undo again, or Redo (nothing left to undo), cancelled. A tip before the alert is
        // passed the same way.
        // The tip is not one of the app's alerts (the red run, 2026-12-11: `app.alerts` never saw
        // it while it stayed up 25 s): its OK is looked for in the app and in SpringBoard, as an
        // alert's button or any button, and both trees are attached once after the Undo.
        // On an iPad the tip is UIKit's paged "Productivity Gestures" sheet, its button Continue
        // (ipad-mini-motion row, 2026-12-11): a button the system's tips use, without an
        // identifier, only while a tip's own words show outside the page, never while an alert is
        // up (a page's alert OK has no identifier either: Codex r73, r74), and never when the page
        // has such a button too. Tapped until no tip is left.
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let tipLabels = NSPredicate(format: "label IN %@ AND identifier == ''", ["OK", "Continue", "Done"])
        let tipWords = NSPredicate(format: "label == 'Productivity Gestures' OR label CONTAINS[c] 'three fingers'")
        func tipOK() -> XCUIElement? {
            for root in [app, springboard] as [XCUIApplication] {
                guard !root.alerts.firstMatch.exists,
                      root.staticTexts.matching(tipWords).count > root.webViews.staticTexts.matching(tipWords).count,
                      root.webViews.buttons.matching(tipLabels).count == 0 else { continue }
                let candidate = root.buttons.matching(tipLabels).firstMatch
                if candidate.exists { return candidate }
            }
            return nil
        }
        let cancel = app.alerts.buttons["Cancel"].firstMatch
        let undo = app.alerts.buttons["Undo"].firstMatch
        let page = app.webViews.staticTexts["Page A"]
        var offered = false
        var traced = false
        for attempt in 0..<3 {
            if attempt > 0 { XCTAssertTrue(Self.shakeSimulator(), "the simulator took the shake again") }
            guard waitUntil(timeout: 5, { cancel.exists || tipOK() != nil }) else { continue }
            if cancel.exists {
                // Nothing left to undo (the undo went through past the tip): Redo, not Undo.
                guard undo.exists else {
                    cancel.tap()
                    break
                }
                offered = true
                undo.tap()
                let tipped = waitUntil(timeout: 4) { tipOK() != nil }
                if !traced {
                    traced = true
                    for (name, root) in [("app", app), ("springboard", springboard)] as [(String, XCUIApplication)] {
                        let tree = XCTAttachment(string: root.debugDescription)
                        tree.name = "after-undo-\(name)-tree"
                        tree.lifetime = .keepAlways
                        add(tree)
                    }
                }
                guard tipped else { break }
            }
            guard tipOK() != nil else { continue }
            for _ in 0..<6 {
                guard let ok = tipOK() else { break }
                ok.tap()
                pause(1)
            }
            pause(0.5)
            // Past the tip the undo may go through: seen when the page shows or Messages left.
            if offered, page.exists || !messagesOnScreen(app) { break }
        }
        XCTAssertTrue(offered, "a shake offers Undo Close Tab")
        // A tip that came later than the wait above is passed the same way.
        if waitUntil(timeout: 3, { tipOK() != nil }) {
            for _ in 0..<6 {
                guard let ok = tipOK() else { break }
                ok.tap()
                pause(1)
            }
        }
        XCTAssertFalse(app.alerts.firstMatch.exists, "no alert is left")
        XCTAssertNil(tipOK(), "no tip is left")
        pause(1.5)
        attachScreenInUse(app, "undo-close")
        if wide {
            XCTAssertTrue(page.waitFor(timeout: 10), "the closed tab is back")
            XCTAssertTrue(messagesOnScreen(app), "beside the page, Messages stays")
            XCTAssertTrue(button.isSelected, "and the button says so")
        } else {
            XCTAssertFalse(messagesOnScreen(app), "over the page, Messages closed for the tab undone")
            if messagesOnScreen(app) {
                // Messages hides the page from VoiceOver and from the test: closed, the page under
                // it shows whether the undo brought the tab back.
                if button.exists, button.isHittable { button.tap() } else { app.buttons["messages.done"].firstMatch.tap() }
                pause(1)
            }
            XCTAssertTrue(page.waitFor(timeout: 10), "the closed tab is back")
            XCTAssertTrue(button.waitFor(timeout: 5) && !button.isSelected, "and the button says so")
        }
        app.terminate()
    }

    /// Posts the notification the Simulator's Device > Shake posts (`notify_post`, looked up at
    /// run time: the test target imports no module that declares it). The runner and the app
    /// share the simulator's notification center.
    private static func shakeSimulator() -> Bool {
        typealias NotifyPost = @convention(c) (UnsafePointer<CChar>) -> UInt32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "notify_post") else { return false }
        return unsafeBitCast(symbol, to: NotifyPost.self)("com.apple.UIKit.SimulatorShake") == 0
    }

    private static let scheme: String = {
        guard let scheme = Bundle(for: MessagesButtonTapsTests.self).object(forInfoDictionaryKey: "PlainLinkScheme") as? String,
              scheme.hasPrefix("plainbrowser") else { preconditionFailure("PlainUITests/Info.plist has no PlainLinkScheme") }
        return scheme
    }()

    /// The frame strip of fast taps, the motion slowed to 15% so screenshots can follow it:
    /// three taps (open, turned around, open again), four (ends closed), and Done mid-way.
    /// On request only: `TEST_RUNNER_PLAIN_CAPTURE=1`.
    func testCaptureFastTapsStrip() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        // 900 ms at 15% is a tap every 135 ms of the motion's own time.
        let script = "3@900;4@900;2@900d600"
        let app = launch(["-PlainMessagesTaps", script, "-PlainMessagesTapsSpeed", "0.15"])
        let report = app.descendants(matching: .any)["debug.messagesTaps"].firstMatch
        XCTAssertTrue(report.waitFor(timeout: 30), "the script's report")
        for run in 1...3 {
            guard waitUntil(timeout: 40, { report.label == "run \(run)" }) else { continue }
            for frame in 0..<28 {
                attachScreenInUse(app, String(format: "taps-run%d-%02d", run, frame))
            }
        }
        // The strip's runs pass the same checks, frame by frame (`pops`: no flash).
        check(finish(app, runs: script))
        app.terminate()
    }

    /// The frame strip of a chat's link over the full-screen Messages: Messages goes down as the
    /// page comes in, one move (beside the page, the pane stays and the page loads beside it).
    /// The motion slowed to 15%; Messages is at rest before the link. On request only.
    func testCaptureChatLinkStrip() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let script = "1@0l5000"
        let app = launch(["-PlainMessagesTaps", script, "-PlainMessagesTapsLink", "http://" + server.address("/a"), "-PlainMessagesTapsSpeed", "0.15"])
        let report = app.descendants(matching: .any)["debug.messagesTaps"].firstMatch
        XCTAssertTrue(report.waitFor(timeout: 30), "the script's report")
        guard waitUntil(timeout: 40, { report.label == "run 1" }) else { return XCTFail("the run started") }
        pause(4.7)
        for frame in 0..<28 {
            attachScreenInUse(app, String(format: "link-%02d", frame))
        }
        check(finish(app, runs: script))
        app.terminate()
    }

    // MARK: Helpers

    /// The screen the app is on, picked once: the Duo has two, and `XCUIScreen.main` is the
    /// folded-away outer one while the inner shows the app (its shots came out black). The one
    /// whose shape matches the app's window.
    private var screenInUse: XCUIScreen?

    private func attachScreenInUse(_ app: XCUIApplication, _ name: String) {
        if screenInUse == nil {
            let window = app.windows.firstMatch.frame.size
            let shape = window.height > 0 ? window.width / window.height : 0
            screenInUse = XCUIScreen.screens.count < 2 ? XCUIScreen.main : XCUIScreen.screens.first { screen in
                let size = screen.screenshot().image.size
                return size.height > 0 && abs(size.width / size.height - shape) < 0.03
            } ?? XCUIScreen.main
        }
        let attachment = XCTAttachment(screenshot: (screenInUse ?? XCUIScreen.main).screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Runs `runs` in one launch, interrupting each run as it starts, and redoes any run whose
    /// interruption missed (`cut=0`) in its own launch, up to `maxAttempts` attempts per run.
    private func runInterrupted(
        _ runs: [String],
        maxAttempts: Int = 3,
        requireReturn: Bool = false,
        prepareRetry: (Int) -> Void = { _ in },
        interrupt: (XCUIApplication, Int) -> Void,
        afterReturn: (XCUIApplication) -> Void = { _ in }
    ) {
        func cutValue(_ line: String) -> String? {
            line.split(separator: " ").first { $0.hasPrefix("cut=") }.map { String($0.dropFirst(4)) }
        }
        let script = runs.joined(separator: ";")
        let app = launch(["-PlainMessagesTaps", script])
        let report = app.descendants(matching: .any)["debug.messagesTaps"].firstMatch
        XCTAssertTrue(report.waitFor(timeout: 30), "the script's report")
        for index in runs.indices {
            XCTAssertTrue(waitUntil(timeout: 40) { report.label == "run \(index + 1)" || (report.value as? String)?.hasSuffix("done") == true },
                          "run \(index + 1) starts")
            interrupt(app, index)
        }
        let text = finish(app, runs: script)
        check(text, requireReturn: requireReturn)
        afterReturn(app)
        app.terminate()

        let lines = text.split(separator: "\n").filter { $0 != "done" }.map(String.init)
        for (index, runScript) in runs.enumerated() {
            var lastLine = index < lines.count ? lines[index] : ""
            var cut = cutValue(lastLine)
            var attempt = 1
            while cut == "0", attempt < maxAttempts {
                attempt += 1
                prepareRetry(index)
                let retryApp = launch(["-PlainMessagesTaps", runScript])
                let retryReport = retryApp.descendants(matching: .any)["debug.messagesTaps"].firstMatch
                XCTAssertTrue(retryReport.waitFor(timeout: 30), "the script's report")
                XCTAssertTrue(waitUntil(timeout: 40) { retryReport.label == "run 1" || (retryReport.value as? String)?.hasSuffix("done") == true },
                              "run 1 starts")
                interrupt(retryApp, index)
                let retryText = finish(retryApp, runs: runScript)
                check(retryText, requireReturn: requireReturn)
                afterReturn(retryApp)
                retryApp.terminate()
                lastLine = retryText.split(separator: "\n").first { $0 != "done" }.map(String.init) ?? ""
                cut = cutValue(lastLine)
            }
            XCTAssertEqual(cut, "1", "the interruption never landed while the run moved after \(maxAttempts) attempts (\(lastLine))")
        }
    }

    /// Waits for the script's end and returns its report.
    private func finish(_ app: XCUIApplication, runs script: String) -> String {
        let report = app.descendants(matching: .any)["debug.messagesTaps"].firstMatch
        XCTAssertTrue(report.waitFor(timeout: 30), "the script's report")
        let runs = script.split(separator: ";").count
        let finished = waitUntil(timeout: TimeInterval(60 + runs * 30)) { (report.value as? String)?.hasSuffix("done") == true }
        let text = report.value as? String ?? ""
        XCTAssertTrue(finished, "the script ran to its end: \(text)")
        XCTAssertEqual(text.split(separator: "\n").filter { $0 != "done" }.count, runs, "one line per run: \(text)")
        let attachment = XCTAttachment(string: text)
        attachment.name = "messages-taps-report"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertFalse(messagesOnScreen(app), "closed at the end")
        return text
    }

    /// Every run: the last intent won; the button, the state and the screen agree; they agreed
    /// at every frame; the page takes touches once Messages is gone.
    private func check(_ report: String, requireReturn: Bool = false) {
        for line in report.split(separator: "\n") where line != "done" {
            let parts = line.split(separator: " ")
            guard let run = parts.first else { continue }
            func value(_ key: String) -> String? {
                parts.first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) }
            }
            XCTAssertEqual(value("owner"), value("want"), "\(run): the last tap wins (\(line))")
            XCTAssertEqual(value("button"), value("owner"), "\(run): the button shows the state (\(line))")
            XCTAssertEqual(value("shown"), value("owner"), "\(run): the screen shows the state (\(line))")
            XCTAssertEqual(value("mid"), "ok", "\(run): the button never differed from the state (\(line))")
            XCTAssertEqual(value("pops"), "0", "\(run): Messages never moved against the state, no flash (\(line))")
            if requireReturn, value("cut") == "1" {
                XCTAssertEqual(value("away"), "0", "\(run): the app came back with nothing of the side pane mid-slide (\(line))")
            } else if let away = value("away"), away != "-" {
                XCTAssertEqual(away, "0", "\(run): nothing of the side pane was mid-slide when the app came back (\(line))")
            }
            if value("owner") == "0" {
                XCTAssertEqual(value("page"), "1", "\(run): the page takes touches again (\(line))")
                XCTAssertEqual(value("chrome"), "1", "\(run): the page's bar is back (\(line))")
                XCTAssertEqual(value("gone"), "1", "\(run): nothing of Messages is left or still moving (\(line))")
            } else if value("form") == "surface" {
                XCTAssertEqual(value("chrome"), "0", "\(run): the bar is out while Messages fills the window (\(line))")
                XCTAssertEqual(value("page"), "0", "\(run): the page under Messages takes no touches (\(line))")
            } else {
                XCTAssertEqual(value("page"), "1", "\(run): beside the pane the page takes touches (\(line))")
                XCTAssertEqual(value("chrome"), "1", "\(run): beside the pane the page's bar is there (\(line))")
            }
        }
    }

    private func messagesOnScreen(_ app: XCUIApplication) -> Bool {
        let window = app.windows.firstMatch.frame
        let messages = app.descendants(matching: .any)["messages"].firstMatch
        guard messages.exists else { return false }
        let seen = messages.frame.intersection(window)
        return !seen.isNull && seen.width > messages.frame.width - 1 && seen.height > messages.frame.height - 1
    }

    private func otherScreen(_ app: XCUIApplication) -> String? {
        if app.buttons["galleryDone"].firstMatch.exists { return "the tab gallery" }
        if app.keyboards.firstMatch.exists { return "the address search" }
        return nil
    }

    private func launch(_ extra: [String]) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard"] + extra
        app.launch()
        app.go(to: server.address("/long"), heading: "Long Read")
        return app
    }
}
