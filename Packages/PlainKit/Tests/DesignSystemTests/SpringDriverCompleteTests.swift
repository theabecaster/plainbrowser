#if canImport(UIKit)
@_spi(Testing) @testable import DesignSystem
import Foundation
import SwiftUI
import Testing
import UIKit

/// `SpringDriver.complete()`: a spring the app must not leave half way ends at its target at
/// once, its last frame and completion called, as if it had settled.
@MainActor @Suite struct SpringDriverCompleteTests {
    @Test func completeEndsARunningSpringAtItsTarget() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        let view = UIView(frame: window.bounds)
        window.addSubview(view)
        window.isHidden = false
        defer { window.isHidden = true }
        let driver = SpringDriver(spring: Spring(duration: 0.5, bounce: 0), restDistance: 0.5)
        var frames: [CGFloat] = []
        var completed = 0
        driver.animate(to: 300, in: view, onFrame: { frames.append($0) }, completion: { completed += 1 })
        guard !Motion.prefersCrossfade else { return }
        #expect(driver.isRunning)
        driver.stepForTesting(by: 0.05)
        #expect(frames.last.map { $0 > 0 && $0 < 300 } == true, "mid way after one step")

        driver.complete()
        #expect(!driver.isRunning)
        #expect(frames.last == 300)
        #expect(completed == 1)

        driver.complete()
        #expect(completed == 1, "nothing more once at rest")
    }
}
#endif
