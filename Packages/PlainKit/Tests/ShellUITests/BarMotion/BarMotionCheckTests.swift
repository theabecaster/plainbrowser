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

    private static func judged(_ frames: [BarMotionCheck.Sample]) -> BarMotionCheck.Judgement {
        BarMotionCheck().judge(frames)
    }

    /// The bar moving 22 pt a frame (0.1 of progress), drawn a frame behind its model, with a
    /// missed tick (three ticks) before each frame in `late` and the frame after drawn on its own
    /// model: the catch-up a stall makes, the step over the stall's span. `jump`: the model of the
    /// frame after the first late one set that much further (a bar that skips).
    private static func catchUps(late: [Int], count: Int = 20, jump: CGFloat = 0) -> [BarMotionCheck.Sample] {
        var frames: [BarMotionCheck.Sample] = []
        var ticks = 0.0, extra: CGFloat = 0
        var models: [CGFloat] = []
        for k in 0..<count {
            ticks += late.contains(k) ? 3 : (k == 0 ? 0 : 1)
            if let first = late.first, k == first + 1 { extra += jump }
            models.append(22 * CGFloat(k) + extra)
            let catchUp = late.contains(k - 1)
            let drawn = k == 0 ? models[0] : (catchUp ? models[k] : models[k - 1])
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
}
