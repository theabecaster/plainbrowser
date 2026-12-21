#if canImport(UIKit)
import BrowserCore
import Foundation
import WebKit
@testable import ShellUI
import Testing
import UIKit

/// The bars' items change only off a press and off an open menu (b86 and b88 full sets, iPhone
/// Duo: the tabs menu's lift dissolved when the bar's items were set again under the finger).
@MainActor @Suite struct BarItemGateTests {
    @Test func offAPressAChangeRunsAtOnce() {
        let gate = Self.gate()
        var runs = 0
        gate.apply(.hidden(.tabs)) { runs += 1 }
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

    /// A change and its undo while held leave nothing to set (a stale value never lands).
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
        // Off the hold, an unchanged value is never set either.
        gate.update(.enabled(.back), current: { enabled }, to: true) { enabled = $0; writes += 1 }
        #expect(writes == 0)
    }

    /// A write that sets off an update while the held changes are applied: the newer change runs
    /// after, never under an older one.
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

    /// A new touch before the scheduled release keeps the hold.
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

    /// A gate whose safety limit never comes during a test: with the whole run's main actor busy
    /// (a 110 s suite beside it in the b98 gate), more than the real 8 s passed between a touch
    /// and its check, and the limit let go early (aSecondFingerKeepsTheHoldUntilTheLastLifts,
    /// FLAKY 2026-12-17). The limit's own test sets its own.
    private static func gate() -> BarItemGate {
        let gate = BarItemGate()
        gate.holdLimitSeconds = 3600
        return gate
    }

    private func nextTurn() async {
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
    }

    /// A press the system cancels is how a context menu's lift starts, and the menu shows as
    /// visible only once lifted: the hold stays for the lift's grace before the first look, so the
    /// bar is never rebuilt under a lifting menu (b100, Duo's vertical bar; investigate-flakes).
    @Test func aCancelledPressKeepsTheHoldThroughTheMenusLift() async {
        let gate = Self.gate()
        // Long enough that two main-queue turns never outlast it on a busy runner.
        gate.menuLiftGraceSeconds = 2
        var looks = 0
        gate.menuIsVisible = { looks += 1; return false }
        var released = false
        var waiter: CheckedContinuation<Void, Never>?
        gate.onRelease = {
            released = true
            waiter?.resume()
            waiter = nil
        }
        var runs = 0
        gate.touchBegan()
        gate.apply(.menu(.tabs)) { runs += 1 }
        gate.touchEnded(cancelled: true)
        await nextTurn()
        #expect(runs == 0 && gate.isHeld, "held while the menu may still be lifting")
        #expect(looks == 0, "no look for a menu before its lift could end")
        if !released { await withCheckedContinuation { waiter = $0 } }
        #expect(runs == 1 && !gate.isHeld, "past the grace with no menu: released")
        #expect(looks == 1)
    }

    /// The lifted menu then shows: the hold lasts until it closes. The menu reports itself visible
    /// only once its lift has ended, after the press's cancel and the next main-queue turns: a
    /// look on the next turn (no grace) would find none and rebuild the bar under it.
    @Test func aMenuThatLiftedAfterACancelKeepsTheHold() async {
        let gate = Self.gate()
        // Long enough that two main-queue turns never outlast it on a busy runner.
        gate.menuLiftGraceSeconds = 2
        gate.menuCheckInterval = 0.01
        var lifted = false
        var menuShows = true
        var looks = 0
        var firstLook: CheckedContinuation<Void, Never>?
        gate.menuIsVisible = {
            looks += 1
            firstLook?.resume()
            firstLook = nil
            return lifted && menuShows
        }
        var released = false
        var waiter: CheckedContinuation<Void, Never>?
        gate.onRelease = {
            released = true
            waiter?.resume()
            waiter = nil
        }
        var runs = 0
        gate.touchBegan()
        gate.apply(.toolbarItems) { runs += 1 }
        gate.touchEnded(cancelled: true)
        await nextTurn()
        // The lift ends within the grace: from now on the menu shows.
        lifted = true
        if looks == 0 { await withCheckedContinuation { firstLook = $0 } }
        #expect(runs == 0 && gate.isHeld, "the lifted menu keeps the hold")
        menuShows = false
        if !released { await withCheckedContinuation { waiter = $0 } }
        #expect(runs == 1 && !gate.isHeld)
    }

    /// A finger lifted (not cancelled) still lets go on the next turn: no grace for a tap.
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
            // The lift's look and two timer looks: the menu was seen open more than once.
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

    /// The cost a touch adds: at its start one walk up the touched view's ancestors (its moves
    /// cost nothing: the watcher has no `touchesMoved`). Measured on a 30-deep chain, deeper than
    /// the bar's real one (about 15).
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

    /// A touch whose end the gate never hears of holds at most `barChangeHoldLimit`, then the bar
    /// is as it would have been anyway.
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
