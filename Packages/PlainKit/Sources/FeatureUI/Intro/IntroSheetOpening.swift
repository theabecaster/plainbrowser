import BrowserCore
import CoreGraphics
import Foundation
import Soundtrack

/// How the hole in the icon's paper grows on a first run (`IntroSheetView`): a circle from its first
/// frame to its last, hidden whole behind the mark as it starts, past the farthest corner as it ends.
///
/// The ring is cut off at the crease and has the stem on the other side. So the hole starts a little toward
/// the stem, where the whole of it fits behind the paper, and its centre glides to the ring's while it grows.
/// It passes the stem's foot within `FixedChoices.introSheetClearsMark`, then opens faster and faster.
nonisolated struct IntroSheetOpening {
    let layout: SplashLayout

    /// The first circle in the icon's canvas: the largest between the ring's edge and the crease, two units
    /// inside both, and how far its centre lies from the ring's, away from the crease.
    static let hiddenRadius = (StemGeometry.outer + StemGeometry.creaseDistance) / 2 - 2
    static let hiddenShift = (StemGeometry.outer - StemGeometry.creaseDistance) / 2

    private let startRadius: CGFloat
    /// Points a share of the time, at first; the rest comes with its cube.
    private let first: CGFloat
    private let more: CGFloat

    init(layout: SplashLayout) {
        self.layout = layout
        let c = layout.center, u = layout.unit
        startRadius = Self.hiddenRadius * u
        let end = hypot(max(c.x, layout.size.width - c.x), max(c.y, layout.size.height - c.y)) + 24
        // The stem's foot, seen from the first centre, and a little room.
        let shift = SplashGeometry.normal * -Self.hiddenShift
        let foot = CGPoint(x: -StemGeometry.outer, y: StemGeometry.outer + StemGeometry.stemDrop) - shift
        let clear = hypot(foot.x, foot.y) * u + 5
        first = (clear - startRadius) * CGFloat(FixedChoices.introSheetOpening / FixedChoices.introSheetClearsMark)
        more = max(end - startRadius - first, 0)
    }

    var start: CGRect { circle(at: 0) }
    var end: CGRect { circle(at: 1) }

    /// The hole at a share of the opening's time.
    func circle(at share: Double) -> CGRect {
        let r = radius(at: share), c = center(at: share)
        return CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)
    }

    func radius(at share: Double) -> CGFloat {
        let u = CGFloat(min(max(share, 0), 1))
        return startRadius + first * u + more * u * u * u
    }

    /// Over the hole's first 160 points, at most a tenth as fast as its edge: never seen as a movement of its own.
    func center(at share: Double) -> CGPoint {
        let left = 1 - SplashTimeline.smooth(Double((radius(at: share) - startRadius) / 160))
        return layout.center + SplashGeometry.normal * (-Self.hiddenShift * layout.unit * CGFloat(left))
    }

    /// The hole's shadow at a share of the time.
    func shade(at share: Double) -> Shade {
        Shade(radius: radius(at: share), band: radius(at: share) - StemGeometry.outer * layout.unit)
    }

    /// The icon's paper throws its shadow on the paper below, away from the one light at the top left: widest
    /// and darkest under that edge, next to nothing under the opposite one, changing evenly between. Never wider
    /// than the paper that shows round the ring (`band`), which it filled as a gray rim.
    struct Shade {
        let width: CGFloat
        let opacity: Double
        /// A radial gradient in the hole's own square: its centre, its corner and its stops.
        let center: CGPoint
        let corner: CGPoint
        let stops: [Double]

        /// The colors' shares at `stops`: a soft step.
        static let shares = [0, 0.26, 0.74, 1]

        init(radius: CGFloat, band: CGFloat) {
            let room = max(band, 0)
            width = min(14, room * 0.8)
            opacity = Double(min(room / 6, 1))
            let away = CGPoint(x: CGFloat(SplashFold.away.x), y: CGFloat(SplashFold.away.y)).unit, off = width * 0.4
            let reach = radius + off
            center = CGPoint(x: 0.5, y: 0.5) + away * (off / (2 * radius))
            corner = center + CGPoint(x: reach / (2 * radius), y: reach / (2 * radius))
            let near = Double(max(width, 0.01) / reach)
            stops = [0, 1.0 / 3, 2.0 / 3, 1].map { 1 - near * (1 - $0) }
        }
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
