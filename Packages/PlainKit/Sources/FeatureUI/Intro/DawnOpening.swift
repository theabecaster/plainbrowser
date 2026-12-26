#if canImport(UIKit)
import BrowserCore
import CoreGraphics
import SwiftUI

/// How the first page's dawn comes out of the mark (docs/decisions.md, "First run: one logo"): a band all
/// round the ring, centred on the mark's own window and going with it, until it is clearly larger than the
/// mark; then it takes its place on the page. Small, it has no sun of its own: the one in the mark's window
/// is the only one. Its own comes up as the picture opens.
///
/// It runs on the mark's own spring (`IntroMotion.dawn`), so the two move as one.
struct DawnOpening {
    /// The ring's centre and its outer radius in the view, as the mark starts and at its place.
    let from: (center: CGPoint, radius: CGFloat)
    let to: (center: CGPoint, radius: CGFloat)
    let target: DawnView.Scene

    /// One picture on the way: the dawn, and how much of its sun is there.
    typealias Moment = (scene: DawnView.Scene, sun: CGFloat)

    /// The first band's width, in shares of the ring's radius.
    static let band: CGFloat = 0.02

    private static func smooth(_ x: CGFloat) -> CGFloat { CGFloat(SplashTimeline.smooth(Double(x))) }
    private static func mix(_ a: CGFloat, _ b: CGFloat, _ s: CGFloat) -> CGFloat { a + (b - a) * s }

    /// When the page's own sun starts to come up: once the picture is one and a half times the ring both ways,
    /// and never before the mark is well on its way. A low window (a phone on its side) gets there later.
    private var sunrise: CGFloat {
        let side = min(target.frame.width, target.frame.height) / 2, start = from.radius * (1 + Self.band)
        let gains = side - start - 1.5 * (to.radius - from.radius)
        return gains > 0 ? min(max((1.5 * from.radius - start) / gains, 0.42), 0.7) : 0.7
    }

    /// The dawn when the mark is `s` of its way along.
    func moment(at s: CGFloat) -> Moment {
        let mix = Self.mix, start = from.radius * (1 + Self.band)
        let ring = CGPoint(x: mix(from.center.x, to.center.x, s), y: mix(from.center.y, to.center.y, s))
        let half = CGSize(width: mix(start, target.frame.width / 2, s), height: mix(start, target.frame.height / 2, s))
        let away = Self.smooth((s - 0.22) / 0.78)
        let center = CGPoint(x: ring.x + (target.frame.midX - to.center.x) * away, y: ring.y + (target.frame.midY - to.center.y) * away)
        var scene = target
        scene.frame = CGRect(x: center.x - half.width, y: center.y - half.height, width: 2 * half.width, height: 2 * half.height)
        scene.cornerRadius = mix(min(half.width, half.height), target.cornerRadius, Self.smooth((s - 0.12) / 0.75))
        // The mark's own horizon, seen past the ring, goes over into the page's.
        scene.horizon = mix((1 + StemGeometry.horizon) / 2, target.horizon, s)
        scene.rise = mix(-0.6, target.rise, Self.smooth((s - 0.35) / 0.65))
        return (scene, Self.smooth((s - sunrise) / 0.3))
    }

    /// The moments, evenly spaced over `duration`: the spring's way there, the last one the page's own scene.
    static let duration: CFTimeInterval = 1.4
    static let steps = 84

    func moments() -> [Moment] {
        let spring = Spring(duration: IntroMotion.dawnDuration, bounce: 0)
        return (0...Self.steps).map { i in
            guard i < Self.steps else { return (target, 1) }
            return moment(at: spring.value(target: 1.0, initialVelocity: 0, time: Self.duration * Double(i) / Double(Self.steps)))
        }
    }
}
#endif
