import BrowserCore
import CoreGraphics
import Foundation
import Soundtrack

/// How the hole in the icon's paper grows on a first run (`IntroSheetView`): a circle round the
/// ring's centre, just inside the ring's outer edge as it starts, past the farthest corner as it ends.
///
/// It comes out from under the ring all round at the same moment. The ring is cut off at the crease, so
/// at that corner the first circle is not covered: it comes in there within `FixedChoices.introCornerFade`.
/// Started small enough to be covered whole, it showed at that corner alone for five frames, like a
/// scrap of paper in the fold.
nonisolated struct IntroSheetOpening {
    let layout: SplashLayout

    /// Where the hole starts, and the dawn after it, in the icon's canvas: four units (a point on the
    /// splash) inside the ring's edge.
    static let ring = StemGeometry.outer - 4

    private var startRadius: CGFloat { Self.ring * layout.unit }
    private var endRadius: CGFloat {
        let c = layout.center
        return hypot(max(c.x, layout.size.width - c.x), max(c.y, layout.size.height - c.y)) + 24
    }

    var start: CGRect { circle(at: 0) }
    var end: CGRect { circle(at: 1) }

    /// The hole at a share of the opening's time.
    func circle(at share: Double) -> CGRect {
        let r = radius(at: share), c = layout.center
        return CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)
    }

    /// Out from under the ring at once, slowly, then faster and faster off the screen.
    func radius(at share: Double) -> CGFloat {
        let u = min(max(share, 0), 1)
        let way: Double = 0.12 * u + 0.3 * u * u + 0.58 * u * u * u
        return startRadius + (endRadius - startRadius) * CGFloat(way)
    }

    /// The share of the time after which the hole is `distance` points wide from its centre.
    func share(reaching distance: CGFloat) -> Double {
        var low = 0.0, high = 1.0
        for _ in 0..<24 {
            let middle = (low + high) / 2
            if radius(at: middle) < distance { low = middle } else { high = middle }
        }
        return high
    }

    /// The opening's haptics, from its start: taps closer and closer together, as in
    /// the dive (`SplashHaptics.dive`), the last as the hole passes the screen's farthest edge.
    func haptics(slow k: Double = 1) -> HapticCue {
        let n = max(FixedChoices.introSheetHapticTaps, 2), c = layout.center
        let edge = max(c.x, layout.size.width - c.x, c.y, layout.size.height - c.y)
        let strength = FixedChoices.introSheetHapticIntensity, sharp = FixedChoices.introSheetHapticSharpness
        let length = share(reaching: edge) * FixedChoices.introSheetOpening
        let taps = (0..<n).map { i -> HapticCue.Tap in
            let u = Double(i) / Double(n - 1)
            return HapticCue.Tap(
                time: length * pow(u, FixedChoices.splashDiveHapticSpacing) * k,
                intensity: strength.from + (strength.to - strength.from) * u,
                sharpness: sharp.from + (sharp.to - sharp.from) * u
            )
        }
        return HapticCue("introSheet", taps: taps)
    }
}
