#if canImport(UIKit)
import DesignSystem
import Foundation
@testable import ShellUI
import Testing
import UIKit

/// The load bar's moves are Core Animation animations on the bar's fill, drawn by the render
/// server, and a new load ends them at once. As SwiftUI `Animation`s UIKit stepped them on the
/// main thread (its in-process animator), and one of them never reported its end: XCUITest then
/// waited the full 60 s after a Back or a link opened in a new tab (GestureTests, ShellTests,
/// 1 in about 22 runs under load). `-PlainIdleProbe` caught the open animation state each time,
/// started by `ProgressBar.move(to:)` (ci-green-2, 2026-12-15). The in-process animator runs only
/// in a window scene, which package tests do not have, so this pins the kind of animation.
@MainActor
@Suite(.serialized) struct ProgressBarIdleTests {
    private func bar() -> (ProgressBar, UIWindow) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 100))
        let bar = ProgressBar.pageLoad()
        bar.frame = CGRect(x: 0, y: 40, width: 390, height: 3)
        window.addSubview(bar)
        window.isHidden = false
        bar.layoutIfNeeded()
        return (bar, window)
    }

    /// The fill: the bar's one subview.
    private func fill(_ bar: ProgressBar) throws -> CALayer {
        try #require(bar.subviews.first?.layer)
    }

    /// No blue inside private: the bar takes Coal's colors with the private look, and leaves them with it.
    @Test func thePrivateLookTurnsTheBarNeutral() throws {
        let (bar, window) = bar()
        defer { withExtendedLifetime(window) {} }
        let gradient = try #require(try fill(bar) as? CAGradientLayer)
        func shown() -> [CGColor]? {
            bar.updateTraitsIfNeeded()
            return gradient.colors as? [CGColor]
        }
        #expect(shown() == Palette.progress.map { $0.resolvedColor(with: bar.traitCollection).cgColor })
        bar.setPrivateLook(true)
        #expect(shown() == Palette.privateProgress.map(\.cgColor))
        bar.setPrivateLook(false)
        #expect(shown() == Palette.progress.map { $0.resolvedColor(with: bar.traitCollection).cgColor })
    }

    @Test func aMoveIsACoreAnimationOnTheFill() throws {
        try #require(UIView.areAnimationsEnabled)
        let (bar, window) = bar()
        defer { withExtendedLifetime(window) {} }
        bar.setProgress(0.1)
        let layer = try fill(bar)
        #expect(layer.animationKeys()?.isEmpty ?? true, "the first report shows the bar at once")
        bar.setProgress(0.5)
        let keys = layer.animationKeys() ?? []
        #expect(!keys.isEmpty, "the move is a Core Animation animation on the fill, drawn by the render server")
        #expect(keys.allSatisfy { layer.animation(forKey: $0) is CASpringAnimation }, "the move is a spring: \(keys)")
    }

    @Test func aNewLoadEndsTheMoveAtOnce() throws {
        try #require(UIView.areAnimationsEnabled)
        let (bar, window) = bar()
        defer { withExtendedLifetime(window) {} }
        bar.setProgress(0.1)
        bar.setProgress(0.5)
        bar.begin()
        #expect(try fill(bar).animationKeys()?.isEmpty ?? true, "a new load leaves no move of the last one running")
        #expect(bar.progress == 0)
    }

    @Test func finishingIsASpringToTheFullBar() throws {
        try #require(UIView.areAnimationsEnabled)
        let (bar, window) = bar()
        defer { withExtendedLifetime(window) {} }
        // Shown at once by the first report: nothing moves before the finish.
        bar.setProgress(0.1)
        let layer = try fill(bar)
        try #require(layer.animationKeys()?.isEmpty ?? true)
        bar.finish()
        let keys = layer.animationKeys() ?? []
        #expect(!keys.isEmpty, "the finish moves the fill")
        #expect(keys.allSatisfy { layer.animation(forKey: $0) is CASpringAnimation }, "the finish is a spring: \(keys)")
        #expect(bar.progress == 1)
        #expect(layer.affineTransform().tx == 0, "the fill's model value is the full bar")
    }

    /// A bar button's fade between shown and hidden: a Core Animation spring too, for the same
    /// reason (the idle probe caught it open after a link opened a new tab, ci-green-2).
    @Test func aButtonsFadeIsACoreAnimationSpring() throws {
        try #require(UIView.areAnimationsEnabled)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 100))
        let bar = ButtonBar(frame: CGRect(x: 0, y: 0, width: 300, height: 50))
        window.addSubview(bar)
        window.isHidden = false
        defer { withExtendedLifetime(window) {} }
        bar.setVisibility(.shown, for: .back, animatesAlpha: false)
        bar.layoutIfNeeded()
        let layer = bar.button(.back).layer
        layer.removeAllAnimations()
        bar.setVisibility(.hidden, for: .back)
        let keys = layer.animationKeys() ?? []
        #expect(!keys.isEmpty, "the fade is a Core Animation animation on the button")
        #expect(keys.allSatisfy { layer.animation(forKey: $0) is CASpringAnimation }, "the fade is a spring: \(keys)")
        #expect(keys.contains { (layer.animation(forKey: $0) as? CASpringAnimation)?.keyPath == "opacity" }, "the spring moves the opacity: \(keys)")
        #expect(bar.button(.back).alpha == 0)
    }
}
#endif
