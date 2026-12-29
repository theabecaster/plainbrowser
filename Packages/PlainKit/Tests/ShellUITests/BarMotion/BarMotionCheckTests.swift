import CoreGraphics
import Foundation
import Testing

/// The bar motion test's frame rules (`BarMotionCheck`) on stalls a loaded test Mac recorded
/// (`BarScrollMotionStalls`): places the bar set between two samples (the probe's set-events),
/// drawn in a late sample or the frame after it, passed because the probe saw them set, and by
/// nothing else (the check's two mutations still fail on these frames). The frames are read as the
/// live test attaches them. Logic only: macOS, no simulator.
struct BarMotionCheckTests {
    @Test func theCheckReadsRecordedStalls() {
        var unsampled = 0
        let check = BarMotionCheck()
        for run in BarScrollMotionStalls.runs {
            for gesture in run.gestures {
                let lines = gesture.frames.split(separator: "\n")
                let frames = lines.compactMap { BarMotionCheck.sample(fromReport: String($0)) }
                #expect(frames.count == lines.count, "\(run.name) \(gesture.name): a line not read")
                let judged = check.judge(frames)
                #expect(judged.steps.isEmpty, "\(run.name) \(gesture.name): \(judged.steps.prefix(8).joined(separator: "; "))")
                unsampled += judged.unsampled
                // The same frames with the set-events dropped: every frame drawn on an unsampled
                // set fails, so the sets, and nothing else, pass them.
                let bare = frames.map { frame -> BarMotionCheck.Sample in
                    var frame = frame
                    frame.sets = []
                    return frame
                }
                let failing = check.judge(bare).steps.filter { $0.contains(": drawn ") }.count
                #expect(failing == judged.unsampled, "\(run.name) \(gesture.name): without its sets \(failing) frames fail, not \(judged.unsampled)")
            }
        }
        #expect(unsampled >= BarScrollMotionStalls.unsampledDrawn, "the recorded set places drawn between two samples: \(unsampled)")
    }

    /// A frame as the live probe notes it (two decimals for a rect, four for the progress),
    /// written and read back, is the same frame: the replay judges what the live test judged.
    @Test func aLiveFrameReadsBackAsWritten() throws {
        let live = BarMotionCheck.Sample(
            time: 1234.5678, offset: 812.33, tracking: true, progress: 0.4567,
            drawn: CGRect(x: 60.37, y: 850.12, width: 284.66, height: 36.49),
            model: CGRect(x: 61.04, y: 849.87, width: 283.91, height: 36.51),
            barTop: 790.25, barAlpha: 0.98, animations: 0, inset: 48.75, keys: "",
            host: CGRect(x: 12.34, y: 0, width: 150.67, height: 36.49), hostAlpha: 0.87,
            wideHost: CGRect(x: 10.01, y: 0, width: 190.99, height: 36.49), wideHostAlpha: 0.13,
            hostText: "example.com", wideHostText: "example.com", morphing: false,
            sets: [CGRect(x: 61.04, y: 849.87, width: 283.91, height: 36.51), CGRect(x: 60.12, y: 850.5, width: 285.33, height: 36.2)])
        let line = BarMotionCheck.report(live)
        let read = try #require(BarMotionCheck.sample(fromReport: line))
        #expect(BarMotionCheck.report(read) == line)
        #expect(read.progress == live.progress)
        #expect(BarMotionCheck.distance(read.drawn, live.drawn) < 0.001)
        #expect(BarMotionCheck.distance(read.model, live.model) < 0.001)
        #expect(abs(read.offset - live.offset) < 0.001)
        #expect(read.sets.count == live.sets.count)
        #expect(zip(read.sets, live.sets).allSatisfy { BarMotionCheck.distance($0, $1) < 0.001 })
    }

    // MARK: - The allowances' edges: frames a buggy bar would draw, each failed

    /// One tick, in samples of the probe's 60 Hz.
    private static let tick = 1.0 / 60

    /// A frame at `ticks` ticks, its progress, the glass's x drawn and set (100 × 20 pt), and the
    /// x of every place the bar set since the last frame (`sets`; by default its model alone).
    private static func frame(_ ticks: Double, _ progress: Double, drawn: CGFloat, model: CGFloat, sets: [CGFloat]? = nil) -> BarMotionCheck.Sample {
        func glass(_ x: CGFloat) -> CGRect { CGRect(x: x, y: 0, width: 100, height: 20) }
        return BarMotionCheck.Sample(time: ticks * tick, offset: 0, tracking: false, progress: progress,
                                     drawn: glass(drawn), model: glass(model),
                                     barTop: 0, barAlpha: 1, animations: 0, inset: 0, keys: "",
                                     host: .zero, hostAlpha: 0, wideHost: .zero, wideHostAlpha: 0,
                                     hostText: "", wideHostText: "", morphing: false, sets: (sets ?? [model]).map(glass))
    }

    /// A frame at `ticks` ticks with full glass rects (for one-step reveal checks, where the
    /// glass's y position and morphing state matter).
    private static func revealFrame(_ ticks: Double, _ progress: Double, drawn: CGRect, model: CGRect,
                                    morphing: Bool = false, animations: Int = 0, sets: [CGRect]? = nil) -> BarMotionCheck.Sample {
        BarMotionCheck.Sample(time: ticks * tick, offset: 0, tracking: false, progress: progress,
                              drawn: drawn, model: model,
                              barTop: 0, barAlpha: 1, animations: animations, inset: 0, keys: "",
                              host: .zero, hostAlpha: 0, wideHost: .zero, wideHostAlpha: 0,
                              hostText: "", wideHostText: "", morphing: morphing, sets: sets ?? [model])
    }

    private static func judged(_ frames: [BarMotionCheck.Sample]) -> BarMotionCheck.Judgement {
        BarMotionCheck().judge(frames)
    }

    /// The bar moving 22 pt a frame (0.1 of progress), drawn on its model, with a missed tick
    /// (three ticks) before each frame in `late` holding the frame before's model until the frame
    /// after catches up: the catch-up a stall makes, the step over the stall's span. `jump`: the
    /// model of the frame after the first late one set that much further (a bar that skips).
    private static func catchUps(late: [Int], count: Int = 20, jump: CGFloat = 0) -> [BarMotionCheck.Sample] {
        var frames: [BarMotionCheck.Sample] = []
        var ticks = 0.0, extra: CGFloat = 0
        var models: [CGFloat] = []
        for k in 0..<count {
            ticks += late.contains(k) ? 3 : (k == 0 ? 0 : 1)
            if let first = late.first, k == first + 1 { extra += jump }
            models.append(22 * CGFloat(k) + extra)
            let drawn = k > 0 && late.contains(k) ? models[k - 1] : models[k]
            frames.append(frame(ticks, 0.1 * Double(k), drawn: drawn, model: models[k]))
        }
        return frames
    }

    /// One catch-up after a stall passes, by the step allowance over the stall's span.
    @Test func aCatchUpAfterAStallPasses() {
        let result = Self.judged(Self.catchUps(late: [3]))
        #expect(result.steps.isEmpty, "\(result.steps)")
        #expect(result.lateSteps == 1)
    }

    /// A catch-up further than the bar's travel over the stall's span fails: the allowance is the
    /// span's progress, never any step.
    @Test func aCatchUpPastTheSpanFails() {
        let result = Self.judged(Self.catchUps(late: [3], jump: 20))
        #expect(result.steps.contains { $0.hasPrefix("frame 4: stepped") }, "\(result.steps)")
    }

    /// Allowances after missed ticks on more than a tenth of the frames fail, whichever allowance.
    @Test func catchUpsOnMoreThanATenthFail() {
        let result = Self.judged(Self.catchUps(late: [3, 8, 13]))
        #expect(result.steps.contains { $0.contains("more than a tenth") }, "\(result.steps)")
    }

    /// Codex round 5's sequence: a fast move up through a place the probe saw set but never
    /// sampled (x 33, between the samples at 22 and 88), a turn, then a late frame on the way back
    /// replaying that drawing. The place was set three samples before, in none of the sets since
    /// the sample before last: it fails, though it lies on the bar's path between the two samples.
    @Test func aStaleReplayAfterATurnFails() {
        var frames = [Self.frame(0, 0, drawn: 0, model: 0), Self.frame(1, 0.1, drawn: 0, model: 22),
                      Self.frame(4, 0.4, drawn: 33, model: 88, sets: [33, 66, 88]), Self.frame(5, 0.3, drawn: 66, model: 66),
                      Self.frame(8, 0.12, drawn: 33, model: 26.4, sets: [55, 44, 26.4]), Self.frame(9, 0, drawn: 26.4, model: 0)]
        for k in 10...23 { frames.append(Self.frame(Double(k), 0, drawn: 0, model: 0)) }
        let result = Self.judged(frames)
        #expect(result.steps.contains { $0.hasPrefix("frame 4: drawn") }, "\(result.steps)")
        #expect(!result.steps.contains { $0.hasPrefix("frame 2: drawn") }, "\(result.steps)")
    }

    /// Codex round 6's sequence: frame 2 draws the second of two places set in its tick (15, 20),
    /// and frame 3 draws the first of them again, a place already replaced on screen, though it is
    /// still within the window of sets. It fails: places are drawn in the order they were set.
    @Test func aReplacedPlaceDrawnAgainFails() {
        var frames = [Self.frame(0, 0, drawn: 0, model: 0), Self.frame(1, 0.1, drawn: 0, model: 10),
                      Self.frame(2, 0.2, drawn: 20, model: 20, sets: [15, 20]), Self.frame(3, 0.3, drawn: 15, model: 30),
                      Self.frame(4, 0.4, drawn: 30, model: 40), Self.frame(5, 0.5, drawn: 40, model: 50)]
        for k in 6...25 { frames.append(Self.frame(Double(k), 0.5, drawn: 50, model: 50, sets: [])) }
        let result = Self.judged(frames)
        #expect(result.steps.contains { $0.hasPrefix("frame 3: drawn") && $0.contains("before the one") }, "\(result.steps)")
    }

    /// A late frame on a place the bar set between two samples (the probe saw it set, no sample
    /// showed it as a model): it passes. What a stall's commit draws.
    @Test func anUnsampledSetPasses() {
        var frames = [Self.frame(0, 0, drawn: 0, model: 0), Self.frame(1, 0.1, drawn: 0, model: 22),
                      Self.frame(2, 0.2, drawn: 22, model: 44), Self.frame(5, 0.4, drawn: 66, model: 88, sets: [66, 88])]
        for k in 6...25 { frames.append(Self.frame(Double(k), 0.4, drawn: 88, model: 88, sets: [])) }
        let result = Self.judged(frames)
        #expect(!result.steps.contains { $0.hasPrefix("frame 3: drawn") }, "\(result.steps)")
        #expect(result.unsampled == 1)
    }

    /// The same late frame, drawn half way between two samples on the straight line between their
    /// models (what the old curve rule passed), but at no place the probe saw set: it fails.
    @Test func aDrawingNotSetFailsOnThePath() {
        var frames = [Self.frame(0, 0, drawn: 0, model: 0), Self.frame(1, 0.1, drawn: 0, model: 22),
                      Self.frame(2, 0.2, drawn: 22, model: 44), Self.frame(5, 0.4, drawn: 66, model: 88, sets: [77, 88])]
        for k in 6...25 { frames.append(Self.frame(Double(k), 0.4, drawn: 88, model: 88, sets: [])) }
        let result = Self.judged(frames)
        #expect(result.steps.contains { $0.hasPrefix("frame 3: drawn") }, "\(result.steps)")
    }

    /// A turn back through an earlier position (`[10, 20, 10]`): the two `10`s are at equal
    /// distance from the drawn glass, so ties go to the earliest matching set place at or after
    /// the frame before, and the next frame drawing `20` (set between the two `10`s) passes
    /// instead of failing as out of order.
    @Test func aTurnBackToAnEarlierPlacePasses() {
        let turn = [Self.frame(0, 0, drawn: 0, model: 0), Self.frame(1, 0.1, drawn: 0, model: 10),
                    Self.frame(2, 0.1, drawn: 10, model: 10, sets: [20, 10]),
                    Self.frame(3, 0, drawn: 20, model: 0), Self.frame(4, 0, drawn: 0, model: 0)]
        let turnResult = Self.judged(turn)
        #expect(turnResult.steps.isEmpty, "\(turnResult.steps)")

        let across = [Self.frame(0, 0, drawn: 0, model: 0), Self.frame(1, 0.1, drawn: 0, model: 10, sets: [10]),
                      Self.frame(2, 0.2, drawn: 10, model: 10, sets: [20, 10]),
                      Self.frame(3, 0.1, drawn: 20, model: 10, sets: []),
                      Self.frame(4, 0.1, drawn: 10, model: 10, sets: [])]
        let acrossResult = Self.judged(across)
        #expect(acrossResult.steps.isEmpty, "\(acrossResult.steps)")
    }

    /// A turn back through an earlier position with pixel rounding (`10.12`, then `20`, then `10`,
    /// drawn as `10`, `20`, `10` with progress following the turn): one set per frame (`0`, `10.12`,
    /// `20`, `10` with the model following them and progress `0`, `0.1`, `0.2`, `0.1`), and across
    /// one candidate window (`[0]`, `[10.12]`, `[20, 10]` with drawn `0`, `0`, `10`, `20`, `10` and
    /// progress `0`, `0.1`, `0.2`, `0.1`, `0.1`) where both `10.12` and the final `10` are
    /// candidates for the first drawn `10`. Taking the earliest candidate within 0.5 pt assigns it
    /// to `10.12` instead of the final `10`, so the following `20` passes instead of failing as out
    /// of order.
    @Test func aTurnWithPixelRoundingPasses() {
        let perFrame = [Self.frame(0, 0, drawn: 0, model: 0),
                        Self.frame(1, 0.1, drawn: 10, model: 10.12),
                        Self.frame(2, 0.2, drawn: 20, model: 20),
                        Self.frame(3, 0.1, drawn: 10, model: 10)]
        let perFrameResult = Self.judged(perFrame)
        #expect(perFrameResult.steps.isEmpty, "\(perFrameResult.steps)")

        let sameWindow = [Self.frame(0, 0, drawn: 0, model: 0),
                          Self.frame(1, 0.1, drawn: 0, model: 10.12),
                          Self.frame(2, 0.2, drawn: 10, model: 10, sets: [20, 10]),
                          Self.frame(3, 0.1, drawn: 20, model: 10, sets: []),
                          Self.frame(4, 0.1, drawn: 10, model: 10, sets: [])]
        let sameWindowResult = Self.judged(sameWindow)
        #expect(sameWindowResult.steps.isEmpty, "\(sameWindowResult.steps)")
    }

    /// A bar that holds a frame and then jumps two steps fails on the held frame, whether it holds
    /// an intermediate set place or the last sample's model.
    @Test func aHeldFrameThenAJumpFails() {
        let progress = [0.0, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6]
        let models: [CGFloat] = [0, 10, 20, 30, 40, 50, 60]
        let heldIntermediate = zip(progress.indices, zip(progress, models)).map { index, pair in
            let (p, m) = pair
            let drawn: [CGFloat] = [0, 5, 5, 25, 25, 45, 45]
            return Self.frame(Double(index), p, drawn: drawn[index], model: m, sets: index == 0 ? [m] : [m - 5, m])
        }
        let intermediateResult = Self.judged(heldIntermediate)
        #expect(intermediateResult.steps.contains { $0.hasPrefix("frame 2: drawn") && $0.contains("held a frame") },
                "\(intermediateResult.steps)")

        let heldModel = zip(progress.indices, zip(progress, models)).map { index, pair in
            let (p, m) = pair
            let drawn: [CGFloat] = [0, 10, 10, 30, 30, 50, 50]
            return Self.frame(Double(index), p, drawn: drawn[index], model: m)
        }
        let modelResult = Self.judged(heldModel)
        #expect(modelResult.steps.contains { $0.hasPrefix("frame 2: drawn") && $0.contains("held a frame") },
                "\(modelResult.steps)")
    }

    /// The bar at rest (model unchanged, a hold of the finger) drawn on the same place for several
    /// frames passes.
    @Test func aHoldWithoutMotionPasses() {
        let rest = (0..<6).map { Self.frame(Double($0), 0.5, drawn: 40, model: 40, sets: $0 == 0 ? [40] : []) }
        let restResult = Self.judged(rest)
        #expect(restResult.steps.isEmpty, "\(restResult.steps)")

        let heldAfterMove = [Self.frame(0, 0, drawn: 0, model: 0), Self.frame(1, 0.1, drawn: 0, model: 10),
                             Self.frame(2, 0.2, drawn: 10, model: 20), Self.frame(3, 0.2, drawn: 20, model: 20, sets: []),
                             Self.frame(4, 0.2, drawn: 20, model: 20, sets: []), Self.frame(5, 0.2, drawn: 20, model: 20, sets: [])]
        let heldResult = Self.judged(heldAfterMove)
        #expect(heldResult.steps.isEmpty, "\(heldResult.steps)")
    }

    /// A moving glass whose drawing is still within 1.5 pt of a set place drawn the frame before
    /// (Codex round 8's two false-failure sequences), or that advances by one 3x pixel (0.33 pt),
    /// passes: held is geometric (within 0.1 pt of the frame before's drawn glass, below a 3x
    /// pixel), not by set index.
    @Test func aMovingGlassNearASetPlaceIsNotHeld() {
        let nearOne = [Self.frame(0, 0, drawn: 0, model: 0, sets: [0]),
                       Self.frame(1, 0.1, drawn: 9, model: 10, sets: [9, 10]),
                       Self.frame(2, 0.2, drawn: 10, model: 20, sets: [20])]
        let nearOneResult = Self.judged(nearOne)
        #expect(nearOneResult.steps.isEmpty, "\(nearOneResult.steps)")

        let nearFour = [Self.frame(0, 0, drawn: 0, model: 0, sets: [0]),
                        Self.frame(1, 0.1, drawn: 3, model: 3, sets: [3]),
                        Self.frame(2, 0.2, drawn: 4, model: 5, sets: [4, 5]),
                        Self.frame(3, 0.3, drawn: 6, model: 7, sets: [6, 7])]
        let nearFourResult = Self.judged(nearFour)
        #expect(nearFourResult.steps.isEmpty, "\(nearFourResult.steps)")

        let onePixel = [Self.frame(0, 0, drawn: 0, model: 0, sets: [0]),
                        Self.frame(1, 0.1, drawn: 9.67, model: 10, sets: [9.67, 10]),
                        Self.frame(2, 0.2, drawn: 10, model: 20, sets: [20])]
        let onePixelResult = Self.judged(onePixel)
        #expect(onePixelResult.steps.isEmpty, "\(onePixelResult.steps)")
    }

    /// Codex round 8's missed-hold sequence: repeated sets give each held drawing a new index
    /// once the earlier set falls out of the window, so an index check passes it. Frame 1 is the
    /// first frame after rest (legitimately still showing frame 0's commit) and frame 2 moves to
    /// 10; frame 3 (and frame 5) hold the glass within 0.1 pt while the model moved on this frame
    /// and the one before, so the geometric check fails them as held.
    @Test func aHoldBehindRepeatedSetsFails() {
        let models: [CGFloat] = [0, 10, 20, 30, 40, 50, 60]
        let sets: [[CGFloat]] = [[0], [10], [10, 20], [30], [30, 40], [50], [50, 60]]
        let drawn: [CGFloat] = [0, 0, 10, 10, 30, 30, 50]
        let frames = models.indices.map { index in
            Self.frame(Double(index), 0.1 * Double(index), drawn: drawn[index], model: models[index], sets: sets[index])
        }
        let result = Self.judged(frames)
        #expect(result.steps.contains { $0.hasPrefix("frame 3: drawn") && $0.contains("held a frame") }, "\(result.steps)")
        #expect(result.steps.contains { $0.hasPrefix("frame 5: drawn") && $0.contains("held a frame") }, "\(result.steps)")
    }

    /// Codex round 9's sequence: frame 1 sets `[7, 8.5, 10]` and draws `10`, and frame 2 replays
    /// `7` (a place already replaced on screen). Picking the nearest matching set place assigns
    /// frame 1 to `10` instead of `8.5` (which is also within 1.5 pt of both `10` and `7`), so
    /// frame 2's `7` can match only places set before frame 1's `10` and fails by the order rule.
    @Test func aStaleReplayInsideOverlappingTolerancesFails() {
        let frames = [Self.frame(0, 0, drawn: 0, model: 0),
                      Self.frame(1, 0.1, drawn: 10, model: 10, sets: [7, 8.5, 10]),
                      Self.frame(2, 0.2, drawn: 7, model: 20),
                      Self.frame(3, 0.3, drawn: 30, model: 30),
                      Self.frame(4, 0.4, drawn: 40, model: 40)]
        let result = Self.judged(frames)
        #expect(result.steps.contains { $0.hasPrefix("frame 2: drawn") && $0.contains("before the one") }, "\(result.steps)")
    }

    /// Codex round 11's sequence: frame 1 sets `[8, 9.5, 10]` and draws `10`, and frame 2 replays
    /// `8` (2 pt back). Picking the earliest match within 0.5 pt assigns frame 1 to `9.5`, and
    /// frame 2's `8` is also within 1.5 pt of `9.5`, so both get the same place index. One place is
    /// one commit and draws the same pixels each frame, so frame 2 fails because its drawing is
    /// more than 0.5 pt from frame 1's drawing.
    @Test func aReplayInsideOnePlaceFails() {
        let frames = [Self.frame(0, 0, drawn: 0, model: 0),
                      Self.frame(1, 0.1, drawn: 10, model: 10, sets: [8, 9.5, 10]),
                      Self.frame(2, 0.2, drawn: 8, model: 20),
                      Self.frame(3, 0.3, drawn: 30, model: 30),
                      Self.frame(4, 0.4, drawn: 40, model: 40)]
        let result = Self.judged(frames)
        #expect(result.steps.contains { $0.hasPrefix("frame 2: drawn") && $0.contains("drawn off the place") }, "\(result.steps)")
    }

    /// Codex round 12's sequence: a settling reversal at 3x with sets `[[11.33], [10.33, 10],
    /// [10.67]]` and drawn = model `[11.33, 10, 10.67]`. Frame 1 (`10`) picks `10.33` as the
    /// earliest match within 0.5 pt, and frame 2 (`10.67`) would pick `10.33` too (0.34 pt away),
    /// 0.67 pt from frame 1's drawing. Because frame 2 cannot be frame 1's commit, it picks again
    /// among places strictly after `10.33` and lands on its own `10.67`, passing with no failures.
    @Test func aSettlingReversalAtThreeXPasses() {
        let frames = [Self.frame(0, 0.12, drawn: 11.33, model: 11.33, sets: [11.33]),
                      Self.frame(1, 0.1, drawn: 10, model: 10, sets: [10.33, 10]),
                      Self.frame(2, 0.11, drawn: 10.67, model: 10.67, sets: [10.67])]
        let result = Self.judged(frames)
        #expect(result.steps.isEmpty, "\(result.steps)")
    }

    /// A short reveal window spanning a 0.2 s main-thread hold (`[before, reveal, next]`, where
    /// `next` still draws where the reveal drew while the model moved) passes when given the
    /// recording's 1/60 s tick: the 0.2 s gap counts as a missed tick instead of inflating the
    /// window's own median tick and failing `next` as held.
    @Test func aLongHoldWindowUsesTheRecordingsTick() {
        let window = [Self.frame(0, 2, drawn: 0, model: 0),
                      Self.frame(1, 0, drawn: 20, model: 20),
                      Self.frame(13, 0, drawn: 20, model: 40)]
        let check = BarMotionCheck()
        #expect(check.failingFrames(window, tick: BarMotionCheck.tick(window)).contains(2))
        #expect(check.failingFrames(window, tick: Self.tick).isEmpty)
    }

    /// Codex rounds 7–8: after a one-step reveal, a glass drawn off screen above the window, or
    /// still hidden below its resting place inside the window, fails both `shownAfterReveal` and
    /// `judgeReveal`.
    @Test func aRevealOffScreenFails() {
        let screen = CGRect(x: 0, y: 0, width: 402, height: 874)
        let resting = CGRect(x: 62, y: 780, width: 190, height: 48)
        let above = CGRect(x: 62, y: -100, width: 190, height: 48)
        let hidden = CGRect(x: 62, y: 800, width: 190, height: 48)
        #expect(!BarMotionCheck.shownAfterReveal(above, resting: resting, screen: screen))
        #expect(!BarMotionCheck.shownAfterReveal(hidden, resting: resting, screen: screen))

        let before = Self.revealFrame(0, 2, drawn: hidden, model: hidden)
        let reveal = Self.revealFrame(1, 0, drawn: resting, model: resting)
        let aboveVerdict = BarMotionCheck.judgeReveal(
            before: before, reveal: reveal, next: Self.revealFrame(2, 0, drawn: above, model: above),
            resting: resting, screen: screen, tick: Self.tick)
        #expect(aboveVerdict.failures.count == 1, "\(aboveVerdict.failures)")
        #expect(aboveVerdict.failures.first?.contains("(off screen)") == true, "\(aboveVerdict.failures)")
        #expect(aboveVerdict.retry == nil)

        let hiddenVerdict = BarMotionCheck.judgeReveal(
            before: before, reveal: reveal, next: Self.revealFrame(2, 0, drawn: hidden, model: hidden),
            resting: resting, screen: screen, tick: Self.tick)
        #expect(hiddenVerdict.failures.count == 1, "\(hiddenVerdict.failures)")
        #expect(hiddenVerdict.failures.first?.contains("(still hidden)") == true, "\(hiddenVerdict.failures)")
        #expect(hiddenVerdict.retry == nil)
    }

    /// Codex rounds 7–8: after a one-step reveal, a glass drawn at its resting place or lifted
    /// inside the window passes both `shownAfterReveal` and `judgeReveal`.
    @Test func aRevealOnScreenPasses() {
        let screen = CGRect(x: 0, y: 0, width: 402, height: 874)
        let resting = CGRect(x: 62, y: 780, width: 190, height: 48)
        let hidden = CGRect(x: 62, y: 800, width: 190, height: 48)
        let atRest = CGRect(x: 62, y: 780, width: 190, height: 48)
        let lifted = CGRect(x: 62, y: 300, width: 190, height: 48)
        #expect(BarMotionCheck.shownAfterReveal(atRest, resting: resting, screen: screen))
        #expect(BarMotionCheck.shownAfterReveal(lifted, resting: resting, screen: screen))

        let before = Self.revealFrame(0, 2, drawn: hidden, model: hidden)
        let reveal = Self.revealFrame(1, 0, drawn: resting, model: resting)
        let atRestVerdict = BarMotionCheck.judgeReveal(
            before: before, reveal: reveal, next: Self.revealFrame(2, 0, drawn: atRest, model: atRest),
            resting: resting, screen: screen, tick: Self.tick)
        #expect(atRestVerdict.failures.isEmpty, "\(atRestVerdict.failures)")
        #expect(atRestVerdict.retry == nil)

        let liftedVerdict = BarMotionCheck.judgeReveal(
            before: before, reveal: reveal, next: Self.revealFrame(2, 0, drawn: lifted, model: lifted),
            resting: resting, screen: screen, tick: Self.tick)
        #expect(liftedVerdict.failures.isEmpty, "\(liftedVerdict.failures)")
        #expect(liftedVerdict.retry == nil)
    }

    /// Codex round 9: a failure seen on a try is never hidden by a retry for missing evidence. A
    /// late morphing reveal frame (gap 3 ticks, morphing true) with a frame after still drawn
    /// hidden returns both the frame-after failure and a retry reason; the same late morphing
    /// reveal with a correct frame after returns no failures and a retry reason; an on-time reveal
    /// at rest with a correct frame after returns no failures and no retry.
    @Test func aSeenFailureIsNotHiddenByARetry() {
        let screen = CGRect(x: 0, y: 0, width: 402, height: 874)
        let resting = CGRect(x: 62, y: 780, width: 190, height: 48)
        let hidden = CGRect(x: 62, y: 800, width: 190, height: 48)
        let lifted = CGRect(x: 62, y: 300, width: 190, height: 48)
        let before = Self.revealFrame(0, 2, drawn: hidden, model: hidden)
        let lateMorphing = Self.revealFrame(3, 0, drawn: hidden, model: lifted, morphing: true, sets: [resting, lifted])

        let hiddenAfterLate = BarMotionCheck.judgeReveal(
            before: before, reveal: lateMorphing,
            next: Self.revealFrame(4, 0, drawn: hidden, model: lifted, morphing: true),
            resting: resting, screen: screen, tick: Self.tick)
        #expect(hiddenAfterLate.failures.count == 1, "\(hiddenAfterLate.failures)")
        #expect(hiddenAfterLate.failures.first?.contains("the frame after") == true, "\(hiddenAfterLate.failures)")
        #expect(hiddenAfterLate.failures.first?.contains("(still hidden)") == true, "\(hiddenAfterLate.failures)")
        #expect(hiddenAfterLate.retry != nil)

        let liftedAfterLate = BarMotionCheck.judgeReveal(
            before: before, reveal: lateMorphing,
            next: Self.revealFrame(4, 0, drawn: lifted, model: lifted, morphing: true),
            resting: resting, screen: screen, tick: Self.tick)
        #expect(liftedAfterLate.failures.isEmpty, "\(liftedAfterLate.failures)")
        #expect(liftedAfterLate.retry != nil)

        let onTime = BarMotionCheck.judgeReveal(
            before: before,
            reveal: Self.revealFrame(1, 0, drawn: hidden, model: resting),
            next: Self.revealFrame(2, 0, drawn: lifted, model: lifted, morphing: true),
            resting: resting, screen: screen, tick: Self.tick)
        #expect(onTime.failures.isEmpty, "\(onTime.failures)")
        #expect(onTime.retry == nil)
    }

    /// The field's opening as the render server plays it: the frame after the reveal draws the
    /// glass on its way to the field, a place never set (the iPhone 17's frames of 2026-12-27,
    /// three runs). The same frame off that way, or with nothing playing, still fails.
    @Test(arguments: [CGRect(x: 23.5, y: 319.8, width: 344.9, height: 48), CGRect(x: 42.67, y: 554.98, width: 289.96, height: 48),
                      CGRect(x: 43.4, y: 563.8, width: 287.8, height: 48)])
    func aGlassOnItsWayToTheFieldPasses(_ drawn: CGRect) {
        let screen = CGRect(x: 0, y: 0, width: 402, height: 874)
        let resting = CGRect(x: 62, y: 792, width: 234, height: 48), field = CGRect(x: 12, y: 179, width: 378, height: 48)
        let hidden = CGRect(x: 59.25, y: 886, width: 283.5, height: 36)
        func failures(_ drawn: CGRect, animations: Int = 10) -> [String] {
            BarMotionCheck.judgeReveal(
                before: Self.revealFrame(0, 2, drawn: hidden, model: hidden),
                reveal: Self.revealFrame(1, 0, drawn: hidden, model: resting, morphing: true),
                next: Self.revealFrame(20, 0, drawn: drawn, model: field, morphing: true, animations: animations, sets: []),
                resting: resting, screen: screen, tick: Self.tick).failures
        }
        #expect(failures(drawn).isEmpty, "\(failures(drawn))")
        #expect(failures(drawn, animations: 0).count == 1)
        #expect(failures(drawn.offsetBy(dx: 3, dy: 0)).count == 1)
        #expect(failures(drawn.insetBy(dx: 0, dy: -3)).count == 1)
        #expect(failures(hidden).count == 1)
    }

    /// The main thread held through the reveal (0.68 s, a busy Mac, 2026-12-27): the first frame
    /// seen is already on its way to the field. The try is made again, and nothing failed. On time,
    /// off that way or with nothing playing, the same frame fails.
    @Test func aRevealSeenOnlyOnItsWayIsTriedAgain() {
        let resting = CGRect(x: 62, y: 792, width: 234, height: 48), field = CGRect(x: 12, y: 179, width: 378, height: 48)
        let hidden = CGRect(x: 59.25, y: 886, width: 283.5, height: 36)
        let seen = CGRect(x: 15.6, y: 223.16, width: 367.68, height: 48)
        func verdict(_ drawn: CGRect, ticks: Double = 41, animations: Int = 10) -> BarMotionCheck.RevealVerdict {
            BarMotionCheck.judgeReveal(
                before: Self.revealFrame(0, 2, drawn: hidden, model: hidden),
                reveal: Self.revealFrame(ticks, 0, drawn: drawn, model: field, morphing: true, animations: animations, sets: [resting, field]),
                next: Self.revealFrame(ticks + 5, 0, drawn: CGRect(x: 13.64, y: 199.06, width: 373.46, height: 48), model: field,
                                       morphing: true, animations: 10, sets: []),
                resting: resting, screen: CGRect(x: 0, y: 0, width: 402, height: 874), tick: Self.tick)
        }
        #expect(verdict(seen).failures.isEmpty, "\(verdict(seen).failures)")
        #expect(verdict(seen).retry != nil)
        #expect(!verdict(seen, ticks: 1).failures.isEmpty)
        #expect(!verdict(seen, animations: 0).failures.isEmpty)
        #expect(!verdict(seen.offsetBy(dx: 3, dy: 0)).failures.isEmpty)
    }
}
