import XCTest

/// The unattended drivers of the Messages phase 0 proofs (docs/research/messages-proofs.md):
/// `scripts/proofs-duo.sh run-all` runs them on the Duo through the Proofs test plan, Debug only.
/// They never run in Smoke (the Smoke plan skips this class, and every test skips without
/// `PLAIN_PROOFS=1`). XCUITest's taps are real touch events for WebKit, so the play tap here is
/// the one a person makes; the verdicts are the app's own (`verdict.auto`): WebKit's playback
/// state and the host page's messages, never a script in the embed. Each link's screenshot is
/// attached for what only a look can tell (a wall drawn inside the frame).
///
/// Every launch passes the run's id (`-PlainProofsRun`, from `PLAIN_PROOFS_RUN`): results go to a
/// folder of that run's own that `-PlainResetStore` between tests never empties.
/// `PLAIN_PROOF_CAPTURE=1` slows the zoom cases down and prints wall-clock marks for 30 fps strips.
@MainActor
final class PlainProofUITests: XCTestCase {
    private var environment: [String: String] { ProcessInfo.processInfo.environment }
    private var capturing: Bool { environment["PLAIN_PROOF_CAPTURE"] == "1" }
    private var runID: String { environment["PLAIN_PROOFS_RUN"] ?? "manual" }

    override func setUp() async throws {
        try XCTSkipUnless(environment["PLAIN_PROOFS"] == "1", "proofs run on request only")
        continueAfterFailure = false
    }

    private func launch(_ proof: String, reset: Bool, case name: String) -> XCUIApplication {
        let app = XCUIApplication.isolated()
        app.launchArguments += [
            IsolatedApplication.testStoreArgument, "-PlainIntroSeen", "YES", "-PlainProofs", proof,
            "-PlainProofsRun", runID, "-PlainProofCase", name,
        ]
        if let note = environment["PLAIN_PROOFS_NOTE"], !note.isEmpty { app.launchArguments += ["-PlainProofsNote", note] }
        if reset { app.launchArguments.append("-PlainResetStore") }
        app.launch()
        return app
    }

    private func mark(_ name: String) {
        print("PROOFMARK \(name) \(Date().timeIntervalSince1970)")
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// Polls `condition` every 0.25 s until it holds or `timeout` passes.
    @discardableResult
    private func wait(_ timeout: TimeInterval, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            pause(0.25)
        }
        return condition()
    }

    /// `key=value;…` from an element's accessibility value (the proofs' machine-readable state).
    private func state(_ element: XCUIElement) -> [String: String] {
        guard element.exists, let value = element.value as? String else { return [:] }
        var fields: [String: String] = [:]
        for pair in value.split(separator: ";") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            if parts.count == 2 { fields[String(parts[0])] = String(parts[1]) }
        }
        return fields
    }

    // MARK: Embeds

    /// Each corpus link: wait for it to load, tap play once on a video (a real touch), give it
    /// time to play, screenshot, take the screen's own verdict, next.
    func testEmbeds() throws {
        // About 38 links at up to 40 s each when the network is slow.
        executionTimeAllowance = 2700
        let app = launch("embeds", reset: true, case: "embeds")
        let metrics = app.staticTexts["embedMetrics"]
        XCTAssertTrue(metrics.waitForExistence(timeout: 20))
        let limit = Int(environment["PLAIN_PROOF_EMBEDS"] ?? "")
        var walked = 0
        while true {
            let index = Int(state(metrics)["index"] ?? "") ?? -1
            let count = Int(state(metrics)["count"] ?? "") ?? 0
            XCTAssertGreaterThanOrEqual(index, 0, "the embed screen reports its link")
            // Loaded (or failed), up to 20 s; nothing at all is the screen's own fallback.
            wait(20) { state(metrics)["loaded"] == "1" }
            // Instagram's height comes after the frame's load; a post it will not show never sends
            // it, and the screen calls that a fallback 3 s after the load.
            pause(3.5)
            if state(metrics)["video"] == "1" {
                let web = app.webViews.firstMatch
                if web.exists {
                    tapPlay(in: web)
                    if !wait(10, until: { state(metrics)["playing"] == "1" }) {
                        // A first tap that only showed the player's controls: one more, as a person would.
                        tapPlay(in: web)
                        wait(8) { state(metrics)["playing"] == "1" }
                    }
                    // A moment of the playing frame in the screenshot.
                    pause(1.5)
                }
            } else {
                wait(4) { state(metrics)["measured"] == "1" }
            }
            print("EMBED \(index) \(metrics.value as? String ?? "-")")
            attach(app, "embed-\(index)")
            app.buttons["verdict.auto"].tap()
            walked += 1
            if index >= count - 1 || walked >= (limit ?? count) { break }
            XCTAssertTrue(wait(10) { (Int(state(metrics)["index"] ?? "") ?? -1) == index + 1 }, "the next link shows")
        }
        // The last verdict's write lands before the app goes.
        pause(1)
        if walked < (Int(state(metrics)["count"] ?? "") ?? 0) {
            throw XCTSkip("a partial walk (PLAIN_PROOF_EMBEDS): the summary marks it incomplete")
        }
    }

    /// Taps the player's own play button where WebKit exposes it (TikTok's sits low, off the
    /// middle), else the middle of the embed: where a person aims.
    private func tapPlay(in web: XCUIElement) {
        let play = web.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] 'play' OR label ==[c] 'video'")).firstMatch
        if play.exists, play.isHittable {
            play.tap()
        } else {
            web.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)).tap()
        }
    }

    // MARK: Card build

    func testCardBuild() throws {
        let app = launch("cards", reset: true, case: "cards")
        let run = app.buttons["cardRun"]
        XCTAssertTrue(run.waitForExistence(timeout: 20))
        run.tap()
        let done = app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Facebook'")).firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 300), "the card run finished")
        print("CARDS \(done.label)")
        attach(app, "cards")
        pause(1)
    }

    // MARK: Embeds and memory

    /// Ten tabs, two embeds played by a tap each for 60 s together, each killed and reloaded by a
    /// tap and played again, Stop. An app that ended under it (jetsam) is relaunched to the list,
    /// which writes `memory-abnormal-*.json`.
    func testMemory() throws {
        let app = launch("memory", reset: true, case: "memory")
        defer {
            if app.state != .runningForeground {
                let after = launch("hub", reset: false, case: "memory-after")
                pause(3)
                attach(after, "memory-after-abnormal-end")
            }
        }
        let status = app.staticTexts["memoryStatus"]
        XCTAssertTrue(status.waitForExistence(timeout: 20))
        app.buttons["memoryTabs"].tap()
        XCTAssertTrue(wait(90) { status.label.contains("10 tabs open") }, "ten tabs opened")
        app.buttons["memoryStart"].tap()
        // Both host pages and their frames load.
        pause(10)
        func embeds() -> [XCUIElement] {
            app.webViews.allElementsBoundByIndex.filter(\.exists).sorted { $0.frame.minY < $1.frame.minY }
        }
        func play(_ index: Int) {
            let views = embeds()
            guard views.indices.contains(index) else { return }
            views[index].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)).tap()
        }
        let key = ["playingA", "playingB"]
        for index in 0..<2 {
            play(index)
            if !wait(10, until: { state(status)[key[index]] == "1" }) {
                // One more tap: the first may have only shown the player's controls.
                play(index)
                wait(10) { state(status)[key[index]] == "1" }
            }
        }
        attach(app, "memory-both-playing")
        XCTAssertTrue(wait(150) { (Int(state(status)["both"] ?? "") ?? 0) >= 60 || app.state != .runningForeground },
                      "both embeds played together for 60 s")
        XCTAssertEqual(app.state, .runningForeground, "Plain still running with two embeds and ten tabs")
        for index in 0..<2 {
            app.buttons[index == 0 ? "memoryKillA" : "memoryKillB"].tap()
            let reload = app.buttons["memoryReload\(index)"]
            XCTAssertTrue(reload.waitForExistence(timeout: 15), "killed embed \(index) shows Tap to reload")
            attach(app, "memory-killed-\(index)")
            reload.tap()
            pause(10)
            play(index)
            if !wait(15, until: { (Int(state(status)["replayed"] ?? "") ?? 0) > index }) {
                play(index)
                wait(15) { (Int(state(status)["replayed"] ?? "") ?? 0) > index }
            }
        }
        attach(app, "memory-recovered")
        app.buttons["memoryStop"].tap()
        XCTAssertTrue(wait(10) { status.label.hasPrefix("Stopped") }, "the run stopped")
        pause(2)
        XCTAssertEqual(app.state, .runningForeground, "Plain still running after Stop")
    }

    // MARK: Card to tab

    private func firstCard(_ app: XCUIApplication) -> XCUIElement {
        let cards = app.descendants(matching: .any).matching(identifier: "proofCard")
        for index in 0..<cards.count {
            let card = cards.element(boundBy: index)
            if card.isHittable { return card }
        }
        return cards.firstMatch
    }

    private func conversation(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["proofConversation"]
    }

    private func openConversation(_ name: String) -> XCUIApplication {
        let app = launch("zoom", reset: true, case: name)
        XCTAssertTrue(conversation(app).waitForExistence(timeout: 20))
        pause(capturing ? 1.5 : 0.5)
        return app
    }

    /// Opens the first card on screen into its tab.
    private func openCard(_ app: XCUIApplication, _ name: String) {
        mark("open-\(name)")
        firstCard(app).tap()
        XCTAssertTrue(app.buttons["back"].waitForExistence(timeout: 10), "the post tab shows")
        pause(capturing ? 2.5 : 1.5)
    }

    private func backToCard(_ app: XCUIApplication, _ name: String) {
        mark("back-\(name)")
        app.buttons["back"].tap()
        XCTAssertTrue(conversation(app).waitForExistence(timeout: 5), "back in the conversation")
        pause(capturing ? 1.5 : 0.8)
        attach(app, "zoom-\(name)")
    }

    /// Back button; the edge swipe let go short (the page stays); the full edge swipe.
    func testZoomBack() throws {
        let app = openConversation("back")
        openCard(app, "button")
        backToCard(app, "button")

        openCard(app, "swipe-short")
        mark("swipe-short")
        app.windowPoint(CGVector(dx: 0.005, dy: 0.5)).press(
            forDuration: 0.05, thenDragTo: app.windowPoint(CGVector(dx: 0.2, dy: 0.5)),
            withVelocity: XCUIGestureVelocity(150), thenHoldForDuration: 0.3
        )
        pause(1.5)
        XCTAssertTrue(app.buttons["back"].exists, "a short swipe leaves the page where it was")
        XCTAssertFalse(conversation(app).exists && conversation(app).isHittable, "the conversation stays under the page")
        mark("swipe")
        app.windowPoint(CGVector(dx: 0.005, dy: 0.5)).press(
            forDuration: 0.05, thenDragTo: app.windowPoint(CGVector(dx: 0.75, dy: 0.5)),
            withVelocity: XCUIGestureVelocity(capturing ? 500 : 900), thenHoldForDuration: 0
        )
        XCTAssertTrue(conversation(app).waitForExistence(timeout: 5), "the swipe goes back into the card")
        pause(0.8)
        attach(app, "zoom-swipe")
    }

    /// A recycled cell: open, Back, scroll far up and down, open another card, Back.
    func testZoomRecycled() throws {
        let app = openConversation("recycled")
        openCard(app, "recycled-1")
        backToCard(app, "recycled-1")
        let list = conversation(app)
        for _ in 0..<4 { list.swipeDown(velocity: .fast) }
        pause(0.5)
        for _ in 0..<4 { list.swipeUp(velocity: .fast) }
        pause(1)
        openCard(app, "recycled-2")
        backToCard(app, "recycled-2")
    }

    /// Another tab in between: open a card, pick another tab in the switcher, come back to the
    /// post tab, Back: it zooms into its card.
    func testZoomTabSwitch() throws {
        let app = openConversation("tabswitch")
        openCard(app, "tabswitch")
        let cards = app.descendants(matching: .any).matching(identifier: "tabCard")
        func openSwitcher() {
            let tabs = app.buttons["tabs"]
            XCTAssertTrue(tabs.waitForExistence(timeout: 5))
            for _ in 0..<2 {
                tabs.tap()
                if app.scrollViews["tabGallery"].waitForExistence(timeout: 3) { break }
            }
            XCTAssertTrue(app.scrollViews["tabGallery"].exists, "the switcher opened")
            pause(0.5)
        }
        openSwitcher()
        let all = cards.allElementsBoundByIndex
        guard let post = all.first(where: \.isSelected), let other = all.first(where: { !$0.isSelected }) else {
            return XCTFail("the switcher shows the post tab and another tab (\(all.count) cards)")
        }
        let postLabel = post.label
        other.tap()
        XCTAssertTrue(app.scrollViews["tabGallery"].waitForNonExistence(timeout: 5))
        pause(1)
        openSwitcher()
        let back = cards.matching(NSPredicate(format: "label == %@", postLabel)).firstMatch
        XCTAssertTrue(back.exists, "the post tab is in the switcher")
        back.tap()
        XCTAssertTrue(app.scrollViews["tabGallery"].waitForNonExistence(timeout: 5))
        pause(1.5)
        backToCard(app, "tabswitch")
    }

    /// After a relaunch, the restored post tab still goes back into its card.
    func testZoomRelaunch() throws {
        let app = openConversation("relaunch")
        openCard(app, "relaunch")
        app.terminate()
        let relaunched = launch("hub", reset: false, case: "relaunch")
        let close = relaunched.buttons["proofHubClose"].firstMatch
        if close.waitForExistence(timeout: 10) { close.tap() }
        XCTAssertTrue(relaunched.buttons["back"].waitForExistence(timeout: 15), "the post tab is restored")
        pause(capturing ? 2 : 1.5)
        backToCard(relaunched, "relaunch")
    }

    /// The card deleted while its tab is open: Back fades the page. The conversation opens at its
    /// newest message on each launch, so the same card is first both times.
    func testZoomDeleted() throws {
        let app = openConversation("deleted")
        openCard(app, "deleted")
        app.terminate()
        let second = launch("zoom", reset: false, case: "deleted")
        XCTAssertTrue(conversation(second).waitForExistence(timeout: 20))
        pause(1)
        firstCard(second).press(forDuration: 1.2)
        let delete = second.buttons["proofDeleteMessage"]
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        delete.tap()
        pause(1)
        second.buttons["proofConversationClose"].tap()
        XCTAssertTrue(second.buttons["back"].waitForExistence(timeout: 10))
        pause(capturing ? 2 : 1)
        backToCard(second, "deleted")
    }

    /// A tap on the moving page turns the zoom back into its card. XCUITest waits for the app's
    /// animations before each touch, so the second tap may only come after the zoom landed: then
    /// the case is skipped (the summary marks it not run), never passed or failed by chance.
    func testZoomInterrupt() throws {
        let app = openConversation("interrupt")
        mark("open-interrupt")
        let card = firstCard(app)
        card.tap()
        app.windowPoint(CGVector(dx: 0.5, dy: 0.5)).tap()
        pause(2)
        if app.buttons["back"].exists, !(conversation(app).exists && conversation(app).isHittable) {
            throw XCTSkip("the zoom landed before the second touch came")
        }
        XCTAssertTrue(conversation(app).exists, "the zoom turned back into the card")
        attach(app, "zoom-interrupt")
    }
}
