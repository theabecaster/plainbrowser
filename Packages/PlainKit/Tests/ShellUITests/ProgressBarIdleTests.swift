#if canImport(UIKit)
import DesignSystem
import Foundation
@testable import ShellUI
import Testing
import UIKit

/// The load bar's moves must be Core Animation animations, drawn by the render server. SwiftUI
/// `Animation`s are stepped on the main thread by UIKit's in-process animator, where one can fail
/// to report its end: XCUITest then waits the full 60 s. That animator runs only in a window scene,
/// which package tests do not have, so this pins the kind of animation.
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

    private func fill(_ bar: ProgressBar) throws -> CALayer {
        try #require(bar.subviews.first?.layer)
    }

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
        // The first report shows it at once.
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

    /// For the same reason.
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
