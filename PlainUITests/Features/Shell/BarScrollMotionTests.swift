import QuartzCore
import XCTest

/// The bottom bar follows the page's scroll frame by frame (a TestFlight tester, 2026-12-09: the
/// bar "stutters" as it turns into the small pill and back). The app notes the bar as drawn on
/// every display frame (`-PlainChromeProbe`, `ChromeProbe`); after each gesture the test reads
/// those frames and checks that:
/// - no UIKit animation runs on the bar's moving parts while the scroll drives them (one held the
///   pill's place for 0.15 s and then let it jump);
/// - what is drawn is what the collapse set, that frame or the one before;
/// - no frame steps further than the motion allows: tracking, a step follows the finger's;
/// - while the finger collapses the bar, the pill's drawn width moves one way only;
/// - the host's text never changes in one frame while it shows (no pop: the small pill's host
///   crosses over from the resting one).
/// Each gesture's numbers (frames, the largest step of any edge of the pill per frame, the
/// host's pops) are attached as "bar summary". The page's layout viewport heights are noted.
/// Gestures: a slow drag down the page and back up, a held finger with the bar midway, a fast
/// flick that hides the bar, a drag up in the middle of the snap, a turn at the small pill (down
/// to it, then at once back up), a flick back up, and a one-step reveal (⌘L from a hidden bar).
@MainActor
final class BarScrollMotionTests: XCTestCase {
    private var server: TestServer!

    private typealias Sample = BarMotionCheck.Sample
    /// The frame rules.
    private let motion = BarMotionCheck()

    private var summaries: [String] = []

    func testBarFollowsTheScrollFrameByFrame() throws {
        continueAfterFailure = true
        server = try startTestServer()
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainChromeProbe"]
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
        app.submit(server.address("/long-viewport"))
        app.waitForPage("Long Viewport")
        let webView = app.webViews.firstMatch
        let viewport = webView.staticTexts.containing(NSPredicate(format: "label BEGINSWITH 'Viewport heights'")).firstMatch
        XCTAssertTrue(viewport.waitFor(timeout: 5))
        let viewportBefore = viewport.label
        let probe = app.descendants(matching: .any)["chrome.probe"]
        let state = app.descendants(matching: .any)["chrome.probe.state"]
        XCTAssertTrue(probe.waitFor(timeout: 5))
        waitForRest(state)
        let resting = samples(probe).last?.model ?? .zero
        let restingWidth = resting.width

        func point(_ y: CGFloat) -> XCUICoordinate { webView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: y)) }

        // Slowly down the page, held at the end: the bar collapses 1:1 with the finger.
        check("slow drag down", probe, state, reaches: 1) {
            point(0.7).press(forDuration: 0.05, thenDragTo: point(0.55), withVelocity: .slow, thenHoldForDuration: 0.4)
        }
        // Back up: the reverse, 1:1, all the way out.
        check("slow drag up", probe, state, returns: 0) {
            point(0.5).press(forDuration: 0.05, thenDragTo: point(0.62), withVelocity: .slow, thenHoldForDuration: 0.4)
        }
        // A held finger with the bar midway: it stays where the finger left it, then snaps on release.
        check("held midway", probe, state, holdsMidway: true) {
            point(0.6).press(forDuration: 0.05, thenDragTo: point(0.57), withVelocity: .slow, thenHoldForDuration: 1.0)
        }
        // A fast flick: the bar collapses, the coast hides it.
        check("fast flick down", probe, state, reaches: 1.9) { webView.swipeUp(velocity: .fast) }
        // A turn right after a flick, with no wait for rest: a drag up as soon as the test can
        // touch again (the page may still coast, the hide may still run; the summary says whether
        // the touch came while the bar moved). Every frame of both is checked.
        check("flick down, then drag up at once", probe, state, reaches: 1, returns: 0, notesInterruption: true) {
            webView.swipeUp(velocity: .fast)
            point(0.4).press(forDuration: 0.05, thenDragTo: point(0.6), withVelocity: .fast, thenHoldForDuration: 0.3)
        }
        // A turn mid-collapse: down into the widening (past a third) and held there (no coasting),
        // then back up, as a reader who went too far. Two touches: a test's touch takes one
        // straight drag. The same drag reaches about 0.5 on the Duo's outer screen.
        // Where the bar widens (capsules beside a narrower pill), the turn must reach well into
        // the widening; the Duo's outer screen, whose pill spans the row, has none to reach (its
        // pill rests at 77% of the window, beside the side bar; the iPhone 17's at 47%).
        let widens = restingWidth < app.windows.firstMatch.frame.width * 0.65
        check("turn mid-collapse", probe, state, reaches: widens ? 0.6 : 0.4, returns: 0) {
            point(0.7).press(forDuration: 0.02, thenDragTo: point(0.635), withVelocity: .slow, thenHoldForDuration: 0.3)
            point(0.5).press(forDuration: 0.02, thenDragTo: point(0.6), withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        check("fast flick down again", probe, state, reaches: 1.9) { webView.swipeUp(velocity: .fast) }
        check("fast flick up", probe, state, returns: 0) { webView.swipeDown(velocity: .fast) }
        // A one-step reveal: ⌘L brings a hidden bar back at once and opens the field (the key asked
        // for the field, not for the bar). The frames are checked up to the field's opening: the
        // glass at its resting width and the resting host from the first frame at rest.
        // Under load the probe can miss the reveal frame's tick: its first frame at rest is then
        // already the morph's, which says nothing about the resting model set for the reveal.
        // Whatever was recorded on any try is always judged (a failure seen once fails the test);
        // only missing evidence (a late morphing frame or a missing frame after) is retried, up to
        // four times, and four tries without the full evidence fail. A morph that starts before
        // the reveal is drawn shows the glass off its resting rect in the reveal's own frame, and
        // a frame that followed the one before it on time is always judged.
        let screen = app.windows.firstMatch.frame
        var judged = false
        for attempt in 1...4 where !judged {
            if attempt > 1 {
                // Room to hide the bar again: the tries before ran the page toward its end, where
                // the bar comes back by itself.
                webView.swipeDown(velocity: .fast)
                webView.swipeDown(velocity: .fast)
                waitForRest(state)
            }
            check(attempt == 1 ? "fast flick down for the reveal" : "fast flick down for reveal \(attempt)", probe, state, reaches: 1.9) {
                webView.swipeUp(velocity: .fast)
            }
            let start = CACurrentMediaTime()
            app.typeKey("l", modifierFlags: .command)
            XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
            let all = samples(probe)
            let reveal = all.filter { $0.time >= start }
            attach(reveal, named: attempt == 1 ? "one-step reveal" : "one-step reveal \(attempt)")
            defer {
                app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
                if !judged { waitForRest(state) }
            }
            guard let first = reveal.firstIndex(where: { $0.progress == 0 }) else {
                XCTFail("one-step reveal: the bar never came back to rest")
                judged = true
                continue
            }
            let after = reveal[first...].prefix(2)
            // The small pill's drawing is gone with the bar's return, whatever the field does next.
            XCTAssertTrue(after.allSatisfy { $0.wideHostAlpha == 0 }, "one-step reveal: the small pill's host left with the bar")
            let revealFrame = reveal[first]
            let before: Sample? = first > 0 ? reveal[first - 1] : all.last { $0.time < revealFrame.time }
            let gap = before.map { revealFrame.time - $0.time } ?? 0
            let tick = BarMotionCheck.tick(all)
            // Judge what was recorded on this try before deciding to retry: a failure seen once
            // fails the test, whatever later tries show; only missing evidence is retried. Drawn
            // as set, on screen, by the gesture's own rule (`BarMotionCheck.failingFrames`: a
            // place the bar set lately, the probe's set-events included, in the order set).
            func drawn(_ s: Sample) -> String {
                String(format: "drawn %.1f,%.1f %.1fx%.1f, set %.1f,%.1f %.1fx%.1f", s.drawn.minX, s.drawn.minY, s.drawn.width, s.drawn.height,
                       s.model.minX, s.model.minY, s.model.width, s.model.height)
            }
            // The frame before the reveal's (the hidden bar's), the reveal's, and the one after.
            let window = (before.map { [$0] } ?? []) + reveal[first...].prefix(2)
            let failing = motion.failingFrames(window, tick: tick)
            let revealIndex = before == nil ? 0 : 1
            XCTAssertFalse(failing.contains(revealIndex), "one-step reveal, the reveal's frame: \(drawn(revealFrame))")
            // The frame after draws as set too. Opening the field holds the main thread (80 to 293
            // ms in 8 runs of 8), so the frame after is late, and the search sheet's morph has moved
            // the glass by then: a morph place set in the hold is among the probe's set-events, so
            // it is read, not guessed. A glass still drawn hidden (below its resting place) or off
            // screen fails. What the screen shows inside that hold is not seen: the probe runs on
            // the main thread. So a glass kept hidden through the hold and shown just before the
            // next sample passes, and that is intended (the lead's ruling of 2026-12-11). The test
            // proves three things: the reveal's frame sets the glass at rest, it draws as set, and
            // the first frame after the hold draws the glass shown on screen (not hidden or off
            // screen). A time bound would flake (the hold reached 293 ms); the hold itself is a
            // perf item, not this test's.
            if first + 1 < reveal.count {
                let next = reveal[first + 1]
                let nextAsSet = !failing.contains(revealIndex + 1)
                // Hidden is below the resting glass, and the morph only lifts the glass toward the
                // field inside the window (`BarMotionCheck.shownAfterReveal`): a glass drawn lower
                // than its rest (by more than 1.5 pt) is still hidden, and one outside the window
                // is off screen.
                let shown = BarMotionCheck.shownAfterReveal(next.drawn, resting: resting, screen: screen)
                let stillHidden = next.drawn.minY > resting.minY + 1.5
                let offScreen = !shown && !stillHidden
                let reason = stillHidden ? " (still hidden)" : (offScreen ? " (off screen)" : "")
                XCTAssertTrue(nextAsSet && shown, "one-step reveal, the frame after: \(drawn(next))\(reason)")
            }
            // The glass back at its resting place and size in the frame the bar is back, before
            // the search sheet's morph scales the pill toward the field: every edge within a point
            // of the resting glass. The morph may begin in that same frame (its first scale is
            // still 1: under load, 3 runs of 5 sampled it so), so the frame is judged by the glass
            // it set, not by whether the morph has begun. When the reveal's frame came after a
            // missed tick and is already morphing, that resting-model evidence is missing: retry.
            if revealFrame.morphing && gap > 1.5 * tick {
                summaries.append(String(format: "one-step reveal, try %d: from %.2f to 0; the reveal's frame was not sampled (a tick %.0f ms late), tried again", attempt, before?.progress ?? -1, gap * 1000))
                if attempt == 4 { XCTFail("one-step reveal: the reveal's frame was not sampled in 4 tries") }
                continue
            }
            let m = revealFrame.model
            XCTAssertLessThanOrEqual(distance(m, resting), 1,
                                     String(format: "one-step reveal: the glass at rest (set %.1f,%.1f %.1fx%.1f, rests %.1f,%.1f %.1fx%.1f)",
                                            m.minX, m.minY, m.width, m.height, resting.minX, resting.minY, resting.width, resting.height))
            guard first + 1 < reveal.count else {
                summaries.append(String(format: "one-step reveal, try %d: no frame after the reveal's, tried again", attempt))
                if attempt == 4 { XCTFail("one-step reveal: no frame after the reveal's in 4 tries") }
                continue
            }
            judged = true
            // The glass as set in that frame (the probe's drawn rect is a frame behind, and the
            // next frames are the field opening).
            summaries.append(String(format: "one-step reveal, try %d: from %.2f to 0 in one frame; glass set %.1f,%.1f %.1fx%.1f in the first frame at rest (the morph %@)",
                                    attempt, before?.progress ?? -1, m.minX, m.minY, m.width, m.height, revealFrame.morphing ? "begun at scale 1" : "not begun"))
        }

        // "Viewport heights 730 to 778, resizes N", noted, not asserted: the page's inset changes at
        // rest and as a reveal starts (engine rule 4), and with it the layout viewport's height
        // (the hidden bar's: 48 pt more on the iPhone 17). Not this test's motion.
        let note = XCTAttachment(string: "before: \(viewportBefore)\nafter: \(viewport.label)")
        note.name = "viewport"
        note.lifetime = .keepAlways
        add(note)
        let summary = XCTAttachment(string: summaries.joined(separator: "\n"))
        summary.name = "bar summary"
        summary.lifetime = .keepAlways
        add(summary)
    }

    /// The bar held between its states, for the device matrix's sheets: expanded, a quarter, past
    /// the capsules' fade, most of the way, the pill, sinking. The app holds each place itself
    /// (`-PlainTopWalk at:<progress>`), since a finger cannot be held through a screenshot: one
    /// launch per place, so the shot never races the walk's timer.
    /// `PLAIN_CAPTURE=1` only:
    /// `scripts/matrix.sh --rows se,17,max,duo-outer,17-dark,17-ax3 -only-testing:PlainUITests/BarScrollMotionTests/testCaptureBarStates`.
    func testCaptureBarStates() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        server = try startTestServer()
        let places: [Double] = [0, 0.25, 0.6, 0.8, 1, 1.5]
        for place in places {
            let app = XCUIApplication.introSeen()
            app.launchArguments += [
                "-PlainChromeProbe", "-PlainOpen", "http://" + server.address("/long-viewport"),
                "-PlainTopWalk", "mid,at:\(place)", "-PlainTopWalkStep", "2",
            ]
            app.launch()
            app.waitForPage("Long Viewport", timeout: 20)
            let probe = app.descendants(matching: .any)["chrome.probe"]
            XCTAssertTrue(probe.waitFor(timeout: 5))
            // The walk starts 8 s after the launch and then holds its last place for good.
            let held = waitUntil(timeout: 30) {
                let frames = self.samples(probe)
                guard let last = frames.last, abs(last.progress - place) < 0.001 else { return false }
                let recent = frames.filter { $0.time >= last.time - 0.3 }
                return recent.count > 5 && recent.allSatisfy { self.distance($0.drawn, last.drawn) < 0.1 }
            }
            // A screen whose bar has no such place (the SE's bar never takes the small pill)
            // still gets its shot, of where the bar went: the sheet shows it, the test notes it.
            if !held {
                let reached = samples(probe).last?.progress ?? -1
                let note = XCTAttachment(string: "asked \(place), the bar rests at \(reached)")
                note.name = "bar place \(place)"
                note.lifetime = .keepAlways
                add(note)
            }
            // No dot in the name: the matrix names its files by the name up to the first one.
            attachEveryScreen(String(format: "bar-%03d", Int((place * 100).rounded())))
            app.terminate()
        }
    }

    /// Runs `gesture`, waits for the bar and the page to rest, and checks every frame drawn
    /// meanwhile. `reaches`: the collapse progress the gesture must get to, so its frames cover the
    /// motion they are meant to check (1 the small pill, past the widening; 2 hidden). `returns`:
    /// the progress it must come back to (0, the bar out).
    private func check(_ name: String, _ probe: XCUIElement, _ state: XCUIElement, reaches: Double? = nil, returns: Double? = nil,
                       notesInterruption: Bool = false, holdsMidway: Bool = false, gesture: () -> Void) {
        let start = CACurrentMediaTime()
        gesture()
        waitForRest(state)
        let frames = samples(probe).filter { $0.time >= start }
        XCTAssertGreaterThan(frames.count, 10, "\(name): too few frames noted")
        if let reaches {
            let furthest = frames.map(\.progress).max() ?? 0
            XCTAssertGreaterThanOrEqual(furthest, reaches, "\(name): the bar got to \(furthest), not \(reaches)")
        }
        if let returns {
            let end = frames.last?.progress ?? -1
            XCTAssertLessThanOrEqual(abs(end - returns), 0.001, "\(name): the bar rests at \(end), not \(returns)")
        }
        attach(frames, named: name)

        let judged = motion.judge(frames)
        let steps = judged.steps
        let span = (frames.last?.time ?? 0) - (frames.first?.time ?? 0)
        if holdsMidway {
            // The finger held still with the bar between expanded and the pill: the bar holds
            // still too, for most of the hold (no spring toward either end under the finger).
            // The hold: the longest run of touching frames whose page stays within half a point
            // of where the run began (a slow drag that creeps adds up and ends the run), found
            // without looking at the bar.
            var best: ArraySlice<Sample> = []
            var start = 0
            for i in frames.indices {
                if !frames[i].tracking || (i > start && abs(frames[i].offset - frames[start].offset) >= 0.5) {
                    start = frames[i].tracking ? i : i + 1
                    continue
                }
                if i + 1 - start > best.count { best = frames[start...i] }
            }
            let span = (best.last?.time ?? 0) - (best.first?.time ?? 0)
            XCTAssertGreaterThan(span, 0.5, "\(name): the finger never held still for half a second")
            // The drawn rect is a frame behind: its first two frames may still show the drag.
            best = best.dropFirst(2)
            XCTAssertTrue(best.allSatisfy { $0.progress > 0.02 && $0.progress < 0.98 }, "\(name): the hold was not midway")
            let ps = best.map(\.progress), ws = best.map(\.drawn.width), xs = best.map(\.drawn.minX), ys = best.map(\.drawn.minY)
            func range(_ v: [Double]) -> Double { (v.max() ?? 0) - (v.min() ?? 0) }
            XCTAssertLessThan(range(ps), 0.005, "\(name): the bar moved under a still finger (progress)")
            XCTAssertLessThan(max(range(ws.map { Double($0) }), range(xs.map { Double($0) }), range(ys.map { Double($0) })), 1,
                              "\(name): the bar moved under a still finger (drawn)")
        }
        if notesInterruption {
            // A touch that began while the bar or the page still moved.
            let interrupted = frames.indices.dropFirst(2).contains { i in
                frames[i].tracking && !frames[i - 1].tracking
                    && (frames[i - 1].progress != frames[i - 2].progress || frames[i - 1].offset != frames[i - 2].offset)
            }
            summaries.append("\(name): the second touch came \(interrupted ? "while the bar or the page moved" : "at rest")")
        }
        summaries.append(String(format: "%@: %d frames over %.2f s (%.0f Hz); largest edge step %.1f pt/frame (%.1f while tracking, finger up to %.1f pt/frame); host pops %d; drawn on a place set between two samples %d; steps allowed over a missed tick %d",
                                name, frames.count, span, span > 0 ? Double(frames.count - 1) / span : 0, judged.largest, judged.largestTracking,
                                judged.largestFinger, judged.pops, judged.unsampled, judged.lateSteps))
        XCTAssertTrue(steps.isEmpty, "\(name): \(steps.prefix(8).joined(separator: "; "))")
    }

    /// Every frame noted, attached for reading a failure.
    private func attach(_ frames: [Sample], named name: String) {
        let report = XCTAttachment(string: frames.map(BarMotionCheck.report).joined(separator: "\n"))
        report.name = "bar frames: \(name)"
        report.lifetime = .keepAlways
        add(report)
    }

    private func distance(_ a: CGRect, _ b: CGRect) -> CGFloat { BarMotionCheck.distance(a, b) }

    /// Waits (at most 8 s) until the bar, the page and the finger have been still for half a
    /// second by the app's clock (`chrome.probe.state`: a few numbers, not the whole record, so the
    /// wait never loads the app while it moves). A coasting page is not at rest.
    private func waitForRest(_ state: XCUIElement) {
        let rested = waitUntil(timeout: 8) {
            let parts = (state.value as? String ?? "").split(separator: ",").compactMap { Double($0) }
            return parts.count >= 2 && parts[1] >= 0.5
        }
        XCTAssertTrue(rested, "the bar did not come to rest")
    }

    /// The places the bar set since the last sample, as the probe writes them ("time x y w h",
    /// `|`-separated): the rects.
    private static func sets(_ field: String) -> [CGRect] {
        field.split(separator: "|").compactMap { set in
            let v = set.split(separator: " ").compactMap { Double($0) }
            return v.count == 5 ? CGRect(x: v[1], y: v[2], width: v[3], height: v[4]) : nil
        }
    }

    private func samples(_ probe: XCUIElement) -> [Sample] {
        let value = probe.value as? String ?? ""
        return value.split(separator: ";").compactMap { line in
            let parts = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 28 else { return nil }
            let n = parts.map { Double($0) ?? 0 }
            func rect(_ i: Int) -> CGRect { CGRect(x: n[i], y: n[i + 1], width: n[i + 2], height: n[i + 3]) }
            return Sample(
                time: n[0], offset: n[1], tracking: n[2] == 1, progress: n[3],
                drawn: rect(4), model: rect(8),
                barTop: n[12], barAlpha: n[13], animations: Int(n[14]), inset: n[15], keys: parts[16],
                host: rect(17), hostAlpha: n[21], wideHost: rect(22), wideHostAlpha: n[26],
                hostText: parts[27], wideHostText: parts.count > 28 ? parts[28] : "",
                morphing: parts.count > 29 && parts[29] == "1",
                sets: parts.count > 30 ? Self.sets(parts[30]) : []
            )
        }
    }
}
