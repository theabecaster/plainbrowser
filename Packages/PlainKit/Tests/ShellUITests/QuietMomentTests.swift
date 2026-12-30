#if canImport(UIKit)
import Foundation
@testable import ShellUI
import Testing

/// Never under a finger, and not while the person touches, types or scrolls. Building the spare
/// switcher takes about 50 ms.
@MainActor @Suite struct QuietMomentTests {
    @Test func underAFingerTheWorkWaitsForTheLift() {
        var down = true
        var lifted: (() -> Void)?
        let moment = QuietMoment(fingerIsDown: { down }, whenFingerLifts: { lifted = $0 }, isQuiet: { true })
        var runs = 0
        moment.run { runs += 1 }
        #expect(runs == 0)
        down = false
        let lift = lifted
        lifted = nil
        lift?()
        #expect(runs == 1)
    }

    @Test func aBusyMomentIsLookedAtAgainUntilItIsQuiet() async {
        var looks = 0
        var moment = QuietMoment(fingerIsDown: { false }, whenFingerLifts: { $0() }, isQuiet: {
            looks += 1
            return looks >= 3
        })
        moment.lookAgain = .milliseconds(10)
        await withCheckedContinuation { done in
            moment.run { done.resume() }
        }
        #expect(looks == 3)
    }

    @Test func pastTheLongestWaitTheRuleGivesWay() async {
        let start = ContinuousClock.now
        var clock = start
        var moment = QuietMoment(fingerIsDown: { false }, whenFingerLifts: { $0() }, isQuiet: {
            clock += .seconds(2)
            return false
        })
        moment.now = { clock }
        moment.longest = .seconds(5)
        moment.lookAgain = .milliseconds(10)
        await withCheckedContinuation { done in
            moment.run { done.resume() }
        }
        #expect(clock >= start + .seconds(5))
    }

    @Test func pastTheLongestWaitAFingerStillHolds() {
        var clock = ContinuousClock.now
        var lifted: (() -> Void)?
        var moment = QuietMoment(fingerIsDown: { lifted == nil }, whenFingerLifts: { lifted = $0 }, isQuiet: { false })
        moment.now = { clock }
        var runs = 0
        moment.run { runs += 1 }
        clock += .seconds(60)
        #expect(runs == 0, "ran under the finger")
        lifted?()
        #expect(runs == 1, "ran at the lift, the rule having given way")
    }
}
#endif
