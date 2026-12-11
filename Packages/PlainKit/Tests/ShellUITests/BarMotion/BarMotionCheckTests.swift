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

    /// A frame written and read back is the same frame, to the precision the line keeps.
    @Test func aFrameReadsBackAsWritten() throws {
        let line = BarScrollMotionStalls.runs[0].gestures[0].frames.split(separator: "\n")[20]
        let sample = try #require(BarMotionCheck.sample(fromReport: String(line)))
        #expect(BarMotionCheck.report(sample) == String(line))
    }
}
