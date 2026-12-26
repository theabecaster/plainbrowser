import Foundation
import SwiftUI
import simd

/// The ink that fills the window as private comes, and drains as it is left: plain numbers, the same for
/// the render server (which carries the picture and the ink), the renderer's thread (which draws the
/// surface), the clock and the haptics (docs/decisions.md, "Private pours in as ink").
///
/// One number says where a change is, its `share`: 0 regular, 1 private, the way between them the
/// surface's height. The way is a little longer than the window at both ends, so the surface leaves it
/// moving and never comes to rest in sight.
nonisolated enum InkFill {
    /// The band round the surface that the GPU draws, in points from its top: what the ink casts on the
    /// page and the crests, then ink that is one color to the band's foot. Everything else is plain layers.
    enum Band {
        /// From the band's top to the surface at rest.
        static let above: CGFloat = 60
        static let height: CGFloat = 114
        /// Where the old picture ends, under the lowest trough and well inside the ink.
        static let seam: CGFloat = 96
    }

    /// The ways of one window: where the surface is for a share.
    struct Path: Equatable, Sendable {
        var height: CGFloat

        /// Below the surface the ink is whole for a while, then clears to the page over this much.
        var clearing: CGFloat { height * 0.32 }
        /// The surface at share 1: well over the top, the last of the ink fading as it gets there (`body`).
        private var top: CGFloat { -(Band.height - Band.above) - clearing * 0.35 }
        /// The surface at share 0, so that it leaves the foot of the window at speed.
        private var foot: CGFloat { height + Band.above + height * 0.12 }

        /// The surface's height in the window, y down.
        func level(_ share: CGFloat) -> CGFloat { foot + (top - foot) * share }
        func share(at level: CGFloat) -> CGFloat { (level - foot) / (top - foot) }

        /// Where a pour starts, its first shade just under the window's foot, and where a drain starts, the
        /// surface just over the window's top.
        var pours: CGFloat { share(at: height + 26) }
        var drains: CGFloat { share(at: -8) }
        /// How much of the ink under the surface is there: whole until the surface is out over the top, then
        /// it dries to the paper under it.
        func body(_ share: CGFloat) -> CGFloat {
            let out = self.share(at: -Band.above)
            return min(max((1 - share) / (1 - out), 0), 1)
        }
        /// A drain is over: the crests are out of the window.
        var isEmpty: CGFloat { share(at: height + Band.above) }
        /// A pour is over: what is left of the ink is under one level of 255.
        static let isFull: CGFloat = 0.985
    }

    // MARK: Time

    /// A change from where the surface stands to one of the ends, on the media clock.
    struct Move: Equatable, Sendable {
        var from: Double
        var toPrivate: Bool
        /// Shares a second, at the start.
        var velocity: Double
        /// Media time.
        var start: Double
        /// Films run it slower.
        var pace = 1.0
        /// The rock the change before this one had, still settling.
        var rocked: Double?

        var to: Double { toPrivate ? 1 : 0 }
        /// The whole change, or the shorter time of a shorter way.
        var duration: TimeInterval {
            let whole = toPrivate ? InkFill.pour : InkFill.drain
            return whole * max(0.5, min(1, abs(to - from) / 0.8)).squareRoot() / pace
        }
        /// Still on its way at the end: past the window by then, so nothing is seen to stop.
        private var last: Double { (toPrivate ? InkFill.pourLeaves : -InkFill.drainLeaves) * pace }

        /// One cubic from the speed it has to the speed it leaves with (Hermite).
        func share(at time: Double) -> Double {
            let t = duration, u = min(max((time - start) / t, 0), 1), v = 1 - u
            return from * v * v * (1 + 2 * u) + to * u * u * (3 - 2 * u) + velocity * t * u * v * v - last * t * u * u * v
        }

        func speed(at time: Double) -> Double {
            let t = duration, u = min(max((time - start) / t, 0), 1)
            return 6 * u * (1 - u) * (to - from) / t + velocity * (1 - u) * (1 - 3 * u) + last * u * (3 * u - 2)
        }

        /// Seconds from the start until the surface passes `share`; nil when it does not.
        func time(passing share: Double) -> TimeInterval? {
            guard toPrivate ? from < share && share < 1 : from > share && share > 0 else { return nil }
            var low = 0.0, high = duration
            // It turns round at most once, away from its end: what is ahead is passed once.
            for _ in 0..<40 {
                let mid = (low + high) / 2, value = self.share(at: start + mid)
                if toPrivate ? value < share : value > share { low = mid } else { high = mid }
            }
            return high
        }

        /// How far the surface leans at `time`: once to each side, less each time.
        func rock(at time: Double) -> Double {
            func one(_ since: Double, _ way: Double) -> Double {
                let t = max(0, since) * pace
                return way * sin(2 * .pi * t / InkFill.rockPeriod) * exp(-t / InkFill.rockSettles)
            }
            let way = toPrivate ? 1.0 : -1
            return one(time - start, way) + (rocked.map { one(time - $0, -way) } ?? 0)
        }
    }

    /// The whole of each way. The surface itself crosses the window in about 0.4 s; the rest of a pour is
    /// the ink clearing. Draining is a touch quicker: nobody waits to leave.
    static let pour = 0.66
    static let drain = 0.48
    /// Shares a second at the start and at the end. In: off at once under the finger, then a clear ease into
    /// the top. Out: it hangs for a frame or two, falls faster and faster, and runs out.
    static let pourStarts = 3.2
    static let pourLeaves = 0.3
    static let drainStarts = 0.1
    static let drainLeaves = 3.0

    // MARK: Surface

    static let rockPeriod = 0.62
    static let rockSettles = 0.26

    /// What of the look is on, for the stills that compare its steps.
    struct Look: Equatable, Sendable {
        /// The one main wave's height at its highest, midway, in points.
        var wave: Double = 9
        /// A longer, lower one that is never noticed: only that no two crests are alike.
        var second: Double = 4
        /// The light along the crest, the shade it casts, the soft highlight under the crest, and
        /// the far edge behind it.
        var rim: Float = 0.5
        var shade: Float = 0.24
        var highlight: Float = 0.06
        var back: Float = 0
    }

    /// The main wave's length: longer in a wide window, so it shows a few waves and no pattern.
    static func length(in width: CGFloat) -> Double { 320 * min(1.45, max(1, 1 + (Double(width) - 402) / 1100)) }
    /// The rock's strength. It has settled by a third at its first turn: one side then stands about 26 points
    /// over the other on a phone, 36 in a wide window.
    static func lean(in width: CGFloat) -> Double { min(31, max(22, 22 + (Double(width) - 402) / 60)) }

    /// How high the waves are with the surface at `level`: nearly flat at the foot of the window, highest
    /// about the middle, calm again toward the top.
    static func swell(at level: CGFloat, of height: CGFloat) -> Double {
        let up = Double(min(max(1 - level / height, 0), 1))
        func smooth(_ t: Double) -> Double { t * t * (3 - 2 * t) }
        return up < 0.5 ? 0.12 + 0.88 * smooth(up * 2) : 0.35 + 0.65 * smooth((1 - up) * 2)
    }

    /// The surface at `share` and `time`, ready for the shader. `mirrored`: right to left, the rock only.
    static func uniforms(
        _ move: Move, at time: Double, look: Look, size: CGSize, scale: CGFloat, mirrored: Bool, colors: Colors
    ) -> InkFillUniforms {
        let share = min(max(move.share(at: time), 0), 1), path = Path(height: size.height)
        let swell = swell(at: path.level(CGFloat(share)), of: size.height)
        let lean = move.rock(at: time) * lean(in: size.width) * (mirrored ? -1 : 1)
        let length = length(in: size.width)
        // They travel with the surface's own way, so they slow as it settles and go back as it does.
        return InkFillUniforms(
            view: SIMD4(Float(size.width), Float(Band.above), Float(scale), Float(Band.height)),
            wave: SIMD4(Float(look.wave * swell), Float(2 * .pi / length), Float(2 * .pi * (0.62 * share + 0.1)), Float(lean)),
            second: SIMD4(Float(look.second * swell), Float(2 * .pi / (length * 1.73)), Float(2 * .pi * (0.35 * share + 0.3)), look.back),
            light: SIMD4(look.rim, look.shade, look.highlight, 0),
            ink: SIMD4(colors.ink, 1),
            lit: SIMD4(colors.light, 1),
            far: SIMD4(colors.far, 1)
        )
    }

    /// The surface's height over its resting place at `x`, as the shader works it out (tests, pictures).
    static func height(at x: CGFloat, _ u: InkFillUniforms) -> CGFloat {
        let half = u.view.x / 2, x = Float(x)
        return CGFloat(u.wave.x * sin(u.wave.y * x - u.wave.z) + u.second.x * sin(u.second.y * x + u.second.z) + u.wave.w * (x - half) / half)
    }

    /// sRGB, 0 to 1.
    struct Colors: Equatable, Sendable {
        var ink: SIMD3<Float>
        var light: SIMD3<Float>
        var far: SIMD3<Float>
    }
}
