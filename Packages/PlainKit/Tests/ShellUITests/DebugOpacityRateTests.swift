#if os(iOS) && DEBUG
@testable import ShellUI
import Testing
import UIKit

/// The pop instrument's opacity rule (`DebugOpacityRate`, Debug builds): one sample read a frame
/// late and its catch-up pass; a real reversal and a fast step with no lag do not.
struct DebugOpacityRateTests {
    /// Pops over a run of frames 17 ms apart.
    private func pops(_ opacities: [CGFloat]) -> Int {
        var rate = DebugOpacityRate()
        return opacities.filter { rate.add($0, long: 0.017) }.count
    }

    /// The 17-motion probe's trace (testProbeHeld2, 2026-12-11): f13 read late, f14 caught up.
    @Test func aLateSampleAndItsCatchUpAreNoPop() {
        #expect(pops([0.34, 0.48, 0.63, 0.64, 0.86]) == 0)
    }

    /// The same frames, the opacity held across a real reversal: still a pop.
    @Test func aReversalAfterAHeldFrameIsAPop() {
        #expect(pops([0.34, 0.48, 0.63, 0.64, 0.40]) == 1)
    }

    /// A held frame then a jump bigger than the two steps it would catch up (Codex r73): a pop.
    @Test func aJumpBiggerThanItsCatchUpIsAPop() {
        #expect(pops([0.20, 0.30, 0.30, 0.70]) == 1)
    }

    /// A step past the limit with no lagging frame before it: still a pop.
    @Test func aFastStepWithNoLagIsAPop() {
        #expect(pops([0.34, 0.48, 0.63, 0.86]) == 1)
    }
}
#endif
