import BrowserCore
import CoreGraphics
import Testing
@testable import TabGalleryUI

/// The sidebar's split gestures as plain rules (owner, 2026-12-02): where a dragged tab is onto a
/// row rather than between rows, and when a pinch apart separates a split.
@MainActor
@Suite struct SidebarCombineTests {
    private let height: CGFloat = 44

    private func intent(_ y: CGFloat, isDragged: Bool = false, splitsShow: Bool = true, pairs: Bool = true, isHeld: Bool = false)
        -> SidebarDropIntent {
        SidebarCombine.intent(
            y: y, row: 3, rowMinY: 100, rowHeight: height, isDragged: isDragged, splitsShow: splitsShow, pairs: pairs, isHeld: isHeld
        )
    }

    @Test func theMiddleHalfOfARowIsOntoIt() {
        #expect(intent(122) == .combine(row: 3))
        #expect(intent(111) == .combine(row: 3), "the band's top edge")
        #expect(intent(133) == .combine(row: 3), "the band's bottom edge")
        #expect(intent(110) == .between, "the top quarter is the gap above")
        #expect(intent(134) == .between, "the bottom quarter is the gap below")
    }

    @Test func aHeldRowStaysOntoUntilTheFingerLeavesIt() {
        #expect(intent(108, isHeld: true) == .combine(row: 3), "4 pt past the band's top")
        #expect(intent(136, isHeld: true) == .combine(row: 3), "4 pt past its bottom")
        #expect(intent(106, isHeld: true) == .between, "the gap above still reorders")
        #expect(intent(138, isHeld: true) == .between, "and the gap below")
    }

    @Test func aRowThatCantPairRefuses() {
        #expect(intent(122, pairs: false) == .refuse(row: 3))
        #expect(intent(105, pairs: false) == .between, "between rows a split still reorders")
    }

    @Test func noCombineOnItsOwnRowOrWhereNoSplitShows() {
        #expect(intent(122, isDragged: true) == .between)
        #expect(intent(122, splitsShow: false) == .between)
    }

    @Test func thePinchArmsWithHysteresis() {
        let arm = CGFloat(FixedChoices.sidebarSeparateTravel)
        #expect(!SidebarCombine.separateArmed(travel: arm - 1, wasArmed: false))
        #expect(SidebarCombine.separateArmed(travel: arm, wasArmed: false))
        #expect(SidebarCombine.separateArmed(travel: arm - 5, wasArmed: true), "inside the hysteresis it stays armed")
        #expect(!SidebarCombine.separateArmed(travel: arm - 10, wasArmed: true))
        #expect(SidebarCombine.separateArmed(scale: 1.4, wasArmed: false))
        #expect(SidebarCombine.separateArmed(scale: 1.3, wasArmed: true))
        #expect(!SidebarCombine.separateArmed(scale: 1.2, wasArmed: true))
    }

    @Test func theIconsFollowThenRubberBand() {
        let arm = CGFloat(FixedChoices.sidebarSeparateTravel)
        #expect(SidebarCombine.spread(travel: -5) == 0)
        #expect(SidebarCombine.spread(travel: arm / 2) == arm / 2)
        #expect(SidebarCombine.spread(travel: arm + 30) == arm + 10)
    }
}
