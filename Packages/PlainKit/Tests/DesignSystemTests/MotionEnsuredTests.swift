#if canImport(UIKit)
@_spi(Testing) @testable import DesignSystem
import SwiftUI
import XCTest

/// `Motion.ensured`: a bridged animation's required completion runs once, at the bridge's call or
/// at the curve's end plus `ensuredMargin` when the bridge never calls (docs/decisions.md,
/// "Bridged completions").
@MainActor
final class MotionEnsuredTests: XCTestCase {
    /// Called back by the animation: the work runs then, and the deadline adds nothing.
    func testRunsOnceWhenCalledBack() {
        var runs = 0
        let missed = Motion.ensuredMissed
        let completion = Motion.ensured(within: 0) { runs += 1 }
        completion()
        XCTAssertEqual(runs, 1)
        completion()
        XCTAssertEqual(runs, 1, "a second call runs nothing")
        let deadline = expectation(description: "past the deadline")
        DispatchQueue.main.asyncAfter(deadline: .now() + Motion.ensuredMargin + 0.2) { deadline.fulfill() }
        wait(for: [deadline], timeout: 5)
        XCTAssertEqual(runs, 1, "the deadline does not run it again")
        XCTAssertEqual(Motion.ensuredMissed, missed)
    }

    /// Never called back (the bridge lost the call): the work runs at the deadline, once, and
    /// not before it.
    func testRunsAtTheDeadlineWhenNeverCalledBack() {
        var runs = 0
        let missed = Motion.ensuredMissed
        let start = ContinuousClock.now
        var ranAt: Duration?
        let ran = expectation(description: "the work ran")
        let completion = Motion.ensured(within: 0.1) {
            runs += 1
            ranAt = ContinuousClock.now - start
            ran.fulfill()
        }
        wait(for: [ran], timeout: 5)
        XCTAssertEqual(runs, 1)
        XCTAssertGreaterThanOrEqual(ranAt ?? .zero, .seconds(0.1 + Motion.ensuredMargin) - .milliseconds(5))
        XCTAssertLessThan(ranAt ?? .seconds(99), .seconds(0.1 + Motion.ensuredMargin + 2), "ran near its deadline")
        XCTAssertEqual(Motion.ensuredMissed, missed + 1)
        completion()
        XCTAssertEqual(runs, 1, "a late call runs nothing")
    }

    /// The deadline: the curve's end plus the margin, stretched by a frame strip's slower time.
    func testTheDeadlineIsTheCurvesEndPlusTheMargin() {
        XCTAssertEqual(Motion.ensuredWait(within: 0.5), 0.5 + Motion.ensuredMargin, accuracy: 1e-9)
        XCTAssertEqual(Motion.ensuredWait(within: -1), Motion.ensuredMargin, accuracy: 1e-9)
        let scale = SpringDriver.debugTimeScale
        defer { SpringDriver.debugTimeScale = scale }
        SpringDriver.debugTimeScale = 0.1
        XCTAssertEqual(Motion.ensuredWait(within: 0.5), (0.5 + Motion.ensuredMargin) * 10, accuracy: 1e-9)
    }

    /// The `Spring` twins the call sites pass are the tokens' own curves.
    func testSpringTwinsAreTheTokensCurves() {
        XCTAssertEqual(Motion.urlFocus, .spring(Motion.urlFocusSpring))
        XCTAssertEqual(Motion.backToOpener, .spring(Motion.backToOpenerSpring))
        XCTAssertEqual(Motion.cardReturn, .spring(Motion.cardReturnSpring))
        XCTAssertEqual(Motion.zoomReturnSpring, Motion.cardReturnSpring)
        XCTAssertEqual(Motion.galleryChromeLeave, .spring(Motion.galleryChromeLeaveSpring))
        XCTAssertEqual(
            Motion.galleryChromeArrive, .spring(Motion.galleryChromeArriveSpring).delay(Motion.galleryChromeArriveDelay)
        )
        XCTAssertEqual(Motion.content, .spring(Motion.contentSpring))
        XCTAssertEqual(Motion.surfaceLeave, .spring(Motion.surfaceLeaveSpring))
        XCTAssertEqual(Motion.galleryZoom, .spring(Motion.galleryZoomSpring))
        XCTAssertEqual(Motion.tabSwitch, .spring(Motion.tabSwitchSpring))
        XCTAssertEqual(Motion.sidebarSettle(flicked: true), .spring(Motion.sidebarSettleSpring(flicked: true)))
        XCTAssertEqual(Motion.sidebarSettle(flicked: false), .spring(Motion.sidebarSettleSpring(flicked: false)))
    }

    /// A working bridge calls back after its animation ran and before the fallback's deadline,
    /// for every curve a call site pairs with a `Spring` twin, so the fallback never cuts into
    /// motion still drawing and the motion stays the bridge's.
    func testTheBridgeCallsBackBeforeTheDeadline() throws {
        try XCTSkipIf(Motion.prefersCrossfade, "Reduce Motion: nothing animates")
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 50, height: 50))
        window.addSubview(view)
        window.isHidden = false
        defer { window.isHidden = true }
        let pairs: [(String, Animation, TimeInterval)] = [
            ("quick", Motion.quick, Motion.quickSpring.settlingDuration),
            ("content", Motion.content, Motion.contentSpring.settlingDuration),
            ("zoomReturn", Motion.zoomReturn, Motion.zoomReturnSpring.settlingDuration),
            ("reflow", Motion.reflow, Motion.reflowSpring.settlingDuration),
            ("urlFocus", Motion.urlFocus, Motion.urlFocusSpring.settlingDuration),
            ("backToOpener", Motion.backToOpener, Motion.backToOpenerSpring.settlingDuration),
            ("tabSwitch", Motion.tabSwitch, Motion.tabSwitchSpring.settlingDuration),
            ("galleryZoom", Motion.galleryZoom, Motion.galleryZoomSpring.settlingDuration),
            ("surfaceLeave", Motion.surfaceLeave, Motion.surfaceLeaveSpring.settlingDuration),
            ("sidebarSettle", Motion.sidebarSettle(flicked: true), Motion.sidebarSettleSpring(flicked: true).settlingDuration),
            ("galleryChromeArrive", Motion.galleryChromeArrive,
             Motion.galleryChromeArriveDelay + Motion.galleryChromeArriveSpring.settlingDuration),
            ("privateUncover", Motion.privateUncover, Motion.privateUncoverDuration),
        ]
        for (index, (name, animation, rest)) in pairs.enumerated() {
            let start = ContinuousClock.now
            var elapsed: Duration?
            let done = expectation(description: name)
            UIView.animate(animation, changes: {
                view.center.x = index.isMultiple(of: 2) ? 150 : 25
            }, completion: {
                elapsed = ContinuousClock.now - start
                done.fulfill()
            })
            wait(for: [done], timeout: 5)
            let seconds = elapsed.map { Double($0.components.seconds) + Double($0.components.attoseconds) / 1e18 } ?? 0
            XCTAssertGreaterThan(seconds, rest * 0.3, "\(name): the bridge animated (called back after \(seconds) s)")
            XCTAssertLessThan(seconds, rest + Motion.ensuredMargin, "\(name): called back after \(seconds) s, past the fallback")
        }
    }
}
#endif
