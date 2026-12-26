import CoreGraphics
import Foundation
import simd

/// The corner's paper as it bends, seen along the crease: one sheet, so one curve. The renderer's strip
/// and Core Animation's (`SplashFoldStrips`) both take every place, height and slope from here, so there is
/// one fold however it is drawn (docs/decisions.md, "Launch splash: one sheet of paper").
///
/// Lengths are the caller's (points in the splash, canvas units in the intro's mark). A piece of the
/// paper is named by how far from the ring's centre it lies along the crease's normal while flat. From
/// `start` on, over `length`, the paper turns by `angle` in all, and its slope changes smoothly at both
/// ends, so there is no line where the bend begins. Past the bend it is straight.
nonisolated struct SplashFoldShape {
    /// Where a piece of paper is: along the normal, its height, and how far it has turned (radians).
    typealias Place = (along: Float, height: Float, turned: Float)

    let start: Float
    let length: Float
    let angle: Float
    /// The bend's sums of cosine and sine over its own length, from 0 to 1.
    private let run: [SIMD2<Float>]
    private static let steps = 64

    init(start: Float, length: Float, angle: Float) {
        self.start = start
        self.length = max(length, 1e-4)
        self.angle = angle
        var run: [SIMD2<Float>] = [.zero]
        run.reserveCapacity(Self.steps + 1)
        for i in 0..<Self.steps {
            let turned = Self.slope((Float(i) + 0.5) / Float(Self.steps)) * angle
            run.append(run[i] + SIMD2(cos(turned), sin(turned)) / Float(Self.steps))
        }
        self.run = run
    }

    /// The share of the whole turn taken `u` of the way through the bend: a smooth step.
    static func slope(_ u: Float) -> Float { u * u * (3 - 2 * u) }

    func place(_ paper: Float) -> Place {
        guard paper > start else { return (paper, 0, 0) }
        let u = min((paper - start) / length, 1), at = u * Float(Self.steps)
        let i = min(Int(at), Self.steps - 1)
        let bent = simd_mix(run[i], run[i + 1], SIMD2(repeating: at - Float(i))) * length
        let past = max(paper - start - length, 0), turned = Self.slope(u) * angle
        return (start + bent.x + past * cos(turned), bent.y + past * sin(turned), turned)
    }

    /// The piece of paper that stands upright: past it the sheet hangs back over the ring, underside up.
    /// Nil while none of it does.
    var upright: Float? {
        guard angle > .pi / 2 else { return nil }
        var low: Float = 0, high: Float = 1
        for _ in 0..<20 {
            let middle = (low + high) / 2
            if Self.slope(middle) * angle < .pi / 2 { low = middle } else { high = middle }
        }
        return start + length * high
    }
}

nonisolated extension SplashFold {
    /// Where the paper may bend at all, in canvas units from the ring's centre along the crease's normal:
    /// just outside the window's edge, so the window stays the still ring's, a circle that nothing moves.
    /// Between here and the crease the ring follows the corner a little.
    static let bendsFrom = StemGeometry.inner + 2.5
    /// How long the bend is as the corner lifts (canvas units): nearly all of the corner, a soft leaf. It
    /// tightens from there to a crease.
    static let bendLength: CGFloat = 92
    /// The bend's length halfway through the turn.
    static let bendHeld: CGFloat = 46

    /// The corner's shape at `progress` of the turn, with `unit` lengths to a canvas unit. The bend starts
    /// near the corner's tip, so coral shows first there, and travels to the crease; it is wide while the
    /// paper is up and tightens as it is pressed down. Its middle is then the crease, so the corner lies
    /// where the icon has it.
    static func shape(_ progress: Double, unit: CGFloat) -> SplashFoldShape {
        // Seen from above, the first of the lift hardly shows, so it is given less of the time.
        let p = pow(min(max(progress, 0), 1), 0.8)
        let crease = StemGeometry.creaseDistance, tip = StemGeometry.outer
        /// The turn's own curve already eases both ends; this only softens the joins.
        func eased(_ x: Double) -> Double { let u = min(max(x, 0), 1); return 0.55 * u + 0.45 * SplashTimeline.smooth(u) }
        let open = SplashTimeline.smooth(p / 0.55)
        let press = SplashTimeline.smooth((p - 0.45) / 0.55)
        let length = (bendLength + (bendHeld - bendLength) * open) * (1 - press)
        let settled = max(crease - length / 2, bendsFrom)
        let start = settled + (tip - 34 - settled) * (1 - eased(p / 0.5))
        let angle = Double.pi * eased(p / 0.97)
        return SplashFoldShape(start: Float(start * unit), length: Float(length * unit), angle: Float(angle))
    }
}

/// Mirrors `Uniforms` in `splashFoldShaderSource`, field for field.
nonisolated struct SplashFoldUniforms {
    var view: SIMD4<Float>
    var ring: SIMD4<Float>
    var bend: SIMD4<Float>
    var rect: SIMD4<Float>
    var tile: SIMD4<Float>
    var shade: SIMD4<Float>
    var span: SIMD4<Float>
    var back0: SIMD4<Float>
    var back1: SIMD4<Float>
    var back2: SIMD4<Float>
    var back3: SIMD4<Float>
    var shadow: SIMD4<Float>
    var deep: SIMD4<Float>
}

/// The corner's one shadow while it is up, drawn alike by the renderer and Core Animation.
nonisolated extension SplashFold {
    /// How dark it is close to the paper, and how much of that is left over the window (the dawn is far
    /// behind the ring) and on the field.
    static let castStrength: Float = 0.34
    static let castOverWindow: Float = 0.5
    static let castOffMark: Float = 0.7
    /// How far it slides away from the light for each unit of height, and how soft it is lying down and
    /// for each unit of height (points).
    static let castReach: Float = 0.45
    static let castSoft: (rest: Float, rise: Float) = (1.6, 0.42)
    /// How far the paper's own side goes toward the shade's color where no light reaches it: paper lets
    /// some through, so it stays warm and pale. The underside takes all of it (`deep`).
    static let paperShade: Float = 0.62

    /// The underside's color in the shade: its own free edge, darker, so it never turns gray.
    static func deep(_ theme: SplashTheme) -> SplashColor {
        let c = theme.curl[theme.curl.count - 1]
        return SplashColor(r: c.r * 0.42, g: c.g * 0.42, b: c.b * 0.42)
    }
    /// The pieces of paper the shadow is summed from, and the strip's rows in the bend.
    static let casters = 14
    static let bendRows = 48

    /// How much of the shadow is the resting fold's own picture: all of it as the corner lands.
    static func resting(_ progress: Double) -> Double { SplashTimeline.smooth((progress - 0.72) / 0.27) }

    /// Down and right, away from the light, as the splash's other shadows fall.
    static let away = SIMD2<Float>(0.35, 0.6)

    /// How dark the cast shadow is at `progress`: with how much of the corner hangs over the ring, until
    /// the resting one has taken over.
    static func cast(_ progress: Double, shape: SplashFoldShape, unit: Float) -> Float {
        let over = Float(StemGeometry.outer) * unit - (shape.upright ?? .greatestFiniteMagnitude)
        return castStrength * min(max(over / (24 * unit), 0), 1) * Float(1 - resting(progress))
    }

    /// The strip's rows at `shape`, in points: the flat paper up to the bend, the bend, and straight on
    /// past the tip. The first `rising` of them face the viewer; the rest, from the same row on, hang over
    /// the ring, and the shadows fall between the two.
    static func stripRows(_ shape: SplashFoldShape, unit: Float, margin: Float) -> (rows: [SIMD4<Float>], rising: Int) {
        let from = Float(bendsFrom) * unit - 2 * margin, tip = Float(StemGeometry.outer) * unit + 1
        let bendEnd = shape.start + shape.length
        var papers = [min(from, shape.start)]
        for i in 0...bendRows { papers.append(min(shape.start + shape.length * Float(i) / Float(bendRows), tip)) }
        papers += [max((bendEnd + tip) / 2, min(bendEnd, tip)), tip]
        var rising = papers.count
        if let upright = shape.upright, upright < tip {
            rising = papers.firstIndex { $0 >= upright } ?? papers.count
            papers.insert(upright, at: rising)
            rising += 1
        }
        return (papers.map { paper in
            let place = shape.place(paper)
            return SIMD4(paper, place.along, place.height, place.turned)
        }, rising)
    }

    /// The rows the shadow is summed from: the paper that hangs over the ring.
    static func castRows(_ shape: SplashFoldShape, unit: Float) -> [SIMD4<Float>] {
        let outer = Float(StemGeometry.outer) * unit, n = SplashGeometry.normal
        let normal = SIMD2(Float(n.x), Float(n.y)), axis = SIMD2(-normal.y, normal.x)
        let slide = simd_dot(away, normal) * castReach, slip = simd_dot(away, axis) * castReach
        let from = min(shape.upright ?? outer, outer)
        return (0..<casters).map { i in
            let paper = from + (outer - from) * Float(i) / Float(casters - 1)
            let place = shape.place(paper), height = max(place.height, 0)
            return SIMD4(place.along + height * slide, height * slip, max(outer * outer - paper * paper, 0).squareRoot(),
                         castSoft.rest * unit / Float(SplashLayout.unit) + castSoft.rise * height)
        }
    }

    /// The fold's uniforms at `progress` of the turn.
    static func uniforms(at progress: Double, shape: SplashFoldShape, layout: SplashLayout, theme: SplashTheme) -> SplashFoldUniforms {
        let u = Float(layout.unit), n = SplashGeometry.normal, outer = Float(StemGeometry.outer) * u
        let rect = SplashFoldArt.capFrame(scale: layout.scale).offsetBy(dx: layout.markRect.minX, dy: layout.markRect.minY)
        func box(_ r: CGRect) -> SIMD4<Float> { SIMD4(Float(r.minX), Float(r.minY), Float(r.width), Float(r.height)) }
        func color(_ c: SplashColor) -> SIMD4<Float> { SIMD4(Float(c.r), Float(c.g), Float(c.b), Float(c.a)) }
        let from = Float(bendsFrom) * u - 1
        return SplashFoldUniforms(
            view: SIMD4(Float(layout.size.width / 2), Float(layout.size.height / 2), Float(layout.size.width), Float(layout.size.height)),
            ring: SIMD4(Float(layout.center.x), Float(layout.center.y), outer, Float(layout.holeRadius)),
            bend: SIMD4(Float(n.x), Float(n.y), Float(StemGeometry.creaseDistance) * u, Float(eye)),
            rect: box(rect), tile: box(layout.tileRect),
            shade: SIMD4(cast(progress, shape: shape, unit: u), Float(resting(progress)), castOverWindow, castOffMark),
            span: SIMD4((outer * outer - from * from).squareRoot() + 1, progress <= 0 ? .greatestFiniteMagnitude : shape.start, 0, 0),
            back0: color(theme.curl[0]), back1: color(theme.curl[1]), back2: color(theme.curl[2]), back3: color(theme.curl[3]),
            shadow: color(theme.flapShade), deep: color(deep(theme))
        )
    }
}
