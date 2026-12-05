import UIKit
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

    private func launch(_ proof: String, reset: Bool, case name: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.isolated()
        app.launchArguments += [
            IsolatedApplication.testStoreArgument, "-PlainIntroSeen", "YES", "-PlainProofs", proof,
            "-PlainProofsRun", runID, "-PlainProofCase", name,
        ] + extra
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

    /// The screen Plain is on. An open Duo has two, and `XCUIScreen.main` (what `app.screenshot()`
    /// reads) is the outer one, which is off: the simulator returns it black, and a real Duo refuses
    /// it ("Cannot screenshot inactive display"), so with two screens the shot is Plain's own window,
    /// which XCUITest takes from whichever screen shows it. Never screenshot every screen.
    private func screenshot(_ app: XCUIApplication) -> XCUIScreenshot {
        guard XCUIScreen.screens.count > 1 else { return XCUIScreen.main.screenshot() }
        return app.windows.firstMatch.screenshot()
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = screenshot(app)
        let window = app.windows.firstMatch.frame.size
        let image = shot.image
        let attachment: XCTAttachment
        // The open Duo's screen comes in its own upright shape while Plain shows on its side:
        // turned, so the picture reads as the screen does.
        // (The image may also say so only in its orientation, which a PNG does not keep.)
        let sideways = window.width > window.height && image.size.height > image.size.width
        if sideways || image.imageOrientation != .up {
            let size = sideways ? CGSize(width: image.size.height, height: image.size.width) : image.size
            let format = UIGraphicsImageRendererFormat()
            format.scale = image.scale
            let turned = UIGraphicsImageRenderer(size: size, format: format).image { context in
                guard sideways else { return image.draw(in: CGRect(origin: .zero, size: size)) }
                context.cgContext.translateBy(x: size.width / 2, y: size.height / 2)
                context.cgContext.rotate(by: .pi / 2)
                image.draw(in: CGRect(x: -image.size.width / 2, y: -image.size.height / 2, width: image.size.width, height: image.size.height))
            }
            attachment = XCTAttachment(image: turned)
        } else {
            attachment = XCTAttachment(screenshot: shot)
        }
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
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

    /// `x,y,w,h` in the window, from a proof screen's state (where its embed shows).
    private func rect(_ text: String?) -> CGRect? {
        let parts = (text ?? "").split(separator: ",").compactMap { Double($0) }
        guard parts.count == 4, parts[2] > 0, parts[3] > 0 else { return nil }
        return CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
    }

    /// A point of the window, in points from its top left corner.
    private func point(_ app: XCUIApplication, _ point: CGPoint) -> XCUICoordinate {
        app.windowPoint(.zero).withOffset(CGVector(dx: point.x, dy: point.y))
    }

    // MARK: Embeds

    /// Each corpus link: wait for it to load, tap play once on a video (a real touch), give it
    /// time to play, screenshot, take the screen's own verdict, next. `PLAIN_PROOF_EMBEDS_FROM`
    /// and `PLAIN_PROOF_EMBEDS` walk a part of the corpus (the summary marks it incomplete).
    func testEmbeds() throws {
        // About 38 links at up to 40 s each when the network is slow.
        executionTimeAllowance = 2700
        let from = Int(environment["PLAIN_PROOF_EMBEDS_FROM"] ?? "") ?? 0
        let app = launch("embeds", reset: true, case: "embeds", extra: from > 0 ? ["-PlainProofEmbedStart", "\(from)"] : [])
        let limit = Int(environment["PLAIN_PROOF_EMBEDS"] ?? "")
        let (walked, count) = walkEmbeds(app, limit: limit, shot: "embed")
        if walked < count {
            throw XCTSkip("a partial walk (PLAIN_PROOF_EMBEDS): the summary marks it incomplete")
        }
    }

    /// The four TikTok links twice, with the diagnostics probe: once with WebKit holding the media
    /// for a touch (`tap`: what the Duo's first runs had, where the videos ran without sound) and
    /// once without (`free`: what the embeds now use for TikTok). The summary's "TikTok variants"
    /// table says which plays with sound and what the player and the frame reported.
    func testTikTokVariants() throws {
        executionTimeAllowance = 900
        // The corpus' TikTok links (ProofCorpus.embeds: 30 Instagram, then 4 TikTok).
        let first = 30, links = 4
        for rule in ["tap", "free"] {
            let app = launch("embeds", reset: true, case: "tiktok-\(rule)", extra: [
                "-PlainProofEmbedStart", "\(first)", "-PlainProofTikTokMedia", rule, "-PlainProofEmbedDiagnostics",
            ])
            let (walked, _) = walkEmbeds(app, limit: links, shot: "tiktok-\(rule)")
            XCTAssertEqual(walked, links, "the TikTok links walked with media rule \(rule)")
            app.terminate()
        }
    }

    /// Walks the embed screen from where it opened, up to `limit` links: for each, wait for it to
    /// load, tap play once on a video, give it time, screenshot (`<shot>-<index>`), take the
    /// screen's verdict. Returns how many it walked and the corpus' size.
    private func walkEmbeds(_ app: XCUIApplication, limit: Int?, shot: String) -> (walked: Int, count: Int) {
        let metrics = app.staticTexts["embedMetrics"]
        XCTAssertTrue(metrics.waitForExistence(timeout: 20))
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
            if state(metrics)["video"] == "1", let stage = rect(state(metrics)["stage"]) {
                tapPlay(app, in: stage)
                // Playing with sound, or the player's own word that it plays (a video running
                // silent): a second tap on a running video would pause it.
                let started = { self.state(metrics)["playing"] == "1" || self.state(metrics)["player"] == "1" }
                if !wait(10, until: started) {
                    // A first tap that only showed the player's controls: one more, as a person would.
                    tapPlay(app, in: stage)
                    wait(8, until: started)
                }
                // The sound may follow the player's word by a moment.
                if state(metrics)["playing"] != "1" { wait(3) { state(metrics)["playing"] == "1" } }
                // A moment of the playing frame in the screenshot.
                pause(1.5)
            } else {
                wait(4) { state(metrics)["measured"] == "1" }
            }
            print("EMBED \(index) \(metrics.value as? String ?? "-")")
            attach(app, "\(shot)-\(index)")
            app.buttons["verdict.auto"].tap()
            walked += 1
            if index >= count - 1 || walked >= (limit ?? count) { break }
            XCTAssertTrue(wait(10) { (Int(state(metrics)["index"] ?? "") ?? -1) == index + 1 }, "the next link shows")
        }
        // The last verdict's write lands before the app goes.
        pause(1)
        return (walked, Int(state(metrics)["count"] ?? "") ?? 0)
    }

    // MARK: Own pages

    /// Each YouTube link's own mobile page in a normal tab (then TikTok's, as candidates): wait
    /// for the page, tap its player once unless it already plays with sound, give it time,
    /// screenshot (`ownpage-<index>`), take the screen's verdict. The screenshot is what tells an
    /// app prompt or a wall drawn in the page.
    func testOwnPages() throws {
        executionTimeAllowance = 900
        let app = launch("ownpages", reset: true, case: "ownpages")
        let metrics = app.staticTexts["ownPageMetrics"]
        XCTAssertTrue(metrics.waitForExistence(timeout: 30))
        while true {
            let index = Int(state(metrics)["index"] ?? "") ?? -1
            let count = Int(state(metrics)["count"] ?? "") ?? 0
            XCTAssertGreaterThanOrEqual(index, 0, "the own-page panel reports its link")
            wait(25) { state(metrics)["loaded"] == "1" }
            // The page's player comes up after its load.
            pause(3)
            if state(metrics)["playing"] != "1", let stage = rect(state(metrics)["stage"]) {
                // A mobile watch page has its header, then the player across the page's width.
                let player = min(stage.width * 9 / 16, stage.height - 56)
                let aim = (48 + player / 2) / stage.height
                tapPlay(app, in: stage, aim: aim)
                if !wait(10, until: { state(metrics)["playing"] == "1" }) {
                    // A first tap that only showed the controls, or closed a prompt.
                    tapPlay(app, in: stage, aim: aim)
                    wait(8) { state(metrics)["playing"] == "1" }
                }
            }
            pause(1.5)
            print("OWNPAGE \(index) \(metrics.value as? String ?? "-")")
            attach(app, "ownpage-\(index)")
            app.buttons["ownVerdict.auto"].tap()
            if index >= count - 1 { break }
            XCTAssertTrue(wait(10) { (Int(state(metrics)["index"] ?? "") ?? -1) == index + 1 }, "the next page shows")
        }
        pause(1)
    }

    /// The player's own play button where WebKit exposes it (TikTok's sits low, off the middle).
    private func playButton(_ app: XCUIApplication) -> XCUIElement {
        app.webViews.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] 'play' OR label ==[c] 'video'")).firstMatch
    }

    /// One tap where a person aims, always inside `stage` (the part of the embed that shows): on
    /// the player's play button, scrolled into view first when it is under the stage's edge (a
    /// tall post on a short screen), else `aim` of the way down what shows (a little above the
    /// middle for an embed). A tap at the
    /// button's own middle would land outside the embed there: on the screen's other controls.
    private func tapPlay(_ app: XCUIApplication, in stage: CGRect, aim: CGFloat = 0.45) {
        let inside = stage.insetBy(dx: 12, dy: 12)
        var target = CGPoint(x: stage.midX, y: stage.minY + stage.height * aim)
        let play = playButton(app)
        // The button's frame is in the screen; the stage and the taps are in the window.
        let origin = app.windows.firstMatch.frame.origin
        func frame() -> CGRect { play.frame.offsetBy(dx: -origin.x, dy: -origin.y) }
        if play.exists {
            for _ in 0..<4 {
                let middle = CGPoint(x: frame().midX, y: frame().midY)
                if inside.contains(middle) { break }
                // Up or down by what is missing, at most most of the stage per drag, slowly (no fling).
                let reach = stage.height - 80
                let move = max(-reach, min(reach, middle.y - stage.midY))
                guard abs(move) > 4 else { break }
                let start = CGPoint(x: stage.minX + 24, y: stage.midY + move / 2)
                point(app, start).press(
                    forDuration: 0.05, thenDragTo: point(app, CGPoint(x: start.x, y: start.y - move)),
                    withVelocity: XCUIGestureVelocity(300), thenHoldForDuration: 0.3
                )
                pause(0.4)
            }
            let shown = frame().intersection(inside)
            if !shown.isNull, shown.width >= 16, shown.height >= 16 {
                target = CGPoint(x: shown.midX, y: shown.midY)
            }
        }
        print("PLAYTAP button=\(play.exists ? "\(frame())" : "-") stage=\(stage) at=\(target)")
        point(app, target).tap()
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
        // Both host pages and their frames load, and the screen reports where each embed shows.
        pause(10)
        XCTAssertTrue(wait(30) { rect(state(status)["stageB"]) != nil }, "the memory screen reports its embeds")
        // Each embed's own stage (the web views in the tree are several per embed, and the tabs').
        func play(_ index: Int) {
            guard let stage = rect(state(status)[index == 0 ? "stageA" : "stageB"]) else { return }
            point(app, CGPoint(x: stage.midX, y: stage.minY + stage.height * 0.45)).tap()
        }
        // One after the other, as a person would. WebKit lets one page at a time make sound: the
        // second embed's start pauses the first, so the run holds two live embeds with one playing.
        // The reel first (under a minute long), then the long video, which plays on past 60 s.
        let key = ["playingA", "playingB"]
        for index in [1, 0] {
            play(index)
            if !wait(10, until: { state(status)[key[index]] == "1" }) {
                // One more tap: the first may have only shown the player's controls.
                play(index)
                wait(10) { state(status)[key[index]] == "1" }
            }
            XCTAssertEqual(state(status)[key[index]], "1", "embed \(index) plays after a tap")
            // A few seconds of it on its own before the next starts.
            pause(4)
        }
        attach(app, "memory-both-live")
        XCTAssertTrue(wait(150) { (Int(state(status)["live"] ?? "") ?? 0) >= 60 || app.state != .runningForeground },
                      "two live embeds, one playing, for 60 s")
        attach(app, "memory-after-60")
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

    /// The first card a finger can reach: its middle clear of the conversation's header and of
    /// the screen's bottom edge (on a short screen the first card on screen lies half under the
    /// header, and a tap at its middle would land on the header).
    private func firstCard(_ app: XCUIApplication) -> XCUIElement {
        let cards = app.descendants(matching: .any).matching(identifier: "proofCard")
        let top = app.buttons["proofConversationClose"].frame.maxY + 16
        let bottom = app.windows.firstMatch.frame.maxY - 24
        for index in 0..<cards.count {
            let card = cards.element(boundBy: index)
            if card.isHittable, card.frame.midY > top, card.frame.midY < bottom { return card }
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
        // The page is the screen: the conversation has gone and Back is live. (Back alone proves
        // nothing: with a top bar it is in the tree, dimmed, under the conversation too.)
        let back = app.buttons["back"]
        XCTAssertTrue(wait(10) { back.exists && back.isEnabled && !conversation(app).exists }, "the post tab shows")
        pause(capturing ? 2.5 : 1.5)
    }

    private func backToCard(_ app: XCUIApplication, _ name: String) {
        mark("back-\(name)")
        app.buttons["back"].tap()
        XCTAssertTrue(wait(5) { conversation(app).exists && conversation(app).isHittable }, "back in the conversation")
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
        XCTAssertTrue(wait(5) { conversation(app).exists && conversation(app).isHittable }, "the swipe goes back into the card")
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
        XCTAssertTrue(wait(15) { relaunched.buttons["back"].exists && relaunched.buttons["back"].isEnabled }, "the post tab is restored")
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
        XCTAssertTrue(wait(10) { second.buttons["back"].exists && second.buttons["back"].isEnabled && !conversation(second).exists },
                      "the post tab is back under the closed conversation")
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
        if !conversation(app).exists {
            throw XCTSkip("the zoom landed before the second touch came")
        }
        XCTAssertTrue(conversation(app).isHittable, "the zoom turned back into the card")
        attach(app, "zoom-interrupt")
    }
}
