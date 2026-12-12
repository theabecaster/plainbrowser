import CoreGraphics
import Foundation
import Testing

/// The bar motion test's frame rules (`BarMotionCheck`) on stalls a loaded test Mac recorded
/// (`BarScrollMotionStalls`): models the bar set and the probe never sampled, drawn in a late
/// sample or the frame after it, and a step over a long stall, each passed by its allowance and by
/// nothing else (the check's two mutations still fail on these frames). The frames are read as the
/// live test attaches them. Logic only: macOS, no simulator.
struct BarMotionCheckTests {
    @Test func theCheckReadsRecordedStalls() {
        var relaxed = 0, lateSteps = 0
        for run in BarScrollMotionStalls.runs {
            // Each try learns the bar's curve afresh, gesture by gesture, as the live test does.
            var check = BarMotionCheck()
            for gesture in run.gestures {
                let lines = gesture.frames.split(separator: "\n")
                let frames = lines.compactMap { BarMotionCheck.sample(fromReport: String($0)) }
                #expect(frames.count == lines.count, "\(run.name) \(gesture.name): a line not read")
                check.learn(frames)
                let judged = check.judge(frames)
                #expect(judged.steps.isEmpty, "\(run.name) \(gesture.name): \(judged.steps.prefix(8).joined(separator: "; "))")
                relaxed += judged.relaxed
                lateSteps += judged.lateSteps
            }
        }
        // Try 1's frames 15 and 18 and try 2's frame 16 on the curve; try 1's frame 22 over its stall.
        #expect(relaxed >= 3, "the recorded models drawn between two samples: \(relaxed)")
        #expect(lateSteps >= 1, "the recorded step over a stall: \(lateSteps)")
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
            hostText: "example.com", wideHostText: "example.com", morphing: false)
        let line = BarMotionCheck.report(live)
        let read = try #require(BarMotionCheck.sample(fromReport: line))
        #expect(BarMotionCheck.report(read) == line)
        #expect(read.progress == live.progress)
        #expect(BarMotionCheck.distance(read.drawn, live.drawn) < 0.001)
        #expect(BarMotionCheck.distance(read.model, live.model) < 0.001)
        #expect(abs(read.offset - live.offset) < 0.001)
    }

    // MARK: - The allowances' edges: frames a buggy bar would draw, each failed

    /// One tick, in samples of the probe's 60 Hz.
    private static let tick = 1.0 / 60

    /// A frame at `ticks` ticks, its progress, and the glass's x drawn and set (100 × 20 pt).
    private static func frame(_ ticks: Double, _ progress: Double, drawn: CGFloat, model: CGFloat) -> BarMotionCheck.Sample {
        BarMotionCheck.Sample(time: ticks * tick, offset: 0, tracking: false, progress: progress,
                              drawn: CGRect(x: drawn, y: 0, width: 100, height: 20), model: CGRect(x: model, y: 0, width: 100, height: 20),
                              barTop: 0, barAlpha: 1, animations: 0, inset: 0, keys: "",
                              host: .zero, hostAlpha: 0, wideHost: .zero, wideHostAlpha: 0,
                              hostText: "", wideHostText: "", morphing: false)
    }

    private static func judged(_ frames: [BarMotionCheck.Sample]) -> BarMotionCheck.Judgement {
        var check = BarMotionCheck()
        check.learn(frames)
        return check.judge(frames)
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

    /// A turn under a stall: the late frame draws the model sampled two frames before (a frame
    /// of lag), which lies on the curve between the two samples. It fails: a sampled model drawn
    /// late is never read as one the probe missed.
    @Test func aLateModelAtATurnFails() {
        var frames = [Self.frame(0, 0, drawn: 0, model: 0), Self.frame(1, 0.1, drawn: 0, model: 22),
                      Self.frame(2, 0.2, drawn: 22, model: 44), Self.frame(5, 0, drawn: 22, model: 0)]
        for k in 6...21 { frames.append(Self.frame(Double(k), 0, drawn: 0, model: 0)) }
        let result = Self.judged(frames)
        #expect(result.steps.contains { $0.hasPrefix("frame 3: drawn") }, "\(result.steps)")
        #expect(result.relaxed == 0)
    }

    /// A turn after a stall, one frame after a one-frame move from rest, the late frame on the path
    /// the bar just took: no sample lies between the two, so the bar retraces nothing the probe
    /// saw, and only the turn rule holds it. It fails: at a turn there is no allowance at all.
    @Test func aPathModelAtATurnFails() {
        var frames = [Self.frame(0, 0, drawn: 0, model: 0), Self.frame(1, 0.1, drawn: 0, model: 22),
                      Self.frame(4, 0, drawn: 11, model: 0)]
        for k in 5...21 { frames.append(Self.frame(Double(k), 0, drawn: 0, model: 0)) }
        let result = Self.judged(frames)
        #expect(result.steps.contains { $0.hasPrefix("frame 2: drawn") }, "\(result.steps)")
        #expect(result.relaxed == 0)
    }

    /// A turn, then a stall on the way back, the late frame on the model sampled five frames
    /// before (round 3's case): not at the turn itself, so the turn rule passes it; the bar
    /// retraces its path there, so it fails.
    @Test func aStaleModelAfterATurnFails() {
        var frames = [Self.frame(0, 0, drawn: 0, model: 0), Self.frame(1, 0.1, drawn: 0, model: 22),
                      Self.frame(2, 0.2, drawn: 22, model: 44), Self.frame(3, 0.3, drawn: 44, model: 66),
                      Self.frame(4, 0.4, drawn: 66, model: 88), Self.frame(5, 0.35, drawn: 88, model: 77),
                      Self.frame(8, 0, drawn: 22, model: 0)]
        for k in 9...21 { frames.append(Self.frame(Double(k), 0, drawn: 0, model: 0)) }
        let result = Self.judged(frames)
        #expect(result.steps.contains { $0.hasPrefix("frame 6: drawn") }, "\(result.steps)")
        #expect(result.relaxed == 0)
    }

    /// Round 4's case: the bar drawn 0.6 pt off a model (within the drawing's 1.5 pt), then after a
    /// turn and a stall that drawing replayed, 0.6 pt from the model sampled then, past the
    /// half-point nearness test. The bar retraces its path there, so no allowance: it fails.
    @Test func aReplayedDrawingAfterATurnFails() {
        var frames = [Self.frame(0, 0, drawn: 0, model: 0), Self.frame(1, 0.1, drawn: 0, model: 22),
                      Self.frame(2, 0.2, drawn: 22.6, model: 44), Self.frame(3, 0.3, drawn: 44, model: 66),
                      Self.frame(4, 0.4, drawn: 66, model: 88), Self.frame(5, 0.35, drawn: 88, model: 77),
                      Self.frame(8, 0, drawn: 22.6, model: 0)]
        for k in 9...21 { frames.append(Self.frame(Double(k), 0, drawn: 0, model: 0)) }
        let result = Self.judged(frames)
        #expect(result.steps.contains { $0.hasPrefix("frame 6: drawn") }, "\(result.steps)")
        #expect(result.relaxed == 0)
    }

    /// Codex round 5's case: a fast move up drawn through progress 0.15 between two samples (0.1
    /// and 0.4), a turn, then a late frame on the way back replaying that drawing. No sample lies
    /// between the late frame's two (0.3 and 0.12) and the last move does not turn, but the bar's
    /// path crossed that span before: no allowance, it fails.
    @Test func aDrawingFromAnUnsampledPassFails() {
        var frames = [Self.frame(0, 0, drawn: 0, model: 0), Self.frame(1, 0.1, drawn: 0, model: 22),
                      Self.frame(4, 0.4, drawn: 33, model: 88), Self.frame(5, 0.3, drawn: 66, model: 66),
                      Self.frame(8, 0.12, drawn: 33, model: 26.4), Self.frame(9, 0, drawn: 26.4, model: 0)]
        for k in 10...23 { frames.append(Self.frame(Double(k), 0, drawn: 0, model: 0)) }
        let result = Self.judged(frames)
        #expect(result.steps.contains { $0.hasPrefix("frame 4: drawn") }, "\(result.steps)")
        #expect(!result.steps.contains { $0.hasPrefix("frame 2: drawn") }, "\(result.steps)")
    }

    /// A late frame on a model the probe never sampled, half way between two it did, with no
    /// turn: it passes. What the allowance is for.
    @Test func anUnsampledModelPasses() {
        var frames = [Self.frame(0, 0, drawn: 0, model: 0), Self.frame(1, 0.1, drawn: 0, model: 22),
                      Self.frame(2, 0.2, drawn: 22, model: 44), Self.frame(5, 0.4, drawn: 66, model: 88)]
        for k in 6...25 { frames.append(Self.frame(Double(k), 0.4, drawn: 88, model: 88)) }
        let result = Self.judged(frames)
        #expect(!result.steps.contains { $0.hasPrefix("frame 3: drawn") }, "\(result.steps)")
        #expect(result.relaxed == 1)
    }
}
