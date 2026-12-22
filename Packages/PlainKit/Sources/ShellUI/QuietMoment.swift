#if canImport(UIKit)
import BrowserCore
import DesignSystem
import Foundation

/// Runs idle main-thread work at the first quiet moment: no finger on the window, and
/// `MainThreadQuiet`'s own rule (no touch, scroll or launch animation for
/// `FixedChoices.mainThreadQuietAfterTouch`). Past `mainThreadQuietLongestWait` the rule gives
/// way, but a finger still on the window never does: the work then runs as it lifts.
@MainActor
struct QuietMoment {
    /// A finger is on the window now.
    var fingerIsDown: () -> Bool
    /// Calls its argument once no finger is on the window.
    var whenFingerLifts: (@escaping () -> Void) -> Void
    var isQuiet: () -> Bool = { MainThreadQuiet.isQuiet(afterTouch: FixedChoices.mainThreadQuietAfterTouch) }
    var now: () -> ContinuousClock.Instant = { ContinuousClock.now }
    var longest: Duration = FixedChoices.mainThreadQuietLongestWait
    /// How often a moment that is not quiet yet is looked at again.
    var lookAgain: Duration = .milliseconds(100)

    func run(_ work: @escaping () -> Void) {
        attempt(until: now() + longest, work)
    }

    private func attempt(until deadline: ContinuousClock.Instant, _ work: @escaping () -> Void) {
        if fingerIsDown() {
            whenFingerLifts { attempt(until: deadline, work) }
            return
        }
        guard isQuiet() || now() >= deadline else {
            let seconds = Double(lookAgain.components.seconds) + Double(lookAgain.components.attoseconds) / 1e18
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                MainActor.assumeIsolated { attempt(until: deadline, work) }
            }
            return
        }
        work()
    }
}
#endif
