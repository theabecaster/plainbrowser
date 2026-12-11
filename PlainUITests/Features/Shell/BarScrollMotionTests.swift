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

    private struct Sample {
        let time: Double, offset: Double, tracking: Bool, progress: Double
        let drawn: CGRect, model: CGRect
        let barTop: Double, barAlpha: Double, animations: Int, inset: Double, keys: String
        let host: CGRect, hostAlpha: Double, wideHost: CGRect, wideHostAlpha: Double
        let hostText: String, wideHostText: String
        /// The search sheet's morph scales the pill in this frame (the field opening or closing).
        let morphing: Bool
    }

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
        learn(samples(probe))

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
        check("fast flick down for the reveal", probe, state, reaches: 1.9) { webView.swipeUp(velocity: .fast) }
        let start = CACurrentMediaTime()
        app.typeKey("l", modifierFlags: .command)
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
        let all = samples(probe)
        let reveal = all.filter { $0.time >= start }
        attach(reveal, named: "one-step reveal")
        if let first = reveal.firstIndex(where: { $0.progress == 0 }) {
            let after = reveal[first...].prefix(2)
            // The small pill's drawing is gone with the bar's return, whatever the field does next.
            XCTAssertTrue(after.allSatisfy { $0.wideHostAlpha == 0 }, "one-step reveal: the small pill's host left with the bar")
            // The glass back at its resting place and size in the frame the bar is back, before
            // the search sheet's morph scales the pill toward the field: every edge within a point
            // of the resting glass. The morph may begin in that same frame (its first scale is
            // still 1: under load, 3 runs of 5 sampled it so), so the frame is judged by the glass
            // it set, not by whether the morph has begun. Under load the probe can miss that
            // frame's tick: its first frame at rest is then already the morph's, which says
            // nothing about the reveal. That is allowed only after a missed tick, never in a frame
            // that followed the one before it on time (a morph that starts before the reveal is
            // drawn shows the glass off its resting rect in the reveal's own frame).
            let revealFrame = reveal[first]
            let before: Sample? = first > 0 ? reveal[first - 1] : all.last { $0.time < revealFrame.time }
            let gap = before.map { revealFrame.time - $0.time } ?? 0
            let tick = Self.tick(all)
            if revealFrame.morphing && gap > 1.5 * tick {
                summaries.append(String(format: "one-step reveal: from %.2f to 0; the reveal's frame was not sampled (a tick %.0f ms late), its first frame at rest is the morph's", before?.progress ?? -1, gap * 1000))
            } else {
                let m = revealFrame.model
                XCTAssertLessThanOrEqual(distance(m, resting), 1,
                                         String(format: "one-step reveal: the glass at rest (set %.1f,%.1f %.1fx%.1f, rests %.1f,%.1f %.1fx%.1f)",
                                                m.minX, m.minY, m.width, m.height, resting.minX, resting.minY, resting.width, resting.height))
                // The glass as set in that frame (the probe's drawn rect is a frame behind, and the
                // next frames are the field opening).
                summaries.append(String(format: "one-step reveal: from %.2f to 0 in one frame; glass set %.1f,%.1f %.1fx%.1f in the first frame at rest (the morph %@)",
                                        before?.progress ?? -1, m.minX, m.minY, m.width, m.height, revealFrame.morphing ? "begun at scale 1" : "not begun"))
            }
        } else {
            XCTFail("one-step reveal: the bar never came back to rest")
        }
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])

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

    /// The check itself on stalls a loaded test Mac recorded (`BarScrollMotionStalls`): models the
    /// bar set and the probe never sampled, drawn in a late sample or the frame after it, and a
    /// step over a long stall, each passed by its allowance and by nothing else (the check's two
    /// mutations still fail on these frames). No app: the frames are read as the attachments
    /// wrote them, through the same rules `check` applies.
    func testTheCheckReadsRecordedStalls() throws {
        var relaxed = 0, lateSteps = 0
        for run in BarScrollMotionStalls.runs {
            setModels = []
            for gesture in run.gestures {
                let lines = gesture.frames.split(separator: "\n")
                let frames = lines.compactMap { Self.sample(fromReport: String($0)) }
                XCTAssertEqual(frames.count, lines.count, "\(run.name) \(gesture.name): a line not read")
                learn(frames)
                let judged = judge(frames)
                XCTAssertTrue(judged.steps.isEmpty, "\(run.name) \(gesture.name): \(judged.steps.prefix(8).joined(separator: "; "))")
                relaxed += judged.relaxed
                lateSteps += judged.lateSteps
            }
        }
        // Try 1's frames 15 and 18 and try 2's frame 16 on the curve; try 1's frame 22 over its stall.
        XCTAssertGreaterThanOrEqual(relaxed, 3, "the recorded models drawn between two samples")
        XCTAssertGreaterThanOrEqual(lateSteps, 1, "the recorded step over a stall")
    }

    /// A frame as `attach` writes it, or nil.
    private static func sample(fromReport line: String) -> Sample? {
        guard let quote = line.firstIndex(of: "'") else { return nil }
        let words = line[..<quote].split(separator: " ").map(String.init)
        func after(_ key: String, _ count: Int = 1) -> [Double]? {
            guard let at = words.firstIndex(of: key), at + count < words.count else { return nil }
            let values = words[(at + 1)...(at + count)].compactMap { Double($0) }
            return values.count == count ? values : nil
        }
        let quoted = line[quote...].split(separator: "'", omittingEmptySubsequences: false).map(String.init)
        guard let time = Double(words.first ?? ""), let offset = after("off"), let tracking = after("trk"), let progress = after("p"),
              let drawn = after("drawn", 4), let model = after("model", 4), let anim = after("anim"), let inset = after("inset"),
              let host = after("host", 3), let wide = after("wide", 3),
              let barAt = words.firstIndex(of: "bar"), barAt + 1 < words.count, quoted.count >= 5 else { return nil }
        let bar = words[barAt + 1].split(separator: "/").compactMap { Double($0) }
        guard bar.count == 2, let animAt = words.firstIndex(of: "anim"), let insetAt = words.firstIndex(of: "inset") else { return nil }
        func rect(_ v: [Double]) -> CGRect { CGRect(x: v[0], y: v[1], width: v[2], height: v[3]) }
        // The host's place across only (as noted): its height is the glass's, for the pop check's ratios.
        return Sample(time: time, offset: offset[0], tracking: tracking[0] == 1, progress: progress[0], drawn: rect(drawn), model: rect(model),
                      barTop: bar[0], barAlpha: bar[1], animations: Int(anim[0]), inset: inset[0],
                      keys: words[(animAt + 2)..<insetAt].joined(separator: " "),
                      host: CGRect(x: host[0], y: 0, width: host[1], height: drawn[3]), hostAlpha: host[2],
                      wideHost: CGRect(x: wide[0], y: 0, width: wide[1], height: drawn[3]), wideHostAlpha: wide[2],
                      hostText: quoted[1], wideHostText: quoted[3], morphing: quoted[4].contains("morph 1"))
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
        learn(frames)

        let judged = judge(frames)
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
        summaries.append(String(format: "%@: %d frames over %.2f s (%.0f Hz); largest edge step %.1f pt/frame (%.1f while tracking, finger up to %.1f pt/frame); host pops %d; drawn on the bar's curve between two samples around a missed tick %d; steps allowed over a missed tick %d",
                                name, frames.count, span, span > 0 ? Double(frames.count - 1) / span : 0, judged.largest, judged.largestTracking,
                                judged.largestFinger, judged.pops, judged.relaxed, judged.lateSteps))
        XCTAssertTrue(steps.isEmpty, "\(name): \(steps.prefix(8).joined(separator: "; "))")
    }

    /// What a gesture's frames show, judged frame by frame (`check`, and the recorded stalls'
    /// replay): the frames that fail, and the gesture's numbers.
    private struct Judgement {
        var steps: [String] = []
        var relaxed = 0, lateSteps = 0, pops = 0
        var largest = 0.0, largestTracking = 0.0, largestFinger = 0.0
    }

    /// Every frame-by-frame rule over a gesture's frames, its own two mutations included; the
    /// bar's curve (`setModels`) must already hold them (`learn`).
    private func judge(_ frames: [Sample]) -> Judgement {
        // Drawn as set, every frame (`drawnAsSet`), and the check itself, twice: the same frames
        // with the bar drawn a frame later than the check allows fail it wherever the bar moved,
        // and the same frames with a missed tick made and the bar drawn 2 pt off its curve in it
        // fail it there, so neither a bar that lags nor one drawn off its own path is passed by
        // the allowance after a missed tick.
        let tick = Self.tick(frames)
        let (drawnSteps, relaxed, _) = drawnAsSet(frames)
        var steps = drawnSteps
        if Self.moves(frames) {
            let (laggedSteps, _, _) = drawnAsSet(Self.laggingAFrame(frames))
            if laggedSteps.isEmpty { steps.append("the check passed the bar drawn a frame late") }
        }
        let (offCurve, mutated) = Self.offCurveInAGap(frames, tick: tick)
        if !mutated.isEmpty {
            let (_, _, failing) = drawnAsSet(offCurve)
            let passed = mutated.filter { !failing.contains($0) }
            if !passed.isEmpty { steps.append("the check passed the bar drawn 2 pt off its curve after a missed tick (frames \(passed))") }
        }
        var largest = 0.0, largestTracking = 0.0, largestFinger = 0.0
        var pops = 0, lateSteps = 0
        for (index, s) in frames.enumerated() {
            if s.animations > 0 { steps.append("frame \(index): animation on the bar (\(s.keys))") }
            guard index > 0 else { continue }
            let last = frames[index - 1]
            let step = distance(s.drawn, last.drawn)
            largest = max(largest, step)
            // A frame's step: under the finger at most the finger's step times the bar's fastest
            // edge's travel per point of scroll, and 2 pt. The small pill's widening is the
            // fastest: about 2.9 pt a point at its peak on the iPhone 17 (90 pt over two thirds of
            // the 56 pt collapse, eased); 3.5 leaves room for the pill's drop and the rounding.
            // What is drawn is set a frame earlier (the probe notes the frame being set and the
            // one on screen): a step may carry the finger's or the progress's last step too.
            let before = index > 1 ? frames[index - 2] : last
            let finger = max(abs(s.offset - last.offset), abs(last.offset - before.offset))
            let moved = max(abs(s.progress - last.progress), abs(last.progress - before.progress))
            // A reveal from the hidden bar springs while the finger is still down: the progress
            // then moves faster than the finger can move it (1 per `chromeCollapseDistance`).
            let underFinger = s.tracking && last.tracking && moved <= finger / 56 + 0.01
            if underFinger {
                largestTracking = max(largestTracking, step)
                largestFinger = max(largestFinger, finger)
            }
            // In a spring (snap, hide, reveal) the bar is placed from the progress alone: at most
            // its fastest edge's travel per unit of progress (the widening's right edge, under
            // 220 pt) times the progress's step. A freeze and a jump fail "drawn as set" above.
            var allowed = underFinger ? finger * 3.5 + 2 : moved * 220 + 2
            // After a missed tick the drawn step covers every tick since the frame before last
            // (the drawn rect is a frame behind, and a commit held up by the stall can carry a
            // model the probe never sampled): the same rule over that span, its finger's or its
            // progress's travel across the span and the 2 pt once per tick elapsed, counted from
            // the samples' times. A frame on time keeps the rule above.
            if index > 1, s.time - last.time > 1.5 * tick || last.time - before.time > 1.5 * tick {
                let ticks = max(1, (s.time - before.time) / tick - 1)
                let fingerSpan = max(finger, abs(s.offset - before.offset))
                let movedSpan = max(moved, abs(s.progress - before.progress))
                let spanUnderFinger = s.tracking && last.tracking && movedSpan <= fingerSpan / 56 + 0.01
                let spanAllowed = spanUnderFinger ? fingerSpan * 3.5 + 2 * ticks : movedSpan * 220 + 2 * ticks
                if step > allowed, step <= spanAllowed { lateSteps += 1 }
                allowed = max(allowed, spanAllowed)
            }
            if step > allowed {
                steps.append(String(format: "frame %d: stepped %.1f pt (finger %.1f, allowed %.1f)", index, step, finger, allowed))
            }
            // The host's text: never another text in one frame while it shows, never a jump of
            // its drawn width or place a frame (a refit at the small pill was one).
            func visible(_ alpha: Double) -> Bool { alpha > 0.05 }
            let textPop = (s.hostText != last.hostText && visible(s.hostAlpha) && visible(last.hostAlpha))
                || (s.wideHostText != last.wideHostText && visible(s.wideHostAlpha) && visible(last.wideHostAlpha))
            let glassStep = abs(s.drawn.width - last.drawn.width) + abs(s.drawn.midX - last.drawn.midX)
            // The pill's scale (0.75 at the small pill) shrinks the host with it: compared at the
            // drawn pill's height, its width and its end from the pill's centre.
            let hostStep: Double = {
                guard s.drawn.height > 0, last.drawn.height > 0 else { return 0 }
                let h = s.drawn.height, lh = last.drawn.height
                return (abs(s.host.width / h - last.host.width / lh)
                    + abs((s.host.maxX - s.drawn.midX) / h - (last.host.maxX - last.drawn.midX) / lh)) * h
            }()
            let sizePop = visible(s.hostAlpha) && visible(last.hostAlpha) && s.wideHostAlpha == 0 && last.wideHostAlpha == 0
                && hostStep > max(3, glassStep * 1.5 + 2) && abs(s.progress - last.progress) < 0.2
            if textPop || sizePop {
                pops += 1
                steps.append(String(format: "frame %d: the host popped ('%@' %.1f wide to '%@' %.1f wide)", index,
                                    last.hostText, last.host.width, s.hostText, s.host.width))
            }
        }
        // While the finger moves down the page and the bar is between expanded and the pill, the
        // drawn width goes one way (it never narrows to widen again).
        var direction = 0.0
        for index in frames.indices.dropFirst() {
            let s = frames[index], last = frames[index - 1]
            guard s.tracking, last.tracking, s.offset > last.offset, s.progress > last.progress, s.progress <= 1 else { continue }
            // Under a point is the drawn frame's pixel rounding while the pill holds its width.
            let change = s.drawn.width - last.drawn.width
            guard abs(change) > 1 else { continue }
            if direction == 0 { direction = change } else if direction * change < 0 {
                steps.append(String(format: "frame %d: the pill's width turned (%.1f to %.1f)", index, last.drawn.width, s.drawn.width))
            }
        }
        return Judgement(steps: steps, relaxed: relaxed, lateSteps: lateSteps, pops: pops,
                         largest: largest, largestTracking: largestTracking, largestFinger: largestFinger)
    }

    /// The glass as the bar set it, by collapse progress, from every gesture so far (never a drawn
    /// rect, and never a frame of the search sheet's morph): the collapse places the glass from
    /// the progress alone, so these models are the bar's own curve, sampled densely by the slow
    /// drags. Sorted by progress.
    private var setModels: [(progress: Double, rect: CGRect)] = []

    private func learn(_ frames: [Sample]) {
        setModels += frames.filter { !$0.morphing }.map { ($0.progress, $0.model) }
        setModels.sort { $0.progress < $1.progress }
    }

    /// Drawn as set: each frame's drawn glass is this frame's model or the last frame's (the model
    /// may move after the frame's sample, before its commit). Around a missed tick (a gap of more
    /// than one and a half ticks between two samples) a commit can carry a model the probe never
    /// sampled: touches held up by the stall arrive together, and more than one model is set
    /// between two samples. That commit shows in the late sample itself or in the frame after it
    /// (the drawn rect is a frame behind its model): in those two frames only, a drawn rect on the
    /// bar's own curve (`setModels`, the models it set) at a progress strictly between this
    /// frame's sample and the last one's, every edge within half a point, is a model the bar set.
    /// More than a tenth of the frames needing it fails: a bar that lags is never hidden as missed
    /// ticks. Returns the frames that fail (described, and their indices), and how many needed the
    /// allowance.
    private func drawnAsSet(_ frames: [Sample]) -> (steps: [String], relaxed: Int, failing: Set<Int>) {
        let tick = Self.tick(frames)
        var steps: [String] = [], relaxed = 0, failing: Set<Int> = []
        for (index, s) in frames.enumerated() {
            let previousModel = index > 0 ? frames[index - 1].model : s.model
            guard distance(s.drawn, s.model) > 1.5, distance(s.drawn, previousModel) > 1.5 else { continue }
            let late = index > 0 && s.time - frames[index - 1].time > 1.5 * tick
            let afterLate = index > 1 && frames[index - 1].time - frames[index - 2].time > 1.5 * tick
            if late || afterLate, onCurve(s.drawn, between: frames[index - 1], and: s) {
                relaxed += 1
                continue
            }
            failing.insert(index)
            steps.append(String(format: "frame %d: drawn %.1f,%.1f %.1fx%.1f, set %.1f,%.1f %.1fx%.1f", index,
                                s.drawn.minX, s.drawn.minY, s.drawn.width, s.drawn.height,
                                s.model.minX, s.model.minY, s.model.width, s.model.height))
        }
        if relaxed * 10 > frames.count {
            steps.append("\(relaxed) of \(frames.count) frames drawn between two samples around a missed tick: more than a tenth")
        }
        return (steps, relaxed, failing)
    }

    /// The probe's tick: the median time between two samples.
    private static func tick(_ frames: [Sample]) -> Double {
        let gaps = zip(frames.dropFirst(), frames).map { $0.time - $1.time }.filter { $0 > 0 }.sorted()
        return gaps.isEmpty ? 1.0 / 60 : gaps[gaps.count / 2]
    }

    /// Whether `r` is the bar's own glass at a progress strictly between samples `a` and `b`: on
    /// the curve through their models and every model the bar set at a progress between theirs
    /// (`setModels`), straight between two neighbouring models, every edge within half a point.
    private func onCurve(_ r: CGRect, between a: Sample, and b: Sample) -> Bool {
        let (low, high) = a.progress < b.progress ? (a, b) : (b, a)
        guard high.progress - low.progress > 0.0001 else { return false }
        let inside = setModels.filter { $0.progress > low.progress && $0.progress < high.progress }
        let points = [(progress: low.progress, rect: low.model)] + inside + [(progress: high.progress, rect: high.model)]
        for (p, q) in zip(points, points.dropFirst()) {
            guard let t = Self.along(r, from: p.rect, to: q.rect) else { continue }
            let progress = p.progress + t * (q.progress - p.progress)
            if progress > low.progress, progress < high.progress { return true }
        }
        return false
    }

    /// Where `r` lies on the straight line from `a` to `b` (0 at `a`, 1 at `b`), every edge within
    /// half a point, or nil. Two models less than half a point apart: their middle, if `r` is
    /// within half a point of it.
    private static func along(_ r: CGRect, from a: CGRect, to b: CGRect) -> Double? {
        let ea = [a.minX, a.minY, a.maxX, a.maxY], eb = [b.minX, b.minY, b.maxX, b.maxY], er = [r.minX, r.minY, r.maxX, r.maxY]
        guard let k = (0..<4).max(by: { abs(eb[$0] - ea[$0]) < abs(eb[$1] - ea[$1]) }) else { return nil }
        let t = abs(eb[k] - ea[k]) > 0.5 ? (er[k] - ea[k]) / (eb[k] - ea[k]) : 0.5
        guard t >= 0, t <= 1 else { return nil }
        return (0..<4).allSatisfy({ abs(ea[$0] + t * (eb[$0] - ea[$0]) - er[$0]) <= 0.5 }) ? Double(t) : nil
    }

    /// The frames with a missed tick made and the bar drawn off its curve in it (the check's own
    /// test): at up to three frames where the bar moved more than 3 pt (the first, the middle and
    /// the last such), the frame's sample is made two ticks late and its glass drawn at the middle
    /// of the last frame's model and this one's, grown by 2 pt on every edge. A grown glass is off
    /// the bar's curve at every progress (the collapse never grows the glass's width and height
    /// together, and the hide moves it at one size). Returns the frames and the mutated indices.
    private static func offCurveInAGap(_ frames: [Sample], tick: Double) -> (frames: [Sample], mutated: [Int]) {
        func edge(_ a: CGRect, _ b: CGRect) -> CGFloat {
            max(abs(a.minX - b.minX), abs(a.maxX - b.maxX), abs(a.minY - b.minY), abs(a.maxY - b.maxY))
        }
        let moving = frames.indices.dropFirst(2).filter { edge(frames[$0].model, frames[$0 - 1].model) > 3 }
        guard let first = moving.first, let last = moving.last else { return (frames, []) }
        let mutated = Array(Set([first, moving[moving.count / 2], last])).sorted()
        var delay = 0.0
        let result = frames.enumerated().map { index, s -> Sample in
            var drawn = s.drawn
            if mutated.contains(index) {
                delay += 2 * tick
                let a = frames[index - 1].model, b = s.model
                drawn = CGRect(x: (a.minX + b.minX) / 2, y: (a.minY + b.minY) / 2,
                               width: (a.width + b.width) / 2, height: (a.height + b.height) / 2).insetBy(dx: -2, dy: -2)
            }
            return Sample(time: s.time + delay, offset: s.offset, tracking: s.tracking, progress: s.progress, drawn: drawn, model: s.model,
                          barTop: s.barTop, barAlpha: s.barAlpha, animations: s.animations, inset: s.inset, keys: s.keys,
                          host: s.host, hostAlpha: s.hostAlpha, wideHost: s.wideHost, wideHostAlpha: s.wideHostAlpha,
                          hostText: s.hostText, wideHostText: s.wideHostText, morphing: s.morphing)
        }
        return (result, mutated)
    }

    /// The frames with the bar drawn a frame later than the check allows (the check's own test):
    /// each frame drawing the model of two frames before. A bar drawn a frame behind its model is
    /// what every commit does (the probe samples before it), so the mutation is one frame past it.
    private static func laggingAFrame(_ frames: [Sample]) -> [Sample] {
        frames.enumerated().map { index, s in
            let drawn = index > 1 ? frames[index - 2].model : s.drawn
            return Sample(time: s.time, offset: s.offset, tracking: s.tracking, progress: s.progress, drawn: drawn, model: s.model,
                          barTop: s.barTop, barAlpha: s.barAlpha, animations: s.animations, inset: s.inset, keys: s.keys,
                          host: s.host, hostAlpha: s.hostAlpha, wideHost: s.wideHost, wideHostAlpha: s.wideHostAlpha,
                          hostText: s.hostText, wideHostText: s.wideHostText, morphing: s.morphing)
        }
    }

    /// Whether the bar's model moved more than 3 pt a frame for three frames running: a frame's lag
    /// then shows (a bar barely moving, drawn a frame late, is still where it was set).
    private static func moves(_ frames: [Sample]) -> Bool {
        var run = 0
        for (index, s) in frames.enumerated().dropFirst() {
            let step = max(abs(s.model.minX - frames[index - 1].model.minX), abs(s.model.maxX - frames[index - 1].model.maxX),
                           abs(s.model.minY - frames[index - 1].model.minY), abs(s.model.maxY - frames[index - 1].model.maxY))
            run = step > 3 ? run + 1 : 0
            if run >= 3 { return true }
        }
        return false
    }

    /// Every frame noted, attached for reading a failure.
    private func attach(_ frames: [Sample], named name: String) {
        let report = XCTAttachment(string: frames.map { s in
            String(format: "%.4f off %.1f trk %d p %.3f drawn %.1f %.1f %.1f %.1f model %.1f %.1f %.1f %.1f bar %.1f/%.2f anim %d %@ inset %.1f host %.1f %.1f %.2f wide %.1f %.1f %.2f '%@' '%@' morph %d",
                   s.time, s.offset, s.tracking ? 1 : 0, s.progress, s.drawn.minX, s.drawn.minY, s.drawn.width, s.drawn.height,
                   s.model.minX, s.model.minY, s.model.width, s.model.height, s.barTop, s.barAlpha, s.animations, s.keys, s.inset,
                   s.host.minX, s.host.width, s.hostAlpha, s.wideHost.minX, s.wideHost.width, s.wideHostAlpha, s.hostText, s.wideHostText,
                   s.morphing ? 1 : 0)
        }.joined(separator: "\n"))
        report.name = "bar frames: \(name)"
        report.lifetime = .keepAlways
        add(report)
    }

    /// The largest move of any edge between two rects.
    private func distance(_ a: CGRect, _ b: CGRect) -> CGFloat {
        max(abs(a.minX - b.minX), abs(a.maxX - b.maxX), abs(a.minY - b.minY), abs(a.maxY - b.maxY))
    }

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
                morphing: parts.count > 29 && parts[29] == "1"
            )
        }
    }
}
