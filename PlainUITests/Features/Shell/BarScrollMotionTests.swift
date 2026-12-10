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
/// - while the finger collapses the bar, the pill's drawn width moves one way only.
/// The page's layout viewport heights are noted (`/long-viewport`).
/// Gestures: a slow drag down the page, a drag back up, a held finger with the bar midway, a
/// release that snaps, a fast flick that hides the bar, and a drag that brings it back.
@MainActor
final class BarScrollMotionTests: XCTestCase {
    private var server: TestServer!

    private struct Sample {
        let time: Double, offset: Double, tracking: Bool, progress: Double
        let drawn: CGRect, model: CGRect
        let barTop: Double, barAlpha: Double, animations: Int, inset: Double, keys: String
    }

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
        XCTAssertTrue(probe.waitFor(timeout: 5))
        waitForRest(probe)

        func point(_ y: CGFloat) -> XCUICoordinate { webView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: y)) }

        // Slowly down the page, held at the end: the bar collapses 1:1 with the finger.
        check("slow drag down", probe, reaches: 1) {
            point(0.7).press(forDuration: 0.05, thenDragTo: point(0.55), withVelocity: .slow, thenHoldForDuration: 0.4)
        }
        // Back up: the reverse, 1:1.
        check("slow drag up", probe) {
            point(0.5).press(forDuration: 0.05, thenDragTo: point(0.62), withVelocity: .slow, thenHoldForDuration: 0.4)
        }
        // A held finger with the bar midway: it stays where the finger left it, then snaps on release.
        check("held midway", probe) {
            point(0.6).press(forDuration: 0.05, thenDragTo: point(0.57), withVelocity: .slow, thenHoldForDuration: 1.0)
        }
        // A fast flick: the bar collapses, the coast hides it.
        check("fast flick down", probe, reaches: 1.9) { webView.swipeUp(velocity: .fast) }
        // A turn in the middle of the snap: a drag up while the bar is still on its way.
        check("drag up", probe) {
            point(0.4).press(forDuration: 0.05, thenDragTo: point(0.6), withVelocity: .fast, thenHoldForDuration: 0.3)
        }
        check("fast flick down again", probe) { webView.swipeUp(velocity: .fast) }
        check("fast flick up", probe) { webView.swipeDown(velocity: .fast) }

        // "Viewport heights 730 to 778, resizes N", noted, not asserted: the page's inset changes at
        // rest and as a reveal starts (engine rule 4), and with it the layout viewport's height
        // (the hidden bar's: 48 pt more on the iPhone 17). Not this test's motion.
        let note = XCTAttachment(string: "before: \(viewportBefore)\nafter: \(viewport.label)")
        note.name = "viewport"
        note.lifetime = .keepAlways
        add(note)
    }

    /// The bar held between its states, for the device matrix's sheets: expanded, a quarter, past
    /// the capsules' fade, most of the way, the pill, sinking. The app holds each place itself
    /// (`-PlainTopWalk at:<progress>`), since a finger cannot be held through a screenshot.
    /// `PLAIN_CAPTURE=1` only:
    /// `scripts/matrix.sh --rows se,17,max,duo-outer,17-dark,17-ax3 -only-testing:PlainUITests/BarScrollMotionTests/testCaptureBarStates`.
    func testCaptureBarStates() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        server = try startTestServer()
        let places: [Double] = [0, 0.25, 0.6, 0.8, 1, 1.5]
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainChromeProbe", "-PlainOpen", "http://" + server.address("/long-viewport"),
            "-PlainTopWalk", (["mid"] + places.map { "at:\($0)" } + ["at:0"]).joined(separator: ","), "-PlainTopWalkStep", "3",
        ]
        app.launch()
        app.waitForPage("Long Viewport", timeout: 20)
        let probe = app.descendants(matching: .any)["chrome.probe"]
        XCTAssertTrue(probe.waitFor(timeout: 5))
        for place in places {
            let held = waitUntil(timeout: 12) {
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
        }
    }

    /// Runs `gesture`, waits for the bar to rest, and checks every frame drawn meanwhile.
    /// `reaches`: the collapse progress the gesture must get to, so its frames cover the motion
    /// they are meant to check (1 the small pill, past the widening; 2 hidden).
    private func check(_ name: String, _ probe: XCUIElement, reaches: Double? = nil, gesture: () -> Void) {
        let start = CACurrentMediaTime()
        gesture()
        waitForRest(probe)
        let frames = samples(probe).filter { $0.time >= start }
        XCTAssertGreaterThan(frames.count, 10, "\(name): too few frames noted")
        if let reaches {
            let furthest = frames.map(\.progress).max() ?? 0
            XCTAssertGreaterThanOrEqual(furthest, reaches, "\(name): the bar got to \(furthest), not \(reaches)")
        }
        let report = XCTAttachment(string: frames.map { s in
            String(format: "%.4f off %.1f trk %d p %.3f drawn %.1f %.1f %.1f %.1f model %.1f %.1f %.1f %.1f bar %.1f/%.2f anim %d %@ inset %.1f",
                   s.time, s.offset, s.tracking ? 1 : 0, s.progress, s.drawn.minX, s.drawn.minY, s.drawn.width, s.drawn.height,
                   s.model.minX, s.model.minY, s.model.width, s.model.height, s.barTop, s.barAlpha, s.animations, s.keys, s.inset)
        }.joined(separator: "\n"))
        report.name = "bar frames: \(name)"
        report.lifetime = .keepAlways
        add(report)

        var steps: [String] = []
        for (index, s) in frames.enumerated() {
            if s.animations > 0 { steps.append("frame \(index): animation on the bar (\(s.keys))") }
            let previousModel = index > 0 ? frames[index - 1].model : s.model
            // Drawn as set: this frame's model, or the last frame's (the model may move after the
            // frame's sample, before its commit).
            if distance(s.drawn, s.model) > 1.5, distance(s.drawn, previousModel) > 1.5 {
                steps.append(String(format: "frame %d: drawn %.1f,%.1f %.1fx%.1f, set %.1f,%.1f %.1fx%.1f", index,
                                    s.drawn.minX, s.drawn.minY, s.drawn.width, s.drawn.height,
                                    s.model.minX, s.model.minY, s.model.width, s.model.height))
            }
            guard index > 0 else { continue }
            let last = frames[index - 1]
            // A frame's step: under the finger at most the finger's step times the bar's travel
            // per point of scroll (the widest is the width's ease, under 7 pt a point) and 2 pt.
            // What is drawn is set a frame earlier (the probe notes the frame being set and the
            // one on screen): a step may carry the finger's or the progress's last step too.
            let before = index > 1 ? frames[index - 2] : last
            let finger = max(abs(s.offset - last.offset), abs(last.offset - before.offset))
            let moved = max(abs(s.progress - last.progress), abs(last.progress - before.progress))
            // In a spring (snap, hide, reveal) the bar is placed from the progress alone: at most
            // its fastest edge's travel per unit of progress (the widening's right edge, under
            // 400 pt) times the progress's step. A freeze and a jump fail "drawn as set" above.
            let allowed = s.tracking && last.tracking ? finger * 7 + 2 : moved * 400 + 2
            let step = distance(s.drawn, last.drawn)
            if step > allowed {
                steps.append(String(format: "frame %d: stepped %.1f pt (finger %.1f, allowed %.1f)", index, step, finger, allowed))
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
        XCTAssertTrue(steps.isEmpty, "\(name): \(steps.prefix(8).joined(separator: "; "))")
    }

    /// The largest move of any edge between two rects.
    private func distance(_ a: CGRect, _ b: CGRect) -> CGFloat {
        max(abs(a.minX - b.minX), abs(a.maxX - b.maxX), abs(a.minY - b.minY), abs(a.maxY - b.maxY))
    }

    /// Waits (at most 5 s) until the last half second of frames shows the bar still, unanimated.
    private func waitForRest(_ probe: XCUIElement) {
        let rested = waitUntil(timeout: 5) {
            let frames = self.samples(probe)
            guard let last = frames.last else { return false }
            // Still for half a second by the clock, however few frames a loaded simulator drew:
            // the run of still frames that ends with the last one.
            let still = frames.reversed().prefix {
                !$0.tracking && $0.animations == 0 && self.distance($0.drawn, last.drawn) < 0.1 && $0.progress == last.progress
            }
            guard let first = still.last, still.count >= 3 else { return false }
            return last.time - first.time >= 0.5
        }
        XCTAssertTrue(rested, "the bar did not come to rest")
    }

    private func samples(_ probe: XCUIElement) -> [Sample] {
        let value = probe.value as? String ?? ""
        return value.split(separator: ";").compactMap { line in
            let parts = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 16 else { return nil }
            let n = parts.prefix(16).map { Double($0) ?? 0 }
            return Sample(
                time: n[0], offset: n[1], tracking: n[2] == 1, progress: n[3],
                drawn: CGRect(x: n[4], y: n[5], width: n[6], height: n[7]),
                model: CGRect(x: n[8], y: n[9], width: n[10], height: n[11]),
                barTop: n[12], barAlpha: n[13], animations: Int(n[14]), inset: n[15],
                keys: parts.count > 16 ? parts[16] : ""
            )
        }
    }
}
