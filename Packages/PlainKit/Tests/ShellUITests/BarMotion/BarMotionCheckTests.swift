import CoreGraphics
import Foundation
import Testing

/// On stalls a loaded test Mac recorded (`BarScrollMotionStalls`), read as the live test attaches
/// them. Logic only: macOS, no simulator.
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
                // Without the set-events those frames must fail, so the sets, and nothing else,
                // pass them.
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

    /// Two decimals for a rect, four for the progress: the replay judges what the live test judged.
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

    /// In samples of the probe's 60 Hz.
    private static let tick = 1.0 / 60

    /// The glass is 100 × 20 pt; `sets` is its model alone by default.
    private static func frame(_ ticks: Double, _ progress: Double, drawn: CGFloat, model: CGFloat, sets: [CGFloat]? = nil) -> BarMotionCheck.Sample {
        func glass(_ x: CGFloat) -> CGRect { CGRect(x: x, y: 0, width: 100, height: 20) }
        return BarMotionCheck.Sample(time: ticks * tick, offset: 0, tracking: false, progress: progress,
                                     drawn: glass(drawn), model: glass(model),
                                     barTop: 0, barAlpha: 1, animations: 0, inset: 0, keys: "",
                                     host: .zero, hostAlpha: 0, wideHost: .zero, wideHostAlpha: 0,
                                     hostText: "", wideHostText: "", morphing: false, sets: (sets ?? [model]).map(glass))
    }

    /// With full glass rects, for the one-step reveal checks.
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

    /// 22 pt a frame (0.1 of progress), with a missed tick (three ticks) before each frame in
    /// `late` that the next frame catches up. `jump`: the model of the frame after the first late
    /// one set that much further.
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

    @Test func aCatchUpAfterAStallPasses() {
        let result = Self.judged(Self.catchUps(late: [3]))
        #expect(result.steps.isEmpty, "\(result.steps)")
        #expect(result.lateSteps == 1)
    }

    /// The allowance is the span's progress, never any step.
    @Test func aCatchUpPastTheSpanFails() {
        let result = Self.judged(Self.catchUps(late: [3], jump: 20))
        #expect(result.steps.contains { $0.hasPrefix("frame 4: stepped") }, "\(result.steps)")
    }

    @Test func catchUpsOnMoreThanATenthFail() {
        let result = Self.judged(Self.catchUps(late: [3, 8, 13]))
        #expect(result.steps.contains { $0.contains("more than a tenth") }, "\(result.steps)")
    }

    /// A late frame replays a drawing set three samples before: it is in none of the recent sets,
    /// though it lies on the bar's path between two samples.
    @Test func aStaleReplayAfterATurnFails() {
        var frames = [Self.frame(0, 0, drawn: 0, model: 0), Self.frame(1, 0.1, drawn: 0, model: 22),
                      Self.frame(4, 0.4, drawn: 33, model: 88, sets: [33, 66, 88]), Self.frame(5, 0.3, drawn: 66, model: 66),
                      Self.frame(8, 0.12, drawn: 33, model: 26.4, sets: [55, 44, 26.4]), Self.frame(9, 0, drawn: 26.4, model: 0)]
        for k in 10...23 { frames.append(Self.frame(Double(k), 0, drawn: 0, model: 0)) }
        let result = Self.judged(frames)
        #expect(result.steps.contains { $0.hasPrefix("frame 4: drawn") }, "\(result.steps)")
        #expect(!result.steps.contains { $0.hasPrefix("frame 2: drawn") }, "\(result.steps)")
    }

    /// Frame 3 draws a place already replaced on screen, though it is still within the window of
    /// sets.
    @Test func aReplacedPlaceDrawnAgainFails() {
        var frames = [Self.frame(0, 0, drawn: 0, model: 0), Self.frame(1, 0.1, drawn: 0, model: 10),
                      Self.frame(2, 0.2, drawn: 20, model: 20, sets: [15, 20]), Self.frame(3, 0.3, drawn: 15, model: 30),
                      Self.frame(4, 0.4, drawn: 30, model: 40), Self.frame(5, 0.5, drawn: 40, model: 50)]
        for k in 6...25 { frames.append(Self.frame(Double(k), 0.5, drawn: 50, model: 50, sets: [])) }
        let result = Self.judged(frames)
        #expect(result.steps.contains { $0.hasPrefix("frame 3: drawn") && $0.contains("before the one") }, "\(result.steps)")
    }

    /// What a stall's commit draws.
    @Test func anUnsampledSetPasses() {
        var frames = [Self.frame(0, 0, drawn: 0, model: 0), Self.frame(1, 0.1, drawn: 0, model: 22),
                      Self.frame(2, 0.2, drawn: 22, model: 44), Self.frame(5, 0.4, drawn: 66, model: 88, sets: [66, 88])]
        for k in 6...25 { frames.append(Self.frame(Double(k), 0.4, drawn: 88, model: 88, sets: [])) }
        let result = Self.judged(frames)
        #expect(!result.steps.contains { $0.hasPrefix("frame 3: drawn") }, "\(result.steps)")
        #expect(result.unsampled == 1)
    }

    /// Half way on the straight line between two models, but at no place the probe saw set.
    @Test func aDrawingNotSetFailsOnThePath() {
        var frames = [Self.frame(0, 0, drawn: 0, model: 0), Self.frame(1, 0.1, drawn: 0, model: 22),
                      Self.frame(2, 0.2, drawn: 22, model: 44), Self.frame(5, 0.4, drawn: 66, model: 88, sets: [77, 88])]
        for k in 6...25 { frames.append(Self.frame(Double(k), 0.4, drawn: 88, model: 88, sets: [])) }
        let result = Self.judged(frames)
        #expect(result.steps.contains { $0.hasPrefix("frame 3: drawn") }, "\(result.steps)")
    }

    /// The two `10`s are equally near the drawn glass; taking the earliest lets the `20` between
    /// them pass.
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

    /// `10.12`, then `20`, then `10`, drawn as `10`, `20`, `10`: once with one set per frame, once
    /// with both `10.12` and the final `10` in one window. The earliest within 0.5 pt is `10.12`,
    /// so the `20` is not out of order.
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

    /// Whether it holds an intermediate set place or the last sample's model.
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

    /// Held is within 0.1 pt of the last drawing, below a 3x pixel (0.33 pt), not the same set
    /// index.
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

    /// Repeated sets give each held drawing a new index once the earlier set falls out of the
    /// window, so only a geometric check finds the hold. Frame 1, the first after rest, may still
    /// show frame 0's commit.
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

    /// Frame 1 draws `10` and frame 2 replays `7`. The nearest place gives frame 1 `10`, not `8.5`
    /// (within 1.5 pt of both), so the `7` is out of order.
    @Test func aStaleReplayInsideOverlappingTolerancesFails() {
        let frames = [Self.frame(0, 0, drawn: 0, model: 0),
                      Self.frame(1, 0.1, drawn: 10, model: 10, sets: [7, 8.5, 10]),
                      Self.frame(2, 0.2, drawn: 7, model: 20),
                      Self.frame(3, 0.3, drawn: 30, model: 30),
                      Self.frame(4, 0.4, drawn: 40, model: 40)]
        let result = Self.judged(frames)
        #expect(result.steps.contains { $0.hasPrefix("frame 2: drawn") && $0.contains("before the one") }, "\(result.steps)")
    }

    /// Frame 1 draws `10` and frame 2 replays `8`. Both would get `9.5`, but one place draws the
    /// same pixels each frame, so frame 2 fails.
    @Test func aReplayInsideOnePlaceFails() {
        let frames = [Self.frame(0, 0, drawn: 0, model: 0),
                      Self.frame(1, 0.1, drawn: 10, model: 10, sets: [8, 9.5, 10]),
                      Self.frame(2, 0.2, drawn: 8, model: 20),
                      Self.frame(3, 0.3, drawn: 30, model: 30),
                      Self.frame(4, 0.4, drawn: 40, model: 40)]
        let result = Self.judged(frames)
        #expect(result.steps.contains { $0.hasPrefix("frame 2: drawn") && $0.contains("drawn off the place") }, "\(result.steps)")
    }

    /// A settling reversal at 3x: frames 1 and 2 would both get `10.33`, 0.67 pt apart, so frame 2
    /// picks again among the later places and lands on its own `10.67`.
    @Test func aSettlingReversalAtThreeXPasses() {
        let frames = [Self.frame(0, 0.12, drawn: 11.33, model: 11.33, sets: [11.33]),
                      Self.frame(1, 0.1, drawn: 10, model: 10, sets: [10.33, 10]),
                      Self.frame(2, 0.11, drawn: 10.67, model: 10.67, sets: [10.67])]
        let result = Self.judged(frames)
        #expect(result.steps.isEmpty, "\(result.steps)")
    }

    /// The recording's tick makes the 0.2 s gap a missed tick; the window's own median would fail
    /// `next` as held.
    @Test func aLongHoldWindowUsesTheRecordingsTick() {
        let window = [Self.frame(0, 2, drawn: 0, model: 0),
                      Self.frame(1, 0, drawn: 20, model: 20),
                      Self.frame(13, 0, drawn: 20, model: 40)]
        let check = BarMotionCheck()
        #expect(check.failingFrames(window, tick: BarMotionCheck.tick(window)).contains(2))
        #expect(check.failingFrames(window, tick: Self.tick).isEmpty)
    }

    /// Off screen above the window, or still below its resting place.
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

    /// A late morphing reveal with a hidden frame after returns both the failure and a retry
    /// reason.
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

    /// The frame after the reveal draws the glass on its way to the field, a place never set (an
    /// iPhone 17's frames). Off that way, or with nothing playing, it still fails.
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

    /// The main thread was held through the reveal, so the first frame seen is already on its way
    /// to the field: the try is made again.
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
