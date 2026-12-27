#if canImport(UIKit)
@_spi(Testing) @testable import DesignSystem
import Foundation
import SwiftUI
import Testing
import UIKit

/// A spring played by the render server (`RenderedMotion`): the curve it is given is the driver's
/// own, the views stand at its end meanwhile, and taking it over goes on from now.
@MainActor @Suite struct RenderedMotionTests {
    private func inWindow(_ body: (UIView) throws -> Void) rethrows {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 50, height: 50))
        window.addSubview(view)
        window.isHidden = false
        defer { window.isHidden = true }
        try body(view)
    }

    @Test func theCurveIsTheSpringsOwn() throws {
        guard !Motion.prefersCrossfade else { return }
        inWindow { view in
            let spring = Motion.searchSheet
            let driver = SpringDriver(spring: spring, restDistance: 0.001)
            #expect(driver.curve(from: CACurrentMediaTime()).isEmpty, "nothing at rest")
            let start = CACurrentMediaTime()
            driver.animate(to: 1, in: view, onFrame: { _ in })
            let curve = driver.curve(from: start)
            #expect(curve.last?.value == 1)
            #expect((curve.last?.time ?? 1) < 0.6)
            #expect(zip(curve, curve.dropFirst()).allSatisfy { $0.time < $1.time && $0.value <= $1.value })
            // Straight lines between the points stay on the spring: within a point of a 250 pt
            // travel.
            for (a, b) in zip(curve, curve.dropFirst().dropLast()) {
                let middle = spring.value(target: 1.0, initialVelocity: 0, time: (a.time + b.time) / 2)
                #expect(abs((a.value + b.value) / 2 - middle) < 0.004, "at \(a.time)")
            }
            driver.stop()
        }
    }

    @Test func aHeldMotionStandsStillUntilItIsReleased() {
        guard !Motion.prefersCrossfade else { return }
        inWindow { view in
            let driver = SpringDriver(spring: Motion.searchSheet, restDistance: 0.001)
            driver.animate(to: 1, held: true, in: view, onFrame: { _ in })
            driver.stepForTesting(by: 5)
            driver.catchUp()
            #expect(driver.isHeld && driver.isRunning)
            #expect(driver.value == 0 && driver.velocity == 0, "still where it was, however long it stood")
            driver.release(after: 0.5)
            driver.stepForTesting(by: 0)
            #expect(!driver.isHeld && driver.value == 0 && driver.velocity == 0, "it has a start, still to come")
            driver.release()
            #expect(driver.startsAt <= CACurrentMediaTime(), "and an earlier one replaces it")
            let curve = driver.curve(from: driver.startsAt)
            #expect(curve.first?.value == 0 && curve.last?.value == 1)
            driver.stepForTesting(by: 0.1)
            #expect(abs(driver.value - Motion.searchSheet.value(target: 1.0, initialVelocity: 0, time: 0.1)) < 0.001)
            driver.stop()
            driver.jump(to: 0)
            driver.animate(to: 1, held: true, in: view, onFrame: { _ in })
            driver.stop()
            #expect(!driver.isHeld, "stopped, nothing is left to release")
        }
    }

    @Test func playsWhatChangesAndLeavesTheViewsAtTheEnd() {
        guard !Motion.prefersCrossfade else { return }
        inWindow { view in
            let still = UIView(frame: view.bounds)
            view.addSubview(still)
            let driver = SpringDriver(spring: Motion.searchSheet, restDistance: 0.001)
            driver.animate(to: 1, in: view, onFrame: { _ in })
            let motion = RenderedMotion()
            let start = CACurrentMediaTime()
            motion.play(
                [view.layer, still.layer], along: driver.curve(from: start), from: start,
                place: {
                    view.alpha = $0
                    view.transform = CGAffineTransform(translationX: 40 * $0, y: 0)
                },
                settle: { view.alpha = 1; view.transform = CGAffineTransform(translationX: 40, y: 0) }
            )
            #expect(motion.isOn)
            #expect(Set(view.layer.animationKeys() ?? []) == ["plain.rendered.transform", "plain.rendered.opacity"])
            #expect((still.layer.animationKeys() ?? []).isEmpty, "what does not change is not animated")
            #expect(view.transform.tx == 40)
            motion.end()
            #expect(!motion.isOn)
            #expect((view.layer.animationKeys() ?? []).isEmpty)
            driver.stop()
        }
    }

    @Test func takingOverGoesOnFromNow() {
        guard !Motion.prefersCrossfade else { return }
        inWindow { view in
            let driver = SpringDriver(spring: Motion.searchSheet, restDistance: 0.001)
            let start = CACurrentMediaTime()
            driver.animate(to: 1, in: view, onFrame: { _ in })
            // The main thread is held up: no frame of the driver runs meanwhile.
            while CACurrentMediaTime() - start < 0.07 {}
            driver.catchUp()
            let now = Motion.searchSheet.value(target: 1.0, initialVelocity: 0, time: CACurrentMediaTime() - start)
            #expect(abs(driver.value - now) < 0.08)
            let value = driver.value
            driver.animate(to: 0, in: view, onFrame: { _ in })
            #expect(abs((driver.curve(from: CACurrentMediaTime()).first?.value ?? 0) - value) < 0.05)
            driver.stop()
        }
    }
}
#endif
