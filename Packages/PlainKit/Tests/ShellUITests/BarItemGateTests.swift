#if canImport(UIKit)
import Foundation
@testable import ShellUI
import Testing
import UIKit

/// The bars' items change only off a press and off an open menu (b86 and b88 full sets, iPhone
/// Duo: the tabs menu's lift dissolved when the bar's items were set again under the finger).
@MainActor @Suite struct BarItemGateTests {
    @Test func offAPressAChangeRunsAtOnce() {
        let gate = BarItemGate()
        var runs = 0
        gate.apply(.hidden(.tabs)) { runs += 1 }
        #expect(runs == 1)
        #expect(gate.pendingCount == 0)
    }

    @Test func underAPressChangesWaitAndTheLastOfEachKindRunsOnceInOrder() {
        let gate = BarItemGate()
        var log: [String] = []
        gate.touchBegan()
        gate.apply(.enabled(.back)) { log.append("back off") }
        gate.apply(.value(.tabs)) { log.append("2 tabs") }
        gate.apply(.enabled(.back)) { log.append("back on") }
        #expect(log.isEmpty)
        #expect(gate.pendingCount == 2)
        gate.touchEnded()
        #expect(log == ["back on", "2 tabs"])
        #expect(!gate.isHeld)
    }

    @Test func aSecondFingerKeepsTheHoldUntilTheLastLifts() {
        let gate = BarItemGate()
        var runs = 0
        gate.touchBegan(); gate.touchBegan()
        gate.apply(.toolbarItems) { runs += 1 }
        gate.touchEnded()
        #expect(runs == 0)
        gate.touchEnded()
        #expect(runs == 1)
    }

    @Test func anOpenMenuKeepsTheHoldAfterTheFingerLiftsUntilItCloses() async throws {
        let gate = BarItemGate()
        var menuShows = true
        gate.menuIsVisible = { menuShows }
        var runs = 0
        gate.touchBegan()
        gate.apply(.menu(.tabs)) { runs += 1 }
        gate.touchEnded()
        try await Task.sleep(for: .milliseconds(450))
        #expect(runs == 0, "applied under an open menu")
        menuShows = false
        let deadline = ContinuousClock.now + .seconds(3)
        while runs == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(runs == 1)
        #expect(!gate.isHeld)
    }

    @Test func leavingTheFrontLetsGoAtOnce() {
        let gate = BarItemGate()
        gate.menuIsVisible = { true }
        var runs = 0
        gate.touchBegan()
        gate.apply(.buttonMenu(.tabs)) { runs += 1 }
        gate.appLeftFront()
        #expect(runs == 1)
        #expect(!gate.isHeld)
        gate.apply(.buttonMenu(.tabs)) { runs += 1 }
        #expect(runs == 2)
    }
}
#endif
