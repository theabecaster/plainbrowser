#if os(iOS)
import Metal
import Testing
import UIKit
@testable import BrowserCore
@testable import FeatureUI

/// Where the renderer takes over from the still splash (`LaunchSplashView.show`).
@MainActor
struct SplashSwapTests {
    /// The swap lays the app out, and a window that changed size ends the splash in there: nothing of the
    /// renderer is shown, and it is freed, which its own thread would prevent had it started.
    @Test(arguments: [true, false]) func aSplashThatEndsInTheSwapShowsNoRenderer(dives: Bool) throws {
        weak var freed: SplashRenderer?
        try autoreleasepool {
            let (window, view, renderer) = try make(folds: true, dives: dives)
            defer { window.isHidden = true }
            freed = renderer
            var ended = false
            view.onResize = { ended = true }
            view.frame.size.width -= 40
            #expect(!ended)
            #expect(!view.show(renderer, while: { !ended }))
            #expect(ended)
            #expect(renderer.layer.superlayer == nil)
            #expect(view.cover.opacity == 1)
            #expect(view.cover.animation(forKey: LaunchSplashView.underKey) == nil)
        }
        #expect(freed == nil)
    }

    /// A swap that comes late, at the dive's start or past it, still leaves the still splash there for a moment.
    @Test func aLateSwapKeepsTheStillSplashAWhile() throws {
        let (window, view, renderer) = try make(folds: false, startsIn: -0.2)
        defer { window.isHidden = true; renderer.cancel() }
        let now = CACurrentMediaTime()
        #expect(view.show(renderer, while: { true }))
        let under = try #require(view.cover.animation(forKey: LaunchSplashView.underKey))
        #expect(under.beginTime + under.duration >= now + FixedChoices.splashRendererLead / 2 - 0.001)
    }

    /// The first run's splash never opens: the still splash stays until the window goes.
    @Test func withoutADiveItStays() throws {
        let (window, view, renderer) = try make(folds: true, dives: false)
        defer { window.isHidden = true; renderer.cancel() }
        #expect(view.show(renderer, while: { true }))
        #expect(view.cover.opacity == 1 && !view.cover.isHidden)
        #expect(view.cover.animation(forKey: LaunchSplashView.underKey) == nil)
    }

    private func make(folds: Bool, dives: Bool = true, startsIn: CFTimeInterval = 60) throws -> (UIWindow, LaunchSplashView, SplashRenderer) {
        try #require(MTLCreateSystemDefaultDevice() != nil)
        let scale = UITraitCollection.current.displayScale
        let art = try #require(SplashArt.draw(theme: .dawn, scale: scale))
        let foldArt = try #require(SplashFoldArt.draw(theme: .dawn, scale: scale))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let view = LaunchSplashView(art: art, fold: nil)
        let host = UIViewController()
        host.view = view
        window.rootViewController = host
        window.isHidden = false
        window.layoutIfNeeded()
        CATransaction.flush()
        let layout = try #require(view.layout)
        let kit = try SplashKit(art: { art }, fold: { foldArt }, cacheDirectory: nil)
        let renderer = try SplashRenderer.make(surface: SplashLayer(layout: layout), kit: kit, layout: layout, t0: CACurrentMediaTime() + startsIn,
                                               slow: 1, wanted: SplashFlag(), folds: folds, dives: dives, grained: false, onFinish: { _ in })
        return (window, view, renderer)
    }

    /// The swap is on its way to the screen before the renderer's own thread may draw, also when other
    /// layer changes of the same turn are still open. Left in that open transaction it waited for the
    /// turn's end: a blocked main thread then took the still splash away with nothing in the renderer's
    /// layer, and the app showed through.
    @Test(arguments: [true, false]) func theSwapIsCommittedBeforeTheRendererRuns(folds: Bool) throws {
        let (window, view, renderer) = try make(folds: folds)
        defer { window.isHidden = true; renderer.cancel() }
        // Something else changed in this turn: its transaction is open.
        window.layer.zPosition = 1
        #expect(view.show(renderer, while: { true }))
        // A layer has a presentation only once it was committed.
        #expect(renderer.layer.presentation() != nil, "the swap waits for the end of the turn")
        // The still splash is under the renderer's layer, and only the render server's clock takes it away,
        // as the dive starts.
        #expect(!renderer.layer.presentsWithTransaction)
        #expect(!view.cover.isHidden)
        #expect(view.cover.presentation()?.opacity == 1)
        #expect(view.layer.sublayers?.last === renderer.layer)
        #expect(view.cover.opacity == 0)
        let under = try #require(view.cover.animation(forKey: LaunchSplashView.underKey))
        #expect(abs(under.beginTime + under.duration - renderer.t0) < 0.001)
    }
}
#endif
