#if canImport(UIKit)
import BrowserCore
import Foundation
import WebKit
@testable import ShellUI
import Testing
import UIKit

/// Bar items set again under the finger dissolve the tabs menu's lift.
@MainActor @Suite(.timeLimit(.minutes(1))) struct BarItemGateTests {
    @Test func offAPressAChangeRunsAtOnce() {
        let gate = Self.gate()
        var runs = 0
        gate.apply(.enabled(.tabs)) { runs += 1 }
        #expect(runs == 1)
        #expect(gate.pendingCount == 0)
    }

    @Test func underAPressChangesWaitAndTheLastOfEachKindRunsOnceInOrder() async {
        let gate = Self.gate()
        var log: [String] = []
        gate.touchBegan()
        gate.apply(.enabled(.back)) { log.append("back off") }
        gate.apply(.value(.tabs)) { log.append("2 tabs") }
        gate.apply(.enabled(.back)) { log.append("back on") }
        #expect(log.isEmpty)
        #expect(gate.pendingCount == 2)
        gate.touchEnded()
        #expect(log.isEmpty, "the release waits for the pressed control's touch-up")
        await nextTurn()
        #expect(log == ["back on", "2 tabs"])
        #expect(!gate.isHeld)
    }

    /// A stale value never lands.
    @Test func aChangeAndItsUndoWhileHeldSetNothing() async {
        let gate = Self.gate()
        var enabled = true
        var writes = 0
        gate.touchBegan()
        gate.update(.enabled(.back), current: { enabled }, to: false) { enabled = $0; writes += 1 }
        gate.update(.enabled(.back), current: { enabled }, to: true) { enabled = $0; writes += 1 }
        gate.touchEnded()
        await nextTurn()
        #expect(enabled && writes == 0)
        gate.update(.enabled(.back), current: { enabled }, to: true) { enabled = $0; writes += 1 }
        #expect(writes == 0)
    }

    /// The newer change runs after, never under an older one.
    @Test func aChangeSetOffByARelease() async {
        let gate = Self.gate()
        var value = "a"
        gate.touchBegan()
        gate.apply(.value(.tabs)) {
            value = "b"
            gate.apply(.value(.tabs)) { value = "c" }
        }
        gate.touchEnded()
        await nextTurn()
        #expect(value == "c")
        #expect(!gate.isHeld)
    }

    @Test func aNewTouchBeforeTheReleaseKeepsTheHold() async {
        let gate = Self.gate()
        var runs = 0
        var released = 0
        gate.onRelease = { released += 1 }
        gate.touchBegan()
        gate.apply(.toolbarItems) { runs += 1 }
        gate.touchEnded()
        gate.touchBegan()
        await nextTurn()
        #expect(runs == 0 && gate.isHeld)
        gate.touchEnded()
        await nextTurn()
        #expect(runs == 1 && released == 1)
    }

    /// The safety limit never comes during a test: on a busy main actor more than the real 8 s can
    /// pass between a touch and its check. The limit's own test sets its own.
    private static func gate() -> BarItemGate {
        let gate = BarItemGate()
        gate.holdLimitSeconds = 3600
        return gate
    }

    private func nextTurn() async {
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
    }

    /// The menu shows as visible only once lifted, so the hold stays for the lift's grace before
    /// the first look. The test ends the grace itself (`liftGraceForTests`): no clock to race on a
    /// busy runner.
    @Test func aCancelledPressKeepsTheHoldThroughTheMenusLift() async {
        let gate = Self.gate()
        var graceEnds: [@Sendable () -> Void] = []
        gate.liftGraceForTests = { graceEnds.append($0) }
        var looks = 0
        gate.menuIsVisible = { looks += 1; return false }
        var runs = 0
        gate.touchBegan()
        gate.apply(.menu(.tabs)) { runs += 1 }
        gate.touchEnded(cancelled: true)
        await nextTurn()
        #expect(runs == 0 && gate.isHeld, "held while the menu may still be lifting")
        #expect(looks == 0, "no look for a menu before its lift could end")
        #expect(graceEnds.count == 1)
        graceEnds.first?()
        #expect(runs == 1 && !gate.isHeld, "past the grace with no menu: released")
        #expect(looks == 1)
    }

    /// The menu reports itself visible only once its lift has ended: a look on the next turn would
    /// find none and rebuild the bar under it.
    @Test func aMenuThatLiftedAfterACancelKeepsTheHold() async {
        let gate = Self.gate()
        gate.menuCheckInterval = 0.01
        var graceEnds: [@Sendable () -> Void] = []
        gate.liftGraceForTests = { graceEnds.append($0) }
        var lifted = false
        var menuShows = true
        gate.menuIsVisible = { lifted && menuShows }
        var runs = 0
        gate.touchBegan()
        gate.apply(.toolbarItems) { runs += 1 }
        gate.touchEnded(cancelled: true)
        await nextTurn()
        #expect(runs == 0 && gate.isHeld, "held while the menu lifts")
        lifted = true
        graceEnds.first?()
        #expect(runs == 0 && gate.isHeld, "the lifted menu keeps the hold")
        await withCheckedContinuation { done in
            gate.onRelease = { done.resume() }
            menuShows = false
        }
        #expect(runs == 1 && !gate.isHeld)
    }

    /// No grace for a tap.
    @Test func aLiftedPressReleasesWithoutTheGrace() async {
        let gate = Self.gate()
        gate.menuLiftGraceSeconds = 3600
        var runs = 0
        gate.touchBegan()
        gate.apply(.value(.tabs)) { runs += 1 }
        gate.touchEnded()
        await nextTurn()
        #expect(runs == 1 && !gate.isHeld)
    }

    @Test func aSecondFingerKeepsTheHoldUntilTheLastLifts() async {
        let gate = Self.gate()
        var runs = 0
        gate.touchBegan(); gate.touchBegan()
        gate.apply(.toolbarItems) { runs += 1 }
        gate.touchEnded()
        await nextTurn()
        #expect(runs == 0)
        gate.touchEnded()
        await nextTurn()
        #expect(runs == 1)
    }

    @Test func anOpenMenuKeepsTheHoldAfterTheFingerLiftsUntilItCloses() async {
        let gate = Self.gate()
        gate.menuCheckInterval = 0.01
        var menuShows = true
        var looks = 0
        var lookedAgain: CheckedContinuation<Void, Never>?
        gate.menuIsVisible = {
            looks += 1
            if looks == 3 { lookedAgain?.resume(); lookedAgain = nil }
            return menuShows
        }
        var runs = 0
        gate.touchBegan()
        gate.apply(.menu(.tabs)) { runs += 1 }
        await withCheckedContinuation { done in
            lookedAgain = done
            gate.touchEnded()
        }
        #expect(runs == 0, "applied under an open menu")
        #expect(gate.isHeld)
        await withCheckedContinuation { done in
            gate.onRelease = { done.resume() }
            menuShows = false
        }
        #expect(runs == 1)
        #expect(!gate.isHeld)
    }

    @Test func leavingTheFrontLetsGoAtOnce() {
        let gate = Self.gate()
        gate.menuIsVisible = { true }
        var reset = false
        gate.resetWatchers = { reset = true }
        var runs = 0
        gate.touchBegan()
        gate.apply(.buttonMenu(.tabs)) { runs += 1 }
        gate.appLeftFront()
        #expect(runs == 1 && reset)
        #expect(!gate.isHeld)
        gate.apply(.buttonMenu(.tabs)) { runs += 1 }
        #expect(runs == 2)
    }

    /// One walk up the touched view's ancestors; its moves cost nothing. A 30-deep chain is deeper
    /// than the bar's real one (about 15).
    @Test func aTouchsStartCostsMicroseconds() {
        var leaf = UIView()
        let root = leaf
        for _ in 0..<30 { let next = UIView(); leaf.addSubview(next); leaf = next }
        let rounds = 20_000
        let start = ContinuousClock.now
        var onPage = 0
        for _ in 0..<rounds where BarItemGate.isOnPage(leaf) { onPage += 1 }
        let each = (ContinuousClock.now - start) / rounds
        print("BarItemGate.isOnPage, 30 deep: \(each) per touch start")
        #expect(onPage == 0)
        #expect(each < .microseconds(20), "a touch's start costs \(each)")
        _ = root
    }

    /// The hold lasts at most `barChangeHoldLimit`.
    @Test func aMissedEndLetsGoAtTheLimit() async {
        let gate = Self.gate()
        gate.holdLimitSeconds = 0.05
        gate.menuIsVisible = { true }
        var runs = 0
        gate.touchBegan()
        gate.apply(.toolbarItems) { runs += 1 }
        #expect(runs == 0)
        await withCheckedContinuation { done in gate.onRelease = { done.resume() } }
        #expect(runs == 1 && !gate.isHeld)
    }
}
#endif
