import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import TabGalleryUI

/// The card lift's rules (docs/research/tab-drag-feel.md).
@MainActor
struct CardLiftTests {
    @Test func aThumbArcingUpLiftsTheCardAndASidewaysMoveScrolls() {
        #expect(CardSwipe.isLift(velocity: CGPoint(x: 0, y: -100)))
        // 45° and 55° from horizontal, up: a thumb's arc still lifts.
        #expect(CardSwipe.isLift(velocity: CGPoint(x: 100, y: -100)))
        #expect(CardSwipe.isLift(velocity: CGPoint(x: -70, y: -100)))
        // Flatter than 30°: the gallery scrolls.
        #expect(!CardSwipe.isLift(velocity: CGPoint(x: 100, y: -50)))
        #expect(!CardSwipe.isLift(velocity: CGPoint(x: -100, y: 0)))
        // Down keeps the even split (it only rubber-bands).
        #expect(CardSwipe.isLift(velocity: CGPoint(x: 50, y: 100)))
        #expect(!CardSwipe.isLift(velocity: CGPoint(x: 100, y: 70)))
    }

    @Test func aLightFlickClosesAndAHeldDragDoesNot() {
        let height: CGFloat = 576
        #expect(CardSwipe.shouldClose(translation: -20, velocity: -600, cardHeight: height), "a light flick")
        #expect(!CardSwipe.shouldClose(translation: -90, velocity: 0, cardHeight: height), "held, short of 40%")
        #expect(CardSwipe.shouldClose(translation: -240, velocity: 0, cardHeight: height), "past 40%")
        #expect(!CardSwipe.shouldClose(translation: -240, velocity: 400, cardHeight: height), "moving down keeps it")
    }
}

@MainActor
struct CascadeCurveTests {
    @Test func matchesTheArcMeasurements() {
        // The next card sits 0.78 of a card to the right; the first card to the left peeks about
        // 0.21, the second about 0.06 more.
        #expect(abs(CascadeCurve.offset(1) - 0.78) < 0.001)
        #expect(abs(CascadeCurve.offset(-1) + 0.21) < 0.005)
        #expect(abs(CascadeCurve.offset(-2) - CascadeCurve.offset(-1) + 0.06) < 0.005)
        #expect(abs(CascadeCurve.scale(-1) - 0.95) < 0.001)
        #expect(CascadeCurve.scale(0.5) == 1)
    }

    @Test func isSmoothThroughTheFocus() {
        // The same slope on both sides of r = 0, so a card never jerks as it passes the middle.
        let h: CGFloat = 0.0001
        let left = (CascadeCurve.offset(0) - CascadeCurve.offset(-h)) / h
        let right = (CascadeCurve.offset(h) - CascadeCurve.offset(0)) / h
        #expect(abs(left - right) < 0.001)
    }

    @Test func cardsKeepTheirOrderAndTheLeftStackBunchesUp() {
        var previous = CascadeCurve.offset(-6)
        var previousGap: CGFloat = 0
        for step in -59...30 {
            let r = CGFloat(step) / 10
            let x = CascadeCurve.offset(r)
            #expect(x > previous)
            // Gaps only grow to the right: the right side moves faster than the left.
            let gap = x - previous
            #expect(gap >= previousGap - 0.0001)
            previous = x
            previousGap = gap
        }
        #expect(CascadeCurve.offset(-20) > -CascadeCurve.leftLimit - 0.0001)
    }
}

@MainActor
struct TabGalleryMetricsTests {
    // iPhone 17 portrait, compact width.
    let phone = TabGalleryMetrics(
        width: 402, height: 874, safeTop: 62, safeBottom: 34, isCompactWidth: true, titleLineHeight: 20, bottomChrome: 68
    )
    // Duo outer screen, with the system's side bar.
    let outer = TabGalleryMetrics(
        width: 466, height: 678, safeTop: 24, safeLeft: 84, safeBottom: 20, isCompactWidth: true, titleLineHeight: 20,
        bottomChrome: 68
    )
    // Duo inner screen, landscape and portrait.
    let innerLandscape = TabGalleryMetrics(
        width: 951, height: 669, safeTop: 24, safeBottom: 20, isCompactWidth: false, titleLineHeight: 18, bottomChrome: 68
    )
    let innerPortrait = TabGalleryMetrics(
        width: 669, height: 951, safeTop: 24, safeBottom: 20, isCompactWidth: false, titleLineHeight: 18, bottomChrome: 68
    )

    @Test func compactWidthIsTheCascadeOfPageShapedCards() {
        for metrics in [phone, outer] {
            #expect(metrics.style == .cascade)
            #expect(metrics.cardWidth <= (metrics.contentWidth * TabGalleryMetrics.cascadeWidthFraction).rounded(.down))
            // The card is the page's shape (under the status bar, beside a vertical bar), so
            // opening it is one continuous zoom and the page's picture fills it.
            let page = (metrics.height - metrics.safeTop) / (metrics.width - metrics.safeLeft - metrics.safeRight)
            #expect(abs(metrics.thumbnailHeight / metrics.cardWidth - page) < 0.01)
            // It fits between the status bar and the floating bar.
            #expect(metrics.cardSize.height <= metrics.contentHeight)
            let focus = metrics.focusPoint
            #expect(focus.y - metrics.thumbnailHeight / 2 - metrics.headerHeight >= metrics.contentMinY)
            #expect(focus.y + metrics.thumbnailHeight / 2 <= metrics.contentMinY + metrics.contentHeight)
        }
        // A phone gets the measured two-thirds width.
        #expect(phone.cardWidth == (phone.contentWidth * 0.66).rounded(.down))
    }

    /// A never-shown card's words keep to what shows of it next to the focus: the screen's edge
    /// cuts the rest in the cascade; the grid shows the whole card.
    @Test func theSiteColumnIsWhatShowsOfTheNextCascadeCard() {
        for metrics in [phone, outer] {
            let next = metrics.placement(slot: 1, offset: metrics.restingOffset(for: 0))
            let left = next.center.x - metrics.cardWidth / 2
            let shown = (metrics.width - metrics.safeRight - left) / metrics.cardWidth
            #expect(shown < 1, "the screen's edge cuts the next card")
            #expect(abs(metrics.siteColumnShare - max(shown, TabGalleryMetrics.siteColumnMinShare)) < 0.001)
        }
        #expect(innerPortrait.siteColumnShare == 1)
        #expect(innerLandscape.siteColumnShare == 1)
    }

    @Test func theFocusedCardRestsInTheMiddleOfTheSafeArea() {
        let placement = outer.placement(slot: 3, offset: outer.restingOffset(for: 3))
        #expect(placement.center.x == outer.safeLeft + outer.contentWidth / 2)
        #expect(placement.scale == 1)
        let left = outer.placement(slot: 2, offset: outer.restingOffset(for: 3))
        #expect(left.center.x < placement.center.x)
        #expect(left.scale < 1)
    }

    @Test func scrollingOneStepBringsTheNextCardToTheFocus() {
        let next = phone.placement(slot: 4, offset: phone.restingOffset(for: 3))
        #expect(abs(next.center.x - phone.focusPoint.x - phone.cardWidth * CascadeCurve.rightOffset) < 0.5)
        let after = phone.placement(slot: 4, offset: phone.restingOffset(for: 4))
        #expect(abs(after.center.x - phone.focusPoint.x) < 0.01)
    }

    @Test func regularWidthIsPagesOfAnEvenGrid() {
        #expect(innerLandscape.style == .grid)
        // Four columns would make 217 pt cards in landscape and 147 pt in portrait: two instead,
        // as wide as two rows allow.
        #expect(innerLandscape.columns == 2)
        #expect(innerLandscape.rows == 2)
        #expect(innerLandscape.cardWidth >= TabGalleryMetrics.minGridCardWidth)
        #expect(innerPortrait.columns == 2)
        #expect(innerPortrait.rows == 2)
        #expect(innerPortrait.cardWidth >= TabGalleryMetrics.minGridCardWidth)
        for metrics in [innerLandscape, innerPortrait] {
            #expect(metrics.columns % 2 == 0)
            let lastRow = metrics.gridPoint(metrics.cardsPerPage - 1)
            #expect(lastRow.y + metrics.thumbnailHeight / 2 <= metrics.contentMinY + metrics.contentHeight)
            // The next page starts one screen over.
            #expect(metrics.gridPoint(metrics.cardsPerPage).x - metrics.gridPoint(0).x == metrics.pageWidth)
        }
    }

    @Test func theMiddleGapSitsOnTheFold() {
        for metrics in [innerLandscape, innerPortrait] {
            let half = metrics.columns / 2
            let leftCard = metrics.gridPoint(half - 1).x + metrics.cardWidth / 2
            let rightCard = metrics.gridPoint(half).x - metrics.cardWidth / 2
            #expect(abs((leftCard + rightCard) / 2 - metrics.width / 2) <= 1)
        }
    }

    @Test func aLoneCardSitsCentered() {
        for var metrics in [innerLandscape, innerPortrait] {
            metrics.centeredRow = 1
            let card = metrics.gridPoint(0)
            // In the middle of the screen, side to side and top to bottom.
            #expect(abs(card.x - metrics.width / 2) <= 1)
            let middle = metrics.contentMinY + metrics.contentHeight / 2
            let blockCenter = card.y - metrics.thumbnailHeight / 2 - metrics.headerHeight + metrics.cardSize.height / 2
            #expect(abs(blockCenter - middle) <= 1)
        }
        // The cascade ignores it: the lone card rests in the focus.
        var phone = phone
        phone.centeredRow = 1
        #expect(phone.placement(slot: 0, offset: 0).center == phone.focusPoint)
    }

    /// A 13-inch screen in landscape has room for four columns; with a few tabs they show as two
    /// larger columns, centered, and no wider than a thumbnail stays sharp.
    @Test func aSparseWideGridShowsLargerCenteredCards() {
        var wide = TabGalleryMetrics(
            width: 1366, height: 1024, safeTop: 24, safeBottom: 20, isCompactWidth: false, titleLineHeight: 18, bottomChrome: 68
        )
        wide.tabCount = 9
        #expect(!wide.isSparse)
        #expect(wide.columns == 4)
        let full = wide.cardWidth
        var sparse = wide
        sparse.tabCount = 3
        #expect(sparse.isSparse)
        #expect(sparse.columns == 2)
        #expect(sparse.cardWidth > full)
        #expect(sparse.cardWidth <= 390)
        // The two columns sit around the middle of the screen, and the two rows it has around
        // the middle of the cards' area.
        let left = sparse.gridPoint(0), right = sparse.gridPoint(1), below = sparse.gridPoint(2)
        #expect(abs((left.x + right.x) / 2 - sparse.width / 2) <= 1)
        #expect(below.x == left.x)
        let top = left.y - sparse.thumbnailHeight / 2 - sparse.headerHeight
        let bottom = below.y + sparse.thumbnailHeight / 2
        #expect(abs((top + bottom) / 2 - (sparse.contentMinY + sparse.contentHeight / 2)) <= 1)
        // One row of two is centered top to bottom as well.
        sparse.tabCount = 2
        let one = sparse.gridPoint(0)
        let middle = one.y - sparse.thumbnailHeight / 2 - sparse.headerHeight + sparse.cardSize.height / 2
        #expect(abs(middle - (sparse.contentMinY + sparse.contentHeight / 2)) <= 1)
        // Everything fits one page.
        sparse.tabCount = 4
        #expect(sparse.stopCount(for: 4) == 1)
        // The Duo's inner screen shows two columns either way: nothing there is sparse.
        var inner = innerLandscape
        inner.tabCount = 2
        #expect(!inner.isSparse)
        #expect(inner.gridPoint(0) == innerLandscape.gridPoint(0))
        #expect(inner.cardSize == innerLandscape.cardSize)
    }

    /// A camera the system reports below the safe area's top (the Duo's outer screen) pushes the
    /// cascade down under it; one inside the safe area, or any in the grid, changes nothing.
    @Test func theCascadeStartsUnderACameraBelowTheSafeArea() {
        var covered = outer
        covered.occludedTop = outer.safeTop + 30
        #expect(covered.contentMinY == outer.contentMinY + 30)
        #expect(covered.focusPoint.y > outer.focusPoint.y)
        #expect(covered.pageAspect == outer.pageAspect, "the card keeps the page's shape")
        var inside = outer
        inside.occludedTop = outer.safeTop - 10
        #expect(inside.contentMinY == outer.contentMinY)
        var grid = innerLandscape
        grid.occludedTop = innerLandscape.safeTop + 30
        #expect(grid.contentMinY == innerLandscape.contentMinY)
    }

    @Test func gridCardsTakeThePageShapeWithinBounds() {
        #expect(abs(innerLandscape.thumbnailAspect - (669.0 - 24) / 951) < 0.001)
        #expect(innerPortrait.thumbnailAspect == TabGalleryMetrics.gridAspect.upperBound)
    }

    @Test func titleRowGrowsWithText() {
        #expect(phone.headerHeight == 28)
        let large = TabGalleryMetrics(width: 402, height: 874, isCompactWidth: true, titleLineHeight: 53)
        #expect(large.headerHeight == 61)
        #expect(large.cardSize.height == large.thumbnailHeight + 61)
    }

    @Test func aFlickSnapsToACardAndAlwaysMovesAtLeastOne() {
        let step = phone.cascadeStep
        // A slow release rests on the nearest card.
        #expect(phone.snappedOffset(projected: step * 2.4, current: step * 2, velocity: 0.1, count: 10) == step * 2)
        // A quick short swipe still moves one card.
        #expect(phone.snappedOffset(projected: step * 2.2, current: step * 2, velocity: 0.8, count: 10) == step * 3)
        #expect(phone.snappedOffset(projected: step * 1.9, current: step * 2, velocity: -0.8, count: 10) == step * 1)
        // A long fling goes far, and stops at the ends.
        #expect(phone.snappedOffset(projected: step * 7.3, current: step * 2, velocity: 4, count: 10) == step * 7)
        #expect(phone.snappedOffset(projected: step * 40, current: step * 2, velocity: 9, count: 10) == step * 9)
        #expect(phone.snappedOffset(projected: -500, current: step, velocity: -5, count: 10) == 0)
    }

    @Test func gridPagesMoveOneAtATime() {
        let page = innerLandscape.pageWidth
        #expect(innerLandscape.snappedOffset(projected: page * 4, current: 0, velocity: 6, count: 100) == page)
        // Four cards a page (two columns, two rows): 9 tabs take three pages.
        #expect(innerLandscape.stopCount(for: 9) == 3)
        #expect(innerLandscape.maxOffset(for: 9) == page * 2)
    }

    @Test func onlyCardsNearTheFocusAreCandidates() {
        let range = phone.candidateRange(offset: phone.restingOffset(for: 50), count: 100)
        #expect(range == 45...53)
        #expect(phone.candidateRange(offset: 0, count: 0) == nil)
        #expect(phone.candidateRange(offset: 0, count: 3) == 0...2)
    }
}

@MainActor
struct CardSwipeTests {
    let height: CGFloat = 560

    @Test func aSmallSlowDragSpringsBack() {
        #expect(!CardSwipe.shouldClose(translation: -60, velocity: -100, cardHeight: height))
        #expect(!CardSwipe.shouldClose(translation: -150, velocity: 0, cardHeight: height))
    }

    @Test func aDragPastFortyPercentCloses() {
        #expect(CardSwipe.shouldClose(translation: -230, velocity: 0, cardHeight: height))
    }

    @Test func aFastFlickClosesEvenWhenShort() {
        #expect(CardSwipe.shouldClose(translation: -20, velocity: -900, cardHeight: height))
    }

    @Test func theProjectionCounts() {
        // 180 pt plus a 600 pt/s throw projects past 224 pt (40%).
        #expect(CardSwipe.shouldClose(translation: -180, velocity: -600, cardHeight: height))
    }

    @Test func flickingBackDownKeepsTheCard() {
        #expect(!CardSwipe.shouldClose(translation: -300, velocity: 500, cardHeight: height))
    }

    @Test func draggingDownResists() {
        #expect(CardSwipe.offset(translation: -100, cardHeight: height) == -100)
        let down = CardSwipe.offset(translation: 100, cardHeight: height)
        #expect(down > 0 && down < 100)
        #expect(CardSwipe.offset(translation: 10_000, cardHeight: height) < height)
    }

    @Test func titlesShowOnlyWithRoom() {
        #expect(CardTitle.alpha(visibleFraction: 0.21) == 0)
        #expect(CardTitle.alpha(visibleFraction: 0.78) == 1)
    }
}

@MainActor
struct SwitcherSwipeTests {
    let height: CGFloat = 874

    @Test func thePageShrinksWithTheFingerAndResistsPastTheCard() {
        #expect(SwitcherSwipe.progress(translationY: 0, pageHeight: height) == 0)
        #expect(abs(SwitcherSwipe.progress(translationY: -height * 0.2, pageHeight: height) - 0.5) < 0.001)
        #expect(SwitcherSwipe.progress(translationY: -height * 0.4, pageHeight: height) == 1)
        let far = SwitcherSwipe.progress(translationY: -height * 2, pageHeight: height)
        #expect(far > 1 && far < 1 + SwitcherSwipe.overshoot)
        // Down barely moves it.
        #expect(SwitcherSwipe.progress(translationY: 300, pageHeight: height) >= -0.05)
    }

    @Test func releaseDecidesByProjection() {
        // A clear flick up opens, however short.
        #expect(SwitcherSwipe.opensGallery(progress: 0.05, velocityY: -900, pageHeight: height))
        // Paused past the mark opens; short of it goes back.
        #expect(SwitcherSwipe.opensGallery(progress: 0.5, velocityY: 0, pageHeight: height))
        #expect(!SwitcherSwipe.opensGallery(progress: 0.15, velocityY: 0, pageHeight: height))
        // Moving back down goes back, even from far up.
        #expect(!SwitcherSwipe.opensGallery(progress: 0.8, velocityY: 500, pageHeight: height))
        // A slow push up near the mark is carried over it.
        #expect(SwitcherSwipe.opensGallery(progress: 0.25, velocityY: -400, pageHeight: height))
    }

    // MARK: The feel of the swipe (docs/research/tab-gallery-feel.md)

    private let page = CGRect(x: 0, y: 0, width: 402, height: 874)
    /// A cascade card on an iPhone 17 Pro: the page's shape, a little above the middle.
    private let card = CGRect(x: 68.5, y: 131, width: 265, height: 576)

    private func pose(_ travel: CGFloat, x: CGFloat = 0) -> SwitcherSwipe.Pose {
        SwitcherSwipe.pose(translation: CGPoint(x: x, y: -travel), page: page, card: card, topOvershoot: 12)
    }

    /// The page's frame on screen for a pose: what the eye follows.
    private func frame(_ pose: SwitcherSwipe.Pose) -> CGRect {
        func lerp(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * pose.progress }
        return CGRect(
            x: lerp(page.minX, card.minX) + pose.offset.x, y: lerp(page.minY, card.minY) + pose.offset.y,
            width: lerp(page.width, card.width), height: lerp(page.height, card.height)
        )
    }

    /// A finger moving up at a steady pace moves the page at a pace that never jumps: from the
    /// first point of travel to far past the card's size, each point of travel changes the page's
    /// edges' pace by a sliver. The old curves bent twice on the way (the rubber band past the
    /// card's size began at 0.55 of the finger's pace, and so did the top's resistance), each a
    /// change of pace in one frame under a finger that had not changed its own.
    @Test func aSteadyFingerMovesThePageAtAPaceThatNeverJumps() {
        var worst: CGFloat = 0
        var last = frame(pose(1)), lastStep: (width: CGFloat, bottom: CGFloat, top: CGFloat)?
        for travel in stride(from: CGFloat(2), through: 800, by: 1) {
            let now = frame(pose(travel))
            let step = (width: now.width - last.width, bottom: now.maxY - last.maxY, top: now.minY - last.minY)
            if let lastStep {
                worst = max(worst, abs(step.width - lastStep.width), abs(step.bottom - lastStep.bottom), abs(step.top - lastStep.top))
            }
            lastStep = step
            last = now
        }
        // Per point of travel. The old curves: 0.23 (the bottom edge's pace at the card's size,
        // 351 pt up); now 0.03, the resistance's own smooth easing.
        #expect(worst < 0.06, "the page's pace jumped by \(worst) pt per point of travel")
    }

    @Test func thePoseIsTheFingersAlone() {
        // The same finger, the same page: nothing remembered, nothing chasing.
        #expect(pose(210, x: 33) == pose(210, x: 33))
        // The bottom edge is under the finger while the top has room, and sideways is 1:1.
        let roomy = SwitcherSwipe.pose(
            translation: CGPoint(x: 25, y: -100), page: page,
            card: CGRect(x: 100, y: 300, width: 201, height: 437), topOvershoot: 12
        )
        let bottom = page.maxY + (737 - page.maxY) * roomy.progress + roomy.offset.y
        #expect(abs(bottom - (page.maxY - 100)) < 0.001)
        #expect(roomy.offset.x == 25)
        // The top stays out of the status bar: at most the overshoot above the page's own top.
        for travel in stride(from: CGFloat(0), through: 900, by: 25) {
            #expect(frame(pose(travel)).minY >= page.minY - 12)
        }
    }

    /// The release's springs start at the pace the finger gave the page: the pose one frame
    /// after the release is where the finger's own motion would have put it, within the spring's
    /// pull over one frame. A spring started from rest (or a fixed curve) loses that pace at once.
    @Test func theReleaseStartsAtTheFingersPace() {
        let translation = CGPoint(x: 40, y: -200), velocity = CGPoint(x: 120, y: -900)
        let pace = SwitcherSwipe.poseVelocity(
            translation: translation, velocity: velocity, page: page, card: card, topOvershoot: 12
        )
        // The pace is the pose's own change over a short travel.
        let dt: CGFloat = 1.0 / 1000
        let before = SwitcherSwipe.pose(translation: translation, page: page, card: card, topOvershoot: 12)
        let after = SwitcherSwipe.pose(
            translation: CGPoint(x: translation.x + velocity.x * dt, y: translation.y + velocity.y * dt),
            page: page, card: card, topOvershoot: 12
        )
        #expect(abs(pace.progress - (after.progress - before.progress) / dt) < 0.02)
        #expect(abs(pace.offset.x - 120) < 0.001)
        #expect(abs(pace.offset.y - (after.offset.y - before.offset.y) / dt) < 2)

        let settle = SwitcherSettle(
            spring: Spring(duration: 0.3, bounce: 0.1), start: 10, from: before, end: 1, velocity: pace
        )
        #expect(settle.pose(at: 10) == before, "nothing jumps as the finger lets go")
        let start = settle.velocity(at: 10)
        #expect(abs(start.progress - pace.progress) < 0.001)
        #expect(abs(start.offset.x - pace.offset.x) < 0.001)
        #expect(abs(start.offset.y - pace.offset.y) < 0.001)
        // One 120 Hz frame on: still moving the way the finger was, at close to its pace.
        let frameTime = 1.0 / 120
        let next = settle.pose(at: 10 + frameTime)
        let moved = (next.progress - before.progress) / CGFloat(frameTime)
        #expect(moved > pace.progress * 0.8 && moved < pace.progress * 1.6)
        // And it ends on the card, with the finger's offset gone.
        let end = settle.pose(at: 12)
        #expect(abs(end.progress - 1) < 0.001)
        #expect(abs(end.offset.x) < 0.01 && abs(end.offset.y) < 0.01)
    }

    /// A turn-around mid-flight starts from the place and the pace on screen.
    @Test func aTurnAroundKeepsThePlaceAndThePace() {
        let spring = Spring(duration: 0.3, bounce: 0.1)
        let first = SwitcherSettle(
            spring: spring, start: 0, from: SwitcherSwipe.Pose(progress: 0.4, offset: CGPoint(x: 30, y: -20)),
            end: 1, velocity: SwitcherSwipe.Pose(progress: 2, offset: CGPoint(x: 100, y: -300))
        )
        let turned = SwitcherSettle(
            spring: spring, start: 0.08, from: first.pose(at: 0.08), end: 0, velocity: first.velocity(at: 0.08)
        )
        #expect(turned.pose(at: 0.08) == first.pose(at: 0.08))
        let a = first.velocity(at: 0.08), b = turned.velocity(at: 0.08)
        #expect(abs(a.progress - b.progress) < 0.001 && abs(a.offset.y - b.offset.y) < 0.001)
        #expect(abs(turned.pose(at: 3).progress) < 0.001)
    }

    /// A hard flick lands without a wobble: the page passes its card by a few points at most.
    @Test func aHardFlickLandsWithoutAWobble() {
        let translation = CGPoint(x: 0, y: -120), velocity = CGPoint(x: 0, y: -3000)
        let from = SwitcherSwipe.pose(translation: translation, page: page, card: card, topOvershoot: 12)
        let pace = SwitcherSwipe.poseVelocity(translation: translation, velocity: velocity, page: page, card: card, topOvershoot: 12)
        let settle = SwitcherSettle(spring: Spring(duration: 0.3, bounce: 0.1), start: 0, from: from, end: 1, velocity: pace)
        var narrowest = CGFloat.infinity, highest = CGFloat.infinity
        for step in 0...240 {
            let shown = frame(settle.pose(at: Double(step) / 240))
            narrowest = min(narrowest, shown.width)
            highest = min(highest, shown.minY)
        }
        #expect(narrowest > card.width - 6, "the page shrank \(card.width - narrowest) pt past its card")
        #expect(highest > -40, "the page flew \(-highest) pt off the top")
    }
}

@MainActor
struct TabGalleryItemTests {
    @Test func displayTitleFallsBackToHostThenNewTab() {
        let id = UUID()
        #expect(TabGalleryItem(id: id, title: "  ", url: URL(string: "https://www.example.com/a")).displayTitle == "example.com")
        #expect(TabGalleryItem(id: id, title: "", url: nil).displayTitle == "New Tab")
        #expect(TabGalleryItem(id: id, title: "Hello", url: nil).displayTitle == "Hello")
    }
}
