#if canImport(UIKit)
@testable import DesignSystem
import SwiftUI
import XCTest

/// Motion by kind (docs/ui-motion.md, "Motion tokens"): the rules the values keep, so a tweak
/// that breaks one fails here rather than in a frame strip.
@MainActor
final class MotionKindsTests: XCTestCase {
    /// Nothing a tap or the app drives bounces; only a flick's return and a celebration do.
    func testOnlyEarnedMotionBounces() {
        for spring in [Motion.contentSpring, Motion.surfaceArriveSpring, Motion.surfaceLeaveSpring] {
            XCTAssertEqual(spring.bounce, 0, accuracy: 0.0001)
        }
        XCTAssertGreaterThan(Motion.celebrateSpring.bounce, 0)
        XCTAssertLessThanOrEqual(Motion.celebrateSpring.bounce, 0.2, "a celebration lands, it never wobbles")
    }

    /// Leaving never keeps the user waiting: a surface goes faster than it came.
    func testSurfacesLeaveFasterThanTheyArrive() {
        XCTAssertLessThan(Motion.surfaceLeaveSpring.duration, Motion.surfaceArriveSpring.duration)
    }

    /// Every zoom in Plain is the tab gallery's: one landing for one kind of move.
    func testZoomIsTheGalleryZoom() {
        XCTAssertEqual(Motion.zoomSpring, Motion.galleryZoomSpring)
        XCTAssertEqual(Motion.zoom, Motion.galleryZoom)
        XCTAssertEqual(Motion.zoomReturn, Motion.cardReturn)
    }

    /// Everything in the table stays inside the motion vocabulary's range (0.15 to 0.5 s), so
    /// nothing reads as a lag (docs/research/motion-audit.md).
    func testDurationsStayInRange() {
        for spring in [Motion.contentSpring, Motion.surfaceArriveSpring, Motion.surfaceLeaveSpring, Motion.zoomSpring, Motion.celebrateSpring] {
            XCTAssertGreaterThanOrEqual(spring.duration, 0.15)
            XCTAssertLessThanOrEqual(spring.duration, 0.5)
        }
    }

    /// A selection pill moves on content's spring, and its arriving word waits until the pill is
    /// most of the way there, ending as the pill rests.
    func testSelectionWordsWaitForThePill() {
        XCTAssertEqual(Motion.selectionSpring, Motion.contentSpring)
        XCTAssertGreaterThanOrEqual(Motion.selectionLabelInDelay, Motion.selectionSpring.duration / 2)
        XCTAssertLessThanOrEqual(Motion.selectionLabelInDelay + Motion.selectionLabelIn, Motion.selectionSpring.duration + 0.001)
        XCTAssertLessThan(Motion.selectionLabelOut, Motion.selectionLabelInDelay)
    }

    /// Reduce Motion swaps any move for the 0.2 s crossfade, and leaves it alone otherwise.
    func testOrCrossfade() {
        XCTAssertEqual(Motion.orCrossfade(Motion.content, reduced: true), Motion.crossfadeAnimation)
        XCTAssertEqual(Motion.orCrossfade(Motion.content, reduced: false), Motion.content)
    }

    /// A change of mode (into Private or out) is one crossfade of the whole screen: the chrome's
    /// material eases on the same length the page area and the tab lists crossfade in, at least
    /// as long as the Appearance change (colors only) and inside the vocabulary's range.
    func testModeChangeIsOneCrossfade() {
        XCTAssertEqual(Motion.modeChange, Animation.easeInOut(duration: Motion.modeChangeDuration))
        XCTAssertGreaterThanOrEqual(Motion.modeChangeDuration, Motion.appearanceCrossfadeDuration)
        XCTAssertLessThanOrEqual(Motion.modeChangeDuration, Motion.surfaceArriveSpring.duration)
    }

    /// The press and pulse stay small: feedback, not decoration.
    func testPressAndPulseAreSmall() {
        XCTAssertTrue((0.95 ..< 1).contains(Motion.pressScale))
        XCTAssertTrue((1 ... 1.05).contains(Motion.pulseScale))
    }

    /// Every close shrinks a little while it fades; never so small that it reads as a zoom.
    func testCloseScaleDoesNotReadAsAZoom() {
        XCTAssertGreaterThan(Motion.closeScale, 0.85)
        XCTAssertLessThan(Motion.closeScale, 1)
    }

    /// The typing dots make one wave and rest: the wave ends before the next begins, the lift
    /// stays inside the bubble, and the still dots read between rest and full ink.
    func testTypingDotsWaveThenRest() {
        XCTAssertLessThan(2 * Motion.typingDotStagger + Motion.typingDotActive, Motion.typingDotPeriod)
        XCTAssertGreaterThanOrEqual(Motion.typingDotPeriod, 1, "slower than a spinner: a person writing")
        XCTAssertLessThanOrEqual(Motion.typingDotLift, 4)
        XCTAssertTrue((Motion.typingDotRest ..< 1).contains(Motion.typingDotStill))
    }

    /// When a spring's move first covers a share of its way (a hidden photo's caption waits for
    /// the opening outline to pass its words): the spring is there then, and later shares come later.
    func testTheTimeASpringReachesAShare() {
        let spring = Motion.contentSpring
        XCTAssertEqual(Motion.time(of: spring, toReach: -0.2), 0)
        XCTAssertEqual(Motion.time(of: spring, toReach: 1.4), spring.settlingDuration)
        var last = 0.0
        for share in [0.1, 0.5, 0.9, 0.99] {
            let t = Motion.time(of: spring, toReach: share)
            XCTAssertEqual(spring.value(target: 1.0, time: t), share, accuracy: 0.001, "at \(share)")
            XCTAssertGreaterThan(t, last, "at \(share)")
            last = t
        }
        XCTAssertLessThan(Motion.time(of: spring, toReach: 0.9), spring.duration, "most of the way inside its perceived duration")
    }
}
#endif
