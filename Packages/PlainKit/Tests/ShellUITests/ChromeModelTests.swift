import BrowserCore
import CoreGraphics
import Foundation
@testable import ShellUI
import Testing

@MainActor
struct ChromeGeometryTests {
    // iPhone 17: 874 pt tall, 34 pt home indicator.
    let phone = ChromeGeometry(viewHeight: 874, safeBottom: 34, hasButtonBar: true)
    // iPhone SE: no home indicator.
    let se = ChromeGeometry(viewHeight: 667, safeBottom: 0, hasButtonBar: true)
    // Duo outer screen: buttons in the vertical bar, only the pill at the bottom.
    let duo = ChromeGeometry(viewHeight: 678, safeBottom: 34, hasButtonBar: false)

    @Test func restsAboveTheHomeIndicatorOrAMarginAboveAPlainEdge() {
        #expect(phone.restBottom == 840)
        #expect(se.restBottom == 659)
        #expect(duo.restBottom == 644)
    }

    @Test func pillSitsOnTheButtonBarOnlyWhenThereIsOne() {
        #expect(phone.pillRestBottom == 786)
        #expect(duo.pillRestBottom == duo.restBottom)
    }

    /// The phone bar keeps a band above its pill for the grabber: the page's expanded inset
    /// covers it (the grabber's zone is never live page), and nothing else moves: the pill's
    /// place, its collapse and the collapsed inset are the same with the band and without.
    @Test func thePhoneBarsGrabberBandIsInsideTheExpandedInsetAndMovesNothingElse() {
        let band = CGFloat(FixedChoices.phoneBarGrabberBand)
        for height in [874, 667, 956] as [CGFloat] {
            let plain = ChromeGeometry(viewHeight: height, safeBottom: height == 667 ? 0 : 34, hasButtonBar: false)
            var banded = plain
            banded.topBand = band
            let bottom = height
            #expect(banded.expandedInset(pageBottom: bottom) == plain.expandedInset(pageBottom: bottom) + band)
            #expect(banded.expandedTop == banded.pillRestBottom - ChromeGeometry.pillHeight - band)
            #expect(banded.collapsedInset(pageBottom: bottom) == plain.collapsedInset(pageBottom: bottom))
            #expect(banded.pillRestBottom == plain.pillRestBottom)
            for progress in [0, 0.2, 1.0 / 3, 0.7, 1, 1.5, 2] as [CGFloat] {
                #expect(banded.pillTransform(progress: progress) == plain.pillTransform(progress: progress))
            }
        }
    }

    @Test func expandedPillHasNoTransform() {
        let move = phone.pillTransform(progress: 0)
        #expect(move.translationY == 0)
        #expect(move.scale == 1)
    }

    @Test func collapsedPillEndsAtTheCollapsedBottom() {
        for geometry in [phone, se, duo] {
            let move = geometry.pillTransform(progress: 1)
            let restCenter = geometry.pillRestBottom - ChromeGeometry.pillHeight / 2
            let bottom = restCenter + move.translationY + ChromeGeometry.pillHeight * move.scale / 2
            #expect(abs(bottom - geometry.collapsedBottom) < 0.001)
            #expect(move.scale == ChromeGeometry.compactScale)
        }
    }

    // The phone bar on an iPhone 17 upright: a 370 pt row 16 pt in, Back's capsule and the gap
    // (50 pt) before the pill, Tabs and More and the gap (94 pt) after it.
    private func phoneBarPill(_ progress: CGFloat, rest: CGFloat = 226, row: CGFloat = 370, restMidX: CGFloat = 179)
        -> (left: CGFloat, right: CGFloat, centring: CGFloat, outset: CGFloat)
    {
        let scale = phone.pillTransform(progress: progress).scale
        let place = ChromeGeometry.phoneBarPill(
            widening: ChromeGeometry.phoneBarWidening(progress: progress), scale: scale,
            restWidth: rest, rowWidth: row, restMidX: restMidX, rowMidX: 201
        )
        let half = (rest / 2 + place.outset) * scale
        let mid = restMidX + place.centring
        return (mid - half, mid + half, place.centring, place.outset)
    }

    @Test func phoneBarPillRestsUntouchedAndEndsAcrossTheRow() {
        let rest = phoneBarPill(0)
        #expect(rest.centring == 0 && rest.outset == 0)
        let pill = phoneBarPill(1)
        // The small pill spans the row at the compact scale, about the row's centre.
        #expect(abs((pill.right - pill.left) - 370 * ChromeGeometry.compactScale) < 0.001)
        #expect(abs((pill.left + pill.right) / 2 - 201) < 0.001)
        // Past the pill (hiding) it stays as it is.
        #expect(phoneBarPill(1.5).outset == pill.outset)
    }

    @Test func phoneBarPillHoldsItsPlaceWhileTheCapsulesShow() {
        // The capsules are in sight below `phoneBarCapsulesGone`: the drawn pill keeps the place
        // it had between them, so it never lies over one, and never shrinks first to grow later.
        var p: CGFloat = 0
        while p < ChromeGeometry.phoneBarCapsulesGone {
            let pill = phoneBarPill(p)
            #expect(abs(pill.left - 66) < 0.001 && abs(pill.right - 292) < 0.001, "at \(p)")
            #expect(ChromeGeometry.phoneBarCapsulesAlpha(progress: p) > 0)
            p += 0.01
        }
        #expect(ChromeGeometry.phoneBarCapsulesAlpha(progress: ChromeGeometry.phoneBarCapsulesGone) == 0)
    }

    @Test func phoneBarPillWidthMovesOneWayAndNeverSteps() {
        for (rest, row, restMidX) in [(CGFloat(226), CGFloat(370), CGFloat(179)), (520, 640, 300), (180, 343, 170)] {
            let grows = row * ChromeGeometry.compactScale >= rest
            var last = phoneBarPill(0, rest: rest, row: row, restMidX: restMidX)
            for step in 1...1000 {
                let pill = phoneBarPill(CGFloat(step) / 1000, rest: rest, row: row, restMidX: restMidX)
                let width = pill.right - pill.left, lastWidth = last.right - last.left
                // One way only: wider all along where the row is wider, else narrower all along.
                #expect(grows ? width >= lastWidth - 0.0001 : width <= lastWidth + 0.0001)
                // A thousandth of the collapse (0.06 pt of scroll) moves an edge well under a point.
                #expect(abs(pill.left - last.left) < 0.5 && abs(pill.right - last.right) < 0.5)
                last = pill
            }
        }
    }

    /// The finger's widening keeps the pill's edges at most about three times the finger's pace:
    /// on the iPhone 17 the right edge travels 90 pt while the finger travels the last two
    /// thirds of the 56 pt collapse (it was all in the last 40% before, up to 6.4 times the
    /// finger: 30 pt a frame on a slow drag).
    @Test func phoneBarPillEdgesKeepCloseToTheFinger() {
        // The simulator's iPhone 17: the pill 190 pt wide about x 157, the row 378 pt.
        func pill(_ p: CGFloat) -> (left: CGFloat, right: CGFloat, centring: CGFloat, outset: CGFloat) {
            phoneBarPill(p, rest: 190, row: 378, restMidX: 157)
        }
        let distance = CGFloat(FixedChoices.chromeCollapseDistance)
        #expect(abs(pill(1).right - pill(0).right - 90.75) < 0.01)
        var last = pill(0)
        var fastest: CGFloat = 0
        for step in 1...2000 {
            let p = CGFloat(step) / 2000
            let pill = pill(p)
            let scroll = distance / 2000
            fastest = max(fastest, abs(pill.right - last.right) / scroll, abs(pill.left - last.left) / scroll)
            last = pill
        }
        #expect(fastest < 3.2, "fastest edge \(fastest) pt per point of scroll")
    }

    @Test func trapezoidIsSmoothAndEndsAtItsEnds() {
        #expect(ChromeGeometry.trapezoid(0, ends: 1.0 / 6.0) == 0)
        #expect(abs(ChromeGeometry.trapezoid(1, ends: 1.0 / 6.0) - 1) < 0.000001)
        var last: CGFloat = 0
        var lastSlope: CGFloat = 0
        for step in 1...1000 {
            let t = CGFloat(step) / 1000
            let value = ChromeGeometry.trapezoid(t, ends: 1.0 / 6.0)
            let slope = (value - last) * 1000
            #expect(value >= last)
            // Its speed never jumps, and peaks at 1.2.
            #expect(abs(slope - lastSlope) < 0.02 || step == 1)
            #expect(slope <= 1.2 + 0.001)
            last = value
            lastSlope = slope
        }
    }

    @Test func collapsedPillClearsTheHomeIndicator() {
        #expect(phone.collapsedBottom == 856)
        #expect(se.collapsedBottom == se.restBottom)
    }

    @Test func collapsedInsetIsTheCollapsedChromeAndSmallerThanTheExpanded() {
        for geometry in [phone, se, duo] {
            let collapsed = geometry.collapsedInset(pageBottom: geometry.viewHeight)
            let expanded = geometry.expandedInset(pageBottom: geometry.viewHeight)
            #expect(collapsed == geometry.viewHeight - geometry.collapsedTop)
            #expect(expanded > collapsed)
        }
    }

    @Test func obscuredInsetFollowsTheRestingBar() {
        for geometry in [phone, se, duo] {
            let bottom = geometry.viewHeight
            // Expanded, the inset reaches the pill's top: nothing under the bar is hidden.
            #expect(geometry.obscuredInset(pageBottom: bottom, rest: .expanded) == bottom - geometry.expandedTop)
            #expect(geometry.obscuredInset(pageBottom: bottom, rest: .pill) == geometry.collapsedInset(pageBottom: bottom))
            #expect(geometry.obscuredInset(pageBottom: bottom, rest: .hidden) == geometry.hiddenInset(pageBottom: bottom))
        }
        // iPhone 17: the expanded pill and bar cover 136 pt of the page, the collapsed pill 54 pt,
        // the hidden bar only the home-indicator zone.
        #expect(phone.obscuredInset(pageBottom: 874, rest: .expanded) == 136)
        #expect(phone.obscuredInset(pageBottom: 874, rest: .pill) == 54)
        #expect(phone.obscuredInset(pageBottom: 874, rest: .hidden) == 34)
        // No home indicator: a 16 pt edge strip.
        #expect(se.obscuredInset(pageBottom: 667, rest: .hidden) == 16)
    }

    @Test func hiddenInsetIsTheSmallestAndTheViewportSpansHiddenToExpanded() {
        for geometry in [phone, se, duo] {
            let bottom = geometry.viewHeight
            let hidden = geometry.hiddenInset(pageBottom: bottom)
            #expect(hidden < geometry.collapsedInset(pageBottom: bottom))
            #expect(hidden < geometry.expandedInset(pageBottom: bottom))
        }
    }

    @Test func hiddenPillSinksPastTheEdgeAndFades() {
        for geometry in [phone, se, duo] {
            let move = geometry.pillTransform(progress: 2)
            let restCenter = geometry.pillRestBottom - ChromeGeometry.pillHeight / 2
            let top = restCenter + move.translationY - ChromeGeometry.pillHeight * move.scale / 2
            #expect(abs(top - geometry.viewHeight - ChromeGeometry.hiddenClearance) < 0.001)
            // Off screen well before the spring's tail: by 85% of the way.
            let early = geometry.pillTransform(progress: 1.85)
            #expect(restCenter + early.translationY - ChromeGeometry.pillHeight * early.scale / 2 > geometry.viewHeight)
            #expect(move.scale == ChromeGeometry.compactScale)
        }
        #expect(ChromeGeometry.pillAlpha(progress: 1) == 1)
        #expect(ChromeGeometry.pillAlpha(progress: 1.5) == 0.5)
        #expect(ChromeGeometry.pillAlpha(progress: 2) == 0)
        #expect(ChromeGeometry.pillAlpha(progress: 0) == 1)
    }

    @Test func glassMergesOnlyBelowTheRestingGap() {
        #expect(ChromeGeometry.glassMergeSpacing < ChromeGeometry.gap)
    }

    @Test func buttonBarLeavesPastTheEdgeAndFadesFirst() {
        #expect(phone.barTranslation(progress: 0) == 0)
        #expect(phone.barTranslation(progress: 1) == 82)
        #expect(ChromeGeometry.barAlpha(progress: 0) == 1)
        #expect(ChromeGeometry.barAlpha(progress: 0.6) == 0)
        #expect(ChromeGeometry.barAlpha(progress: 1) == 0)
    }
}

@MainActor
struct ChromeCollapseTests {
    @Test func followsTheScrollOneToOne() {
        var collapse = ChromeCollapse(distance: 50)
        collapse.scrolled(to: 100, top: 0, bottom: 1000)
        #expect(collapse.progress == 0)
        collapse.scrolled(to: 125, top: 0, bottom: 1000)
        #expect(collapse.progress == 0.5)
        collapse.scrolled(to: 200, top: 0, bottom: 1000)
        #expect(collapse.progress == 1)
        collapse.scrolled(to: 175, top: 0, bottom: 1000)
        #expect(collapse.progress == 0.5)
    }

    @Test func atTheTopTheBarIsAlwaysOut() {
        var collapse = ChromeCollapse(distance: 50)
        collapse.settle(at: 1)
        collapse.scrolled(to: -30, top: 0, bottom: 1000)
        #expect(collapse.progress == 0)
    }

    @Test func theBottomRubberBandDoesNotBringTheBarBack() {
        var collapse = ChromeCollapse(distance: 50)
        collapse.settle(at: 1)
        collapse.scrolled(to: 1040, top: 0, bottom: 1000)
        collapse.scrolled(to: 1000, top: 0, bottom: 1000)
        collapse.scrolled(to: 1020, top: 0, bottom: 1000)
        #expect(collapse.progress == 1)
    }

    @Test func aFreshDragDoesNotJumpFromTheLastOffset() {
        var collapse = ChromeCollapse(distance: 50)
        collapse.scrolled(to: 100, top: 0, bottom: 1000)
        collapse.resetTracking()
        collapse.scrolled(to: 600, top: 0, bottom: 1000)
        #expect(collapse.progress == 0)
    }

    @Test func settlesAtTheNearerEndUnlessFlicked() {
        var collapse = ChromeCollapse(distance: 50)
        collapse.scrolled(to: 100, top: 0, bottom: 1000)
        collapse.scrolled(to: 120, top: 0, bottom: 1000)
        #expect(collapse.isMidway)
        #expect(collapse.settleTarget() == .expanded)
        #expect(collapse.settleTarget(velocity: 1) == .pill)
        collapse.scrolled(to: 140, top: 0, bottom: 1000)
        #expect(collapse.settleTarget() == .pill)
        #expect(collapse.settleTarget(velocity: -1) == .expanded)
    }
}

@MainActor
struct ChromeHideTests {
    /// A collapse that has reached the pill, on a 5000 pt page.
    private func atThePill() -> ChromeCollapse {
        var collapse = ChromeCollapse(distance: 50, hideDistance: 100)
        collapse.scrolled(to: 100, top: 0, bottom: 5000, canHide: true)
        collapse.scrolled(to: 150, top: 0, bottom: 5000, canHide: true)
        #expect(collapse.progress == 1)
        return collapse
    }

    @Test func keepScrollingPastThePillHides() {
        var collapse = atThePill()
        #expect(collapse.scrolled(to: 200, top: 0, bottom: 5000, canHide: true) == .none)
        #expect(collapse.scrolled(to: 250, top: 0, bottom: 5000, canHide: true) == .hide)
    }

    @Test func hidingAddsUpOverSeveralDrags() {
        var collapse = atThePill()
        collapse.settle(at: 1)
        collapse.scrolled(to: 150, top: 0, bottom: 5000, canHide: true)
        #expect(collapse.scrolled(to: 220, top: 0, bottom: 5000, canHide: true) == .none)
        collapse.resetTracking()
        collapse.scrolled(to: 220, top: 0, bottom: 5000, canHide: true)
        #expect(collapse.scrolled(to: 260, top: 0, bottom: 5000, canHide: true) == .hide)
    }

    @Test func neverHidesWhenTheStateOrPageSaysNo() {
        var collapse = atThePill()
        #expect(collapse.scrolled(to: 600, top: 0, bottom: 5000, canHide: false) == .none)
        #expect(collapse.progress == 1)
    }

    @Test func aCoastAtThePillHidesToo() {
        var collapse = atThePill()
        collapse.head(to: .pill)
        collapse.scrolled(to: 200, top: 0, bottom: 5000, tracking: false, snapping: true, canHide: true)
        #expect(collapse.scrolled(to: 260, top: 0, bottom: 5000, tracking: false, canHide: true) == .hide)
    }

    @Test func aDeliberateMoveUpBringsAHiddenBarBackAndJitterDoesNot() {
        var collapse = atThePill()
        collapse.settle(at: 2)
        #expect(collapse.rest == .hidden)
        collapse.scrolled(to: 1000, top: 0, bottom: 5000)
        #expect(collapse.scrolled(to: 990, top: 0, bottom: 5000) == .none)
        #expect(collapse.scrolled(to: 995, top: 0, bottom: 5000) == .none)
        // The move down at 995 started the count again: 15, then 20 pt up is not enough.
        #expect(collapse.scrolled(to: 980, top: 0, bottom: 5000) == .none)
        #expect(collapse.scrolled(to: 975, top: 0, bottom: 5000) == .none)
        #expect(collapse.scrolled(to: 970, top: 0, bottom: 5000) == .reveal)
        #expect(collapse.progress == 2)
    }

    @Test func aFastMoveUpBringsItBackSooner() {
        var collapse = atThePill()
        collapse.settle(at: 2)
        collapse.scrolled(to: 1000, top: 0, bottom: 5000)
        #expect(collapse.scrolled(to: 995, top: 0, bottom: 5000, velocity: -1) == .none)
        #expect(collapse.scrolled(to: 990, top: 0, bottom: 5000, velocity: -1) == .reveal)
    }

    @Test func aHiddenBarStaysHiddenWhileCoasting() {
        var collapse = atThePill()
        collapse.settle(at: 2)
        collapse.scrolled(to: 1000, top: 0, bottom: 5000, tracking: false)
        #expect(collapse.scrolled(to: 900, top: 0, bottom: 5000, tracking: false) == .none)
    }

    @Test func theTopAndThePageEndBringItBack() {
        var collapse = atThePill()
        collapse.settle(at: 2)
        collapse.scrolled(to: 30, top: 0, bottom: 5000, tracking: false)
        #expect(collapse.scrolled(to: 0, top: 0, bottom: 5000, tracking: false) == .reveal)

        var atEnd = atThePill()
        atEnd.settle(at: 2)
        atEnd.scrolled(to: 4800, top: 0, bottom: 5000, pageEnd: 4966, tracking: false)
        #expect(atEnd.scrolled(to: 4970, top: 0, bottom: 5000, pageEnd: 4966, tracking: false) == .reveal)
    }

    @Test func nearThePageEndTheBarNeitherCollapsesNorHides() {
        var collapse = ChromeCollapse(distance: 50, hideDistance: 100)
        collapse.scrolled(to: 4900, top: 0, bottom: 5000, pageEnd: 4930, canHide: true)
        #expect(collapse.scrolled(to: 4920, top: 0, bottom: 5000, pageEnd: 4930, canHide: true) == .none)
        #expect(collapse.progress == 0)
        // The expanded bar arriving at the end stays as it is.
        #expect(collapse.scrolled(to: 4940, top: 0, bottom: 5000, pageEnd: 4930, canHide: true) == .none)
    }

    @Test func aRevealEndsTheHideTravel() {
        var collapse = atThePill()
        collapse.scrolled(to: 230, top: 0, bottom: 5000, canHide: true)
        collapse.head(to: .expanded)
        #expect(collapse.downTravel == 0)
    }

    @Test func aFlickPastTheHideTravelGoesStraightToHidden() {
        var collapse = ChromeCollapse(distance: 50, hideDistance: 100)
        collapse.scrolled(to: 100, top: 0, bottom: 5000)
        collapse.scrolled(to: 130, top: 0, bottom: 5000)
        #expect(collapse.settleTarget(velocity: 2, coast: 400, canHide: true) == .hidden)
        #expect(collapse.settleTarget(velocity: 2, coast: 400, canHide: false) == .pill)
        #expect(collapse.settleTarget(velocity: 2, coast: 400, canHide: true, coastReachesEnd: true) == .pill)
        // A flick against the end, where the bar is out, keeps it out.
        #expect(collapse.settleTarget(velocity: 2, coast: 0, canHide: true, coastReachesEnd: true, atEnd: true) == .expanded)
        #expect(collapse.settleTarget(velocity: 0.5, coast: 60, canHide: true) == .pill)
    }

    @Test func aReleaseWhileHiddenStaysHiddenUnlessFlickedUp() {
        var collapse = atThePill()
        collapse.settle(at: 2)
        #expect(collapse.settleTarget(velocity: 0) == .hidden)
        #expect(collapse.settleTarget(velocity: 1) == .hidden)
        #expect(collapse.settleTarget(velocity: -1) == .expanded)
    }

    @Test func restsFromProgress() {
        #expect(ChromeRest(progress: 0) == .expanded)
        #expect(ChromeRest(progress: 0.7) == .expanded)
        #expect(ChromeRest(progress: 1) == .pill)
        #expect(ChromeRest(progress: 2) == .hidden)
    }
}

@MainActor
struct ToolbarSnapTests {
    @Test func snapKeepsTheSpeedTheBarHadUnderTheFinger() {
        var collapse = ChromeCollapse(distance: 50)
        collapse.scrolled(to: 100, top: 0, bottom: 1000)
        collapse.scrolled(to: 125, top: 0, bottom: 1000)
        // 0.2 pt/ms over a 50 pt collapse is 4 progress per second.
        #expect(collapse.snapVelocity(scrollVelocity: 0.2, toward: 1) == 4)
        #expect(collapse.snapVelocity(scrollVelocity: -0.2, toward: 0) == -4)
    }

    @Test func snapVelocityIsCappedAndNeverAwayFromTheTarget() {
        var collapse = ChromeCollapse(distance: 50)
        collapse.scrolled(to: 100, top: 0, bottom: 1000)
        collapse.scrolled(to: 125, top: 0, bottom: 1000)
        #expect(collapse.snapVelocity(scrollVelocity: 5, toward: 1) == ChromeCollapse.maxSnapVelocity)
        #expect(collapse.snapVelocity(scrollVelocity: 0.1, toward: 0) == 0)
    }
}

@MainActor
struct PageInsetStateTests {
    @Test func startsExpandedAndFollowsEachRest() {
        var inset = PageInsetState()
        #expect(inset.rest == .expanded)
        inset.barRested(.pill)
        #expect(inset.applyIfSettled(offset: 300, top: 0, bottom: 2000) == true)
        #expect(inset.rest == .pill)
        inset.barRested(.pill)
        #expect(inset.pending == nil)
        #expect(inset.applyIfSettled(offset: 300, top: 0, bottom: 2000) == false)
    }

    @Test func waitsWhileThePageBouncesPastAnEdge() {
        var inset = PageInsetState()
        inset.barRested(.pill)
        #expect(inset.applyIfSettled(offset: -40, top: 0, bottom: 2000) == false)
        #expect(inset.applyIfSettled(offset: 2030, top: 0, bottom: 2000) == false)
        #expect(inset.rest == .expanded)
        #expect(inset.applyIfSettled(offset: 0, top: 0, bottom: 2000) == true)
        #expect(inset.rest == .pill)
    }

    @Test func aNewMoveDropsAChangeThatWaitedForABounce() {
        var inset = PageInsetState()
        inset.barRested(.pill)
        #expect(inset.applyIfSettled(offset: 2030, top: 0, bottom: 2000) == false)
        inset.barMoved()
        #expect(inset.applyIfSettled(offset: 1990, top: 0, bottom: 2000) == false)
        #expect(inset.rest == .expanded)
    }

    @Test func followsTheHiddenRestToo() {
        var inset = PageInsetState()
        inset.barRested(.hidden)
        #expect(inset.applyIfSettled(offset: 300, top: 0, bottom: 2000) == true)
        #expect(inset.rest == .hidden)
        inset.barRested(.expanded)
        #expect(inset.applyIfSettled(offset: 300, top: 0, bottom: 2000) == true)
        #expect(inset.rest == .expanded)
    }

    @Test func aShortPageRestsAtItsTop() {
        var inset = PageInsetState()
        inset.barRested(.pill)
        #expect(inset.applyIfSettled(offset: 0, top: 0, bottom: -300) == true)
    }

    /// A reveal moves the inset as the bar starts back, so a fixed footer rises with the bar; a
    /// hide waits for the bar to rest.
    @Test func aRevealMovesTheInsetAtItsStartAHideAtItsEnd() {
        var inset = PageInsetState()
        inset.barHeading(to: .hidden)
        #expect(inset.pending == nil, "a hide waits for the rest")
        inset.barRested(.hidden)
        #expect(inset.applyIfSettled(offset: 300, top: 0, bottom: 2000) == true)
        inset.barHeading(to: .expanded)
        #expect(inset.pending == .expanded, "a reveal applies now")
        #expect(inset.applyIfSettled(offset: 300, top: 0, bottom: 2000) == true)
        #expect(inset.rest == .expanded)
        inset.barRested(.expanded)
        #expect(inset.pending == nil, "nothing left for the rest")
        // The pill back to expanded is a reveal too; hidden to the pill grows the inset as well.
        inset.barRested(.pill)
        _ = inset.applyIfSettled(offset: 300, top: 0, bottom: 2000)
        inset.barHeading(to: .expanded)
        #expect(inset.pending == .expanded)
    }

    @Test func aRevealStillWaitsForABounce() {
        var inset = PageInsetState()
        inset.barRested(.hidden)
        _ = inset.applyIfSettled(offset: 300, top: 0, bottom: 2000)
        inset.barHeading(to: .expanded)
        #expect(inset.applyIfSettled(offset: 2040, top: 0, bottom: 2000) == false)
        #expect(inset.rest == .hidden)
        #expect(inset.applyIfSettled(offset: 1990, top: 0, bottom: 2000) == true)
        #expect(inset.rest == .expanded)
    }

    @Test func aHideThatTurnsAroundDropsAWaitingReveal() {
        var inset = PageInsetState()
        inset.barRested(.hidden)
        _ = inset.applyIfSettled(offset: 300, top: 0, bottom: 2000)
        inset.barHeading(to: .expanded)
        #expect(inset.applyIfSettled(offset: -30, top: 0, bottom: 2000) == false)
        inset.barHeading(to: .hidden)
        #expect(inset.pending == nil)
        #expect(inset.applyIfSettled(offset: 0, top: 0, bottom: 2000) == false)
        #expect(inset.rest == .hidden)
    }

    @Test func aRestBackToTheShownStateCancelsTheWait() {
        var inset = PageInsetState()
        inset.barRested(.pill)
        #expect(inset.applyIfSettled(offset: -40, top: 0, bottom: 2000) == false)
        inset.barRested(.expanded)
        #expect(inset.pending == nil)
        #expect(inset.applyIfSettled(offset: 0, top: 0, bottom: 2000) == false)
        #expect(inset.rest == .expanded)
    }
}

@MainActor
struct PullToRefreshTests {
    @Test func armsAtEightyPointsOnceAndDisarmsBelow() {
        var tracker = PullToRefreshTracker()
        #expect(tracker.pulled(40) == nil)
        #expect(tracker.pulled(79.9) == nil)
        #expect(tracker.pulled(80) == .armed)
        #expect(tracker.pulled(120) == nil)
        // Hysteresis: just under the line stays armed, 10 pt under disarms.
        #expect(tracker.pulled(75) == nil)
        #expect(tracker.pulled(60) == .disarmed)
        #expect(tracker.isArmed == false)
    }

    @Test func releaseRefreshesOnlyWhenArmed() {
        var tracker = PullToRefreshTracker()
        _ = tracker.pulled(50)
        #expect(tracker.released() == false)
        _ = tracker.pulled(90)
        #expect(tracker.released() == true)
        #expect(tracker.isArmed == false)
        #expect(tracker.released() == false)
    }
}

/// Try Again that fails again: the warning once, when the retried load ends (haptics plan, §4.7).
@MainActor
struct RetryWatchTests {
    let tab = UUID()
    let page = URL(string: "http://127.0.0.1:9/nothing")!

    @Test func warnsOnceWhenTheRetriedLoadFailsAgain() {
        var watch = RetryWatch()
        #expect(watch.update(tab: tab, isLoading: false, isFailed: true, failures: 1, failedAddress: page) == false, "no Try Again yet")
        watch.begin(tab, address: page, failures: 1)
        #expect(watch.update(tab: tab, isLoading: false, isFailed: true, failures: 1, failedAddress: page) == false,
                "the old failure, before the load starts")
        #expect(watch.update(tab: tab, isLoading: true, isFailed: false, failures: 1, failedAddress: nil) == false)
        #expect(watch.update(tab: tab, isLoading: false, isFailed: true, failures: 2, failedAddress: page) == true)
        #expect(watch.tab == nil)
        #expect(watch.update(tab: tab, isLoading: false, isFailed: true, failures: 3, failedAddress: page) == false, "once")
    }

    @Test func aFailureSeenWithoutItsLoadStillCounts() {
        var watch = RetryWatch()
        watch.begin(tab, address: page, failures: 1)
        #expect(watch.update(tab: tab, isLoading: false, isFailed: true, failures: 2, failedAddress: page) == true)
    }

    @Test func aRetryThatLoadsIsSilent() {
        var watch = RetryWatch()
        watch.begin(tab, address: page, failures: 1)
        _ = watch.update(tab: tab, isLoading: true, isFailed: false, failures: 1, failedAddress: nil)
        #expect(watch.update(tab: tab, isLoading: false, isFailed: false, failures: 1, failedAddress: nil) == false)
        #expect(watch.tab == nil, "the load ended: the watch with it")
        #expect(watch.update(tab: tab, isLoading: false, isFailed: true, failures: 2, failedAddress: page) == false, "a later failure")
    }

    @Test func aSuccessSeenWithoutItsLoadEndsTheWatch() {
        var watch = RetryWatch()
        watch.begin(tab, address: page, failures: 1)
        #expect(watch.update(tab: tab, isLoading: false, isFailed: false, failures: 1, failedAddress: nil) == false)
        #expect(watch.tab == nil, "the error page went: it loaded")
        #expect(watch.update(tab: tab, isLoading: false, isFailed: true, failures: 2, failedAddress: page) == false,
                "a later failure")
    }

    @Test func anotherAddressFailingIsNotTheRetry() {
        var watch = RetryWatch()
        watch.begin(tab, address: page, failures: 1)
        let typed = URL(string: "http://127.0.0.1:9/other")!
        #expect(watch.update(tab: tab, isLoading: false, isFailed: true, failures: 2, failedAddress: typed) == false)
        #expect(watch.tab == nil)
    }

    @Test func anotherTabOnScreenEndsTheWatch() {
        var watch = RetryWatch()
        watch.begin(tab, address: page, failures: 1)
        _ = watch.update(tab: tab, isLoading: true, isFailed: false, failures: 1, failedAddress: nil)
        #expect(watch.update(tab: UUID(), isLoading: false, isFailed: false, failures: 0, failedAddress: nil) == false)
        #expect(watch.update(tab: tab, isLoading: false, isFailed: true, failures: 2, failedAddress: page) == false,
                "back on the tab: the watch is gone")
    }
}
