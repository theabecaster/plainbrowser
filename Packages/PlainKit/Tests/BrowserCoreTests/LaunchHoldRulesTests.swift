import BrowserCore
import Foundation
import Testing

/// The remembered page's picture never gives way to a blank page (fix-relaunch-white): before, it
/// went after 3 s whatever was under it ("timedOut").
@Suite struct LaunchHoldRulesTests {
    typealias S = LaunchHoldRules.State

    @Test func pastThreeSecondsWithNothingPaintedItHolds() {
        // b91's relaunch: 3 s up, the session back, the load not begun yet (the pill said Reload).
        #expect(LaunchHoldRules.step(S(held: 3.2, restoredFor: 0.5, hasBegun: false, isLoading: false, hasPainted: false)) == .hold)
        // A page that answers after 5 s: still coming.
        #expect(LaunchHoldRules.step(S(held: 6, restoredFor: 5, hasBegun: true, isLoading: true, hasPainted: false)) == .hold)
        // A running load has no limit: at 40 s it is still coming.
        #expect(LaunchHoldRules.step(S(held: 40, restoredFor: 39, hasBegun: true, isLoading: true, hasPainted: false)) == .hold)
        // A live page between its loads (finished, not painted yet): its finish's paint ends it.
        #expect(LaunchHoldRules.step(S(held: 4, restoredFor: 3, hasBegun: true, isLoading: false, hasPainted: false)) == .hold)
        // The session slow to come back.
        #expect(LaunchHoldRules.step(S(held: 8, restoredFor: nil, hasBegun: false, isLoading: false, hasPainted: false)) == .hold)
    }

    @Test func aLoadThatNeverBeginsIsStartedThenGivenUp() {
        let start = FixedChoices.launchHoldStartAfter, limit = FixedChoices.launchHoldNeverStarted
        #expect(LaunchHoldRules.step(S(held: 1, restoredFor: start - 0.1, hasBegun: false, isLoading: false, hasPainted: false)) == .hold)
        #expect(LaunchHoldRules.step(S(held: 3, restoredFor: start, hasBegun: false, isLoading: false, hasPainted: false)) == .startLoad)
        // Asked: it waits for the start, then the error state with Reload.
        #expect(LaunchHoldRules.step(S(held: 4, restoredFor: start + 1, hasBegun: false, isLoading: false, hasPainted: false, askedFor: 1)) == .hold)
        #expect(LaunchHoldRules.step(S(held: 14, restoredFor: start + limit, hasBegun: false, isLoading: false, hasPainted: false, askedFor: limit)) == .drop(.neverStarted))
        // Asked, and it began: no limit any more.
        #expect(LaunchHoldRules.step(S(held: 40, restoredFor: 39, hasBegun: true, isLoading: true, hasPainted: false, askedFor: 37)) == .hold)
        // A session that never comes back.
        #expect(LaunchHoldRules.step(S(held: limit, restoredFor: nil, hasBegun: false, isLoading: false, hasPainted: false)) == .drop(.neverStarted))
    }

    @Test func itLeavesOnPaintOrFailure() {
        #expect(LaunchHoldRules.step(S(held: 0.4, restoredFor: 0.1, hasBegun: true, isLoading: true, hasPainted: true)) == .drop(.painted))
        #expect(LaunchHoldRules.step(S(held: 70, restoredFor: 69, hasBegun: true, isLoading: false, hasPainted: false, failed: true)) == .drop(.failed))
        // Stopped before it painted: the picture stays (eased) with Reload in the bar.
        let stopped = S(held: 2, restoredFor: 1, hasBegun: true, isLoading: false, hasPainted: false, stopped: true)
        #expect(LaunchHoldRules.step(stopped) == .hold)
        #expect(LaunchHoldRules.isEased(stopped))
    }

    @Test func itEasesBackAfterTheFirstMoments() {
        func at(_ held: TimeInterval) -> S { S(held: held, restoredFor: 0, hasBegun: true, isLoading: true, hasPainted: false) }
        #expect(!LaunchHoldRules.isEased(at(2.9)))
        #expect(LaunchHoldRules.isEased(at(3)))
        #expect(LaunchHoldRules.isEased(at(40)))
    }

    /// A load that ended with no paint seen lets the picture go (2026-12-17: the probe missed a
    /// page that had drawn, and the picture, taking every touch, froze it for good).
    @Test func aLoadThatEndedWithNoPaintSeenLetsGo() {
        let after = FixedChoices.launchHoldAfterLoad
        func ended(_ seconds: TimeInterval?, loading: Bool = false, stopped: Bool = false) -> S {
            S(held: 30, restoredFor: 29, hasBegun: true, isLoading: loading, hasPainted: false, stopped: stopped, loadEndedFor: seconds)
        }
        #expect(LaunchHoldRules.step(ended(after - 0.1)) == .hold)
        #expect(LaunchHoldRules.step(ended(after)) == .drop(.loaded))
        #expect(LaunchHoldRules.step(ended(60)) == .drop(.loaded))
        // Still loading: the load ends it (its paint, its failure), not this.
        #expect(LaunchHoldRules.step(ended(nil, loading: true)) == .hold)
        // Stopped by the person: the picture stays, eased, with Reload (a touch ends it).
        #expect(LaunchHoldRules.step(ended(60, stopped: true)) == .hold)
        // Painted or failed come first.
        #expect(LaunchHoldRules.step(S(held: 30, restoredFor: 29, hasBegun: true, isLoading: false, hasPainted: true, loadEndedFor: 60)) == .drop(.painted))
    }
}
