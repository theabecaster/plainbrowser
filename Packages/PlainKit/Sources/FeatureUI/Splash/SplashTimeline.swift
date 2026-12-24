import BrowserCore
import Soundtrack
import CoreGraphics
import Foundation
import simd

/// Mirrors `Uniforms` in SplashShader.swift, field for field.
nonisolated struct SplashUniforms {
    /// Screen centre and size (points).
    var view: SIMD4<Float>
    /// The ring's centre, the window's radius, unused.
    var hole: SIMD4<Float>
    /// The pivot the camera closes in on, the zoom, the eye's distance.
    var cam: SIMD4<Float>
    /// The fold line's radius, the roll's radius, the most the rim wraps, how much of it has lifted.
    var curl: SIMD4<Float>
    /// The crease's normal, its distance from the centre and the ring's outer radius (points).
    var flap: SIMD4<Float>
    /// The mark's picture and the dawn's on the screen: origin and size.
    var tile: SIMD4<Float>
    var vtile: SIMD4<Float>
    /// The dawn's opacity and zoom, the depth's strength, and 1 while nothing has moved yet.
    var shade: SIMD4<Float>
    /// The sheet's shadow in the opening: offset, blur, and the opening's radius.
    var depth: SIMD4<Float>
    /// The rolled rim: its outer reach, its shadow's strength on the sheet, how far it has rolled.
    var lip: SIMD4<Float>
    /// The paper's underside, crease to free edge.
    var back0: SIMD4<Float>
    var back1: SIMD4<Float>
    var back2: SIMD4<Float>
    var back3: SIMD4<Float>
    /// The rim's shadow color on the sheet.
    var shadeColor: SIMD4<Float>
    /// The paper's grain: where its tile starts, tiles per point, and its strength.
    var grain: SIMD4<Float>
}

/// The dive's choreography, in seconds after it starts. Pure math: no Metal, no views.
///
/// 0.00–0.12  the dawn in the window comes a little nearer and clears: the app is behind it
/// 0.02–0.26  the window's cut edge lifts and turns back, underside up (the icon's fold, all
///            the way round, except under the fold that is already there)
/// 0.10–0.66  the camera goes through: the opening grows around its pivot until it has cleared
///            the screen, and the app settles from a little large to its size
/// 0.00–0.38  the sheet's shadow lies in the opening, then lifts as the app comes up into the light
nonisolated struct SplashTimeline: Sendable {
    static let duration = FixedChoices.splashDive
    static let dawnClear = 0.12
    static let curlStart = 0.02
    static let curlEnd = 0.26
    static let diveStart = 0.10
    static let depthIn = 0.10
    static let depthOut = diveStart + (duration - diveStart) * 0.5
    /// How much nearer the dawn comes as it clears.
    static let dawnZoom: Float = 0.3
    /// How far the fold line travels out from the window's edge, the roll's radius as it starts
    /// and ends, and how far round the rim wraps (points; degrees). A third of the ring's band:
    /// a narrow turned edge, so the icon's own fold stays the mark's one strong accent.
    static let foldReach: Float = 8
    static let roll: (from: Float, to: Float) = (1.0, 1.8)
    static let wrap: (from: Float, to: Float) = (100, 172)
    /// The roll flattens as the camera closes in: its radius falls with the zoom to this power,
    /// so at ten times the size the turned edge is flat paper lying back, not a tube.
    static let rollFlattening: Float = 0.6
    /// Eye distance in points: the rim rises toward the viewer as it passes.
    static let eye: Float = 500
    /// The rim's shadow on the sheet beside it: lighter than the icon's flap shadow, it is a
    /// smaller fold.
    static let lipShadow: Float = 0.24
    /// The sheet's shadow in the opening (points), as the Core Animation iris draws it.
    static let depthOffset = SIMD2<Float>(Float(SplashIrisArt.shadowOffset.width), Float(SplashIrisArt.shadowOffset.height))
    static let depthBlur = Float(SplashIrisArt.shadowBlur)

    let layout: SplashLayout
    let theme: SplashTheme
    /// The field has the paper's grain.
    var textured = false

    /// The zoom at `t`. Zooming reads as constant speed when the scale moves evenly in log space,
    /// so the exponent eases (smoothstep): the opening grows gently, rushes through the screen's
    /// edges, then lands.
    static func zoom(at t: Double, end: Double) -> Double {
        let u = smooth((t - diveStart) / (duration - diveStart))
        return exp(log(max(end, 1)) * u)
    }

    /// The zoom's keyframes for Core Animation, `steps + 1` of them, evenly spaced over the dive.
    static func zoomKeyframes(end: Double, steps: Int = 48) -> [Double] {
        (0...steps).map { i in
            zoom(at: diveStart + (duration - diveStart) * Double(i) / Double(steps), end: end)
        }
    }

    /// How strong the opening's depth is at `t`: in as the dawn clears, out as the hole opens.
    static func depth(at t: Double) -> Double {
        let rise = smooth(t / depthIn)
        let u = clamp((t - diveStart) / (depthOut - diveStart))
        return rise * (1 - u * u)
    }

    /// How much of the dawn is left at `t`.
    static func dawn(at t: Double) -> Double { 1 - smooth(t / dawnClear) }

    static func clamp(_ x: Double) -> Double { min(max(x, 0), 1) }
    static func smooth(_ x: Double) -> Double {
        let u = clamp(x)
        return u * u * (3 - 2 * u)
    }

    /// Uniforms for time `t`; before 0 nothing has moved.
    func uniforms(at t: Double) -> SplashUniforms {
        let still = t < 0
        let time = max(t, 0)
        let r0 = Float(layout.holeRadius)
        let n = SplashGeometry.normal
        let u = Float(layout.unit)

        // The rim: the fold line leaves the window's edge fast and slows (ease out), the roll
        // grows rounder as more paper is in it.
        let k = Self.clamp((time - Self.curlStart) / (Self.curlEnd - Self.curlStart))
        let progress = Float(1 - pow(1 - k, 3))
        let amount = still ? 0 : Float(Self.smooth((time - Self.curlStart) / 0.06))
        let zoom = still ? 1 : Float(Self.zoom(at: time, end: Double(layout.zoomEnd)))
        let p = r0 + Self.foldReach * progress
        let roll = (Self.roll.from + (Self.roll.to - Self.roll.from) * progress) / pow(zoom, Self.rollFlattening)
        let wrap = (Self.wrap.from + (Self.wrap.to - Self.wrap.from) * progress) * .pi / 180
        // Where the rolled rim's free edge has got to, seen from above.
        let rolled = p - r0
        let phi = min(rolled / roll, wrap)
        let tail = rolled - roll * phi
        let outer = max(p, p - (roll * sin(phi) + tail * cos(phi)))
        let lift = min(phi, .pi / 2)
        let opening = r0 + amount * (p - roll * sin(lift) - r0)

        func color(_ c: SplashColor) -> SIMD4<Float> { SIMD4(Float(c.r), Float(c.g), Float(c.b), Float(c.a)) }
        return SplashUniforms(
            view: SIMD4(Float(layout.size.width / 2), Float(layout.size.height / 2), Float(layout.size.width), Float(layout.size.height)),
            hole: SIMD4(Float(layout.center.x), Float(layout.center.y), r0, 0),
            cam: SIMD4(Float(layout.pivot.x), Float(layout.pivot.y), zoom, Self.eye),
            curl: SIMD4(p, roll, wrap, amount),
            flap: SIMD4(Float(n.x), Float(n.y), Float(StemGeometry.creaseDistance) * u, Float(StemGeometry.outer) * u),
            tile: SIMD4(Float(layout.tileRect.minX), Float(layout.tileRect.minY), Float(layout.tileRect.width), Float(layout.tileRect.height)),
            vtile: SIMD4(Float(layout.viewRect.minX), Float(layout.viewRect.minY), Float(layout.viewRect.width), Float(layout.viewRect.height)),
            shade: SIMD4(still ? 1 : Float(Self.dawn(at: time)), still ? 1 : 1 + Self.dawnZoom * Float(Self.smooth(time / 0.22)),
                         still ? 0 : Float(Self.depth(at: time)), still ? 1 : 0),
            depth: SIMD4(Self.depthOffset.x, Self.depthOffset.y, Self.depthBlur, opening),
            lip: SIMD4(outer, Self.lipShadow * amount, max(rolled, 0.001), 0),
            back0: color(theme.curl[0]), back1: color(theme.curl[1]), back2: color(theme.curl[2]), back3: color(theme.curl[3]),
            shadeColor: color(theme.flapShade),
            // Fixed to the sheet. As the camera goes in a grain grows from a fibre to a stain, so it
            // clears before it is a few pixels wide.
            grain: SIMD4(Float(layout.markRect.minX), Float(layout.markRect.minY), Float(layout.scale) / Float(SplashGrain.side),
                         textured ? 1 - Float(Self.smooth((Double(zoom) - 1.2) / 2.3)) : 0)
        )
    }
}

/// The sheet's mesh: rings around the window in the P, each vertex its distance and angle from
/// the ring's centre. Dense where the rim rolls (half a point a ring, so the tightest roll's arc
/// spans several cells), a few rings inside the window for the icon's fold lying over it, and a
/// few more reaching past the screen's corners. The counts are constants, so a new screen never
/// changes what the dive costs.
nonisolated enum SplashMesh {
    static let segments = 160
    /// Rings inside the window, in the rim's band and out to the screen's corners.
    static let inside = 4
    static let rim = 36
    static let field = 12
    static let rings = inside + rim + field
    /// The mesh starts this far in (of the window's radius; the icon's fold reaches 0.68) and
    /// the rim's band runs from just inside the window's edge to past the fold's reach (points).
    static let innerEdge: Float = 0.6
    static let rimStart: Float = -1.5
    static let rimEnd: Float = SplashTimeline.foldReach + 4

    static func radii(window r0: Float, far: Float) -> [Float] {
        var out: [Float] = []
        let a = r0 * innerEdge, b = r0 + rimStart, c = r0 + rimEnd
        for i in 0..<inside { out.append(a + (b - a) * Float(i) / Float(inside)) }
        for i in 0..<rim { out.append(b + (c - b) * Float(i) / Float(rim - 1)) }
        // Geometric steps to the far edge: flat paper needs no detail.
        let ratio = pow(max(far, c + 1) / c, 1 / Float(field))
        for i in 1...field { out.append(c * pow(ratio, Float(i))) }
        return out
    }

    /// How much of the roll each of the mesh's angles takes (`SplashGeometry.rollShare`), the
    /// least of its own and its two neighbours': a cell beside the flap then never bends the
    /// flap's paper, as the roll a vertex has is spread over the cells on both sides of it.
    static func shares() -> [Float] {
        let reach = CGFloat(SplashTimeline.foldReach) / SplashLayout.unit
        let own = (0...segments).map { s in
            SplashGeometry.rollShare(at: 2 * .pi * CGFloat(s) / CGFloat(segments), reach: reach)
        }
        return (0...segments).map { s in
            let before = own[s == 0 ? segments - 1 : s - 1], after = own[s == segments ? 1 : s + 1]
            return Float(min(own[s], before, after))
        }
    }

    /// Each vertex: its distance and angle from the ring's centre, and its angle's share of the roll.
    static func vertices(window r0: Float, far: Float) -> [SIMD4<Float>] {
        let radii = radii(window: r0, far: far)
        let shares = shares()
        var out: [SIMD4<Float>] = []
        out.reserveCapacity(radii.count * (segments + 1))
        for rho in radii {
            for s in 0...segments { out.append(SIMD4(rho, 2 * .pi * Float(s) / Float(segments), shares[s], 0)) }
        }
        return out
    }

    static func indices() -> [UInt16] {
        let n = segments + 1
        var idx: [UInt16] = []
        idx.reserveCapacity((rings - 1) * segments * 6)
        for ring in 0..<(rings - 1) {
            for s in 0..<segments {
                let i = UInt16(ring * n + s), out = i + UInt16(n), round = i + 1
                // Clockwise on screen while flat, so the printed side is the front face.
                idx += [i, out, round, out, out + 1, round]
            }
        }
        return idx
    }
}

/// The fold before the dive, on every splash (docs/decisions.md, "Launch splash: the fold first",
/// "the fold on every splash"): the ring's cut corner lies flat as paper on the first frame, turns over about
/// the crease, coral side up, and lands as the icon's fold; a beat later the dive starts as on
/// a splash without the fold. Pure math: Core Animation plays it from these values, on the render
/// server, and the haptics are scheduled from the same numbers.
nonisolated enum SplashFold {
    static let duration = FixedChoices.splashFoldDuration
    static let settle = FixedChoices.splashFoldSettle
    /// How much later the dive starts on a launch with the fold.
    static var added: Double { duration + settle }
    /// The turn's curve: symmetric, so the roll travels evenly and is seen rolling, not a flap
    /// that appears and then creeps to rest (design review; the intro mark's (0.5, 0, 0.2, 1) put
    /// most of the shape change in a few frames).
    static let curve: (x1: Double, y1: Double, x2: Double, y2: Double) = (0.33, 0, 0.67, 1)
    /// The roll keeps its full radius over this much of the travel, then tightens to the crease.
    static let rollHolds: Float = 0.75
    /// The turn counts as landed this close to flat: the paper is within 2 degrees of the ring,
    /// which no eye separates from lying on it. The tap plays here.
    static let landedProgress = 0.99
    /// Keyframes for the half turn (a matrix interpolation would flatten the perspective halfway).
    static let steps = 24
    /// The eye's distance for the turn's perspective, in points: the intro mark's (1500 canvas
    /// units), so the corner rises toward the viewer by the same amount.
    static let eye = Double(1500 * SplashLayout.unit)
    /// The fold's contact shadow on the ring comes in over this part of the turn, as the paper
    /// nears the ring (the intro mark's, scaled to this turn), and is full by the landing.
    static let shadowFrom = 0.6

    /// How far the turn has got at `t` seconds after it starts, 0 to 1, on `curve`.
    static func progress(at t: Double) -> Double {
        let x = min(max(t / duration, 0), 1)
        // Solve the curve's x(s) = x for s by bisection (x(s) rises monotonically), then y(s).
        func bezier(_ s: Double, _ a: Double, _ b: Double) -> Double {
            let u = 1 - s
            return 3 * u * u * s * a + 3 * u * s * s * b + s * s * s
        }
        var lo = 0.0, hi = 1.0, s = x
        for _ in 0..<40 {
            let value = bezier(s, curve.x1, curve.x2) - x
            if abs(value) < 1e-7 { break }
            if value > 0 { hi = s } else { lo = s }
            s = (lo + hi) / 2
        }
        return bezier(s, curve.y1, curve.y2)
    }

    /// When the turn lands (`landedProgress`), in seconds after it starts.
    static let landTime: Double = {
        var lo = 0.0, hi = duration
        for _ in 0..<50 {
            let mid = (lo + hi) / 2
            if progress(at: mid) < landedProgress { lo = mid } else { hi = mid }
        }
        return hi
    }()

    /// The turn's angles for its keyframes, evenly spaced from flat (0) to folded (pi); the
    /// timing function puts them on `curve`.
    static var angles: [Double] {
        (0...steps).map { Double.pi * Double($0) / Double(steps) }
    }
}

/// The mark straining up under its paper before it breaks through (owner: "it should make it feel like
/// crumbling paper and then the burst"). One table for the hand and the eye: every grain is a dry crackle
/// and one uneven step up, a stronger grain a higher one, so the two cannot drift apart. The hand has a
/// scale of its own (`felt`), so its strength is tuned without moving the picture. Set by hand and the
/// same at every launch. Seconds from the press's start.
nonisolated enum SplashPress {
    typealias Grain = (time: Double, intensity: Double, sharpness: Double)

    // To tune the crackle's rhythm and the picture's steps, change these; how strongly it is felt,
    // `FixedChoices.splashCrackleHapticIntensity`. Gaps of 12 to 45 ms, closer and stronger toward the end.
    static let grains: [Grain] = [
        (0.000, 0.17, 0.95),
        (0.043, 0.22, 0.70),
        (0.071, 0.15, 1.00),
        (0.112, 0.27, 0.80),
        (0.137, 0.20, 0.65),
        (0.168, 0.31, 0.92),
        (0.186, 0.24, 0.75),
        (0.214, 0.35, 1.00),
        (0.231, 0.28, 0.72),
        (0.255, 0.39, 0.88),
        (0.268, 0.33, 0.62),
        (0.288, 0.42, 0.97),
        (0.300, 0.45, 0.80),
    ]
    /// Silence before the mark breaks free, so the hand hears the crackle stop, then the hit.
    static let gap = 0.05
    /// The weakest and the strongest grain of the table, which `felt` puts on the hand's scale.
    static let weakest = 0.15, strongest = 0.45

    /// How strongly a grain is felt: its place in the table's range, on the crackle's own scale.
    static func felt(_ grain: Grain) -> Double {
        let scale = FixedChoices.splashCrackleHapticIntensity
        return scale.from + (scale.to - scale.from) * (grain.intensity - weakest) / (strongest - weakest)
    }

    /// From the first grain to the burst.
    static let length = grains[grains.count - 1].time + gap

    /// A step is taken in one frame at 120 Hz, then the paper gives back this much of it.
    private static let snap = 1.0 / 120, slips = 0.35, slipTime = 0.03

    /// How far the paper has given, 0 to about 1: up with every grain, a little back after it.
    static func strain(at t: Double) -> Double {
        guard t > 0 else { return 0 }
        let whole = grains.reduce(0) { $0 + $1.intensity }
        var level = 0.0, reached = 0.0
        for (i, grain) in grains.enumerated() where t > grain.time {
            let until = i + 1 < grains.count ? min(t, grains[i + 1].time) : t
            let step = grain.intensity / whole, passed = until - grain.time
            reached += step
            level += (reached - level) * min(passed / snap, 1)
            level -= slips * step * min(max((passed - snap) / slipTime, 0), 1)
        }
        return level
    }

    /// How sharply the paper moves now, 0 to 1: there with a grain, as strong as it, and gone in 35 ms.
    static func flinch(at t: Double) -> Double {
        grains.reduce(0) { most, grain in
            guard t > grain.time else { return most }
            return max(most, grain.intensity / strongest * min((t - grain.time) / snap, 1) * (1 - min(max((t - grain.time - snap) / 0.035, 0), 1)))
        }
    }
}

/// What is felt with the fold and the dive (docs/decisions.md, "Launch splash: the fold first").
/// Times are from each animation's own start, on its own clock, so feel and sight match.
nonisolated enum SplashHaptics {
    /// The paper crackling as the mark strains under it (`SplashPress`). Whole or not at all: an engine
    /// that is late starts with the burst, not with the end of a crackle.
    static func press(slow k: Double = 1) -> HapticCue {
        HapticCue("splashPress", taps: SplashPress.grains.map { .init(time: $0.time * k, intensity: SplashPress.felt($0), sharpness: $0.sharpness) }, whole: true)
    }

    /// The mark breaking free, and lying down. From the press's start, as `press`.
    static func burst(slow k: Double = 1) -> HapticCue {
        let burst = FixedChoices.splashBurstHaptic, settle = FixedChoices.splashSettleHaptic
        return HapticCue("splashBurst", taps: [
            .init(time: SplashPress.length * k, intensity: burst.intensity, sharpness: burst.sharpness, body: burst.body),
            .init(time: SplashRise.duration * k, intensity: settle.intensity, sharpness: settle.sharpness),
        ])
    }

    /// One crisp tap as the corner lands.
    static func fold(slow k: Double = 1) -> HapticCue {
        let tap = FixedChoices.splashFoldHaptic
        return HapticCue("splashFold", taps: [.init(time: SplashFold.landTime * k, intensity: tap.intensity, sharpness: tap.sharpness)])
    }

    /// The build-up: taps from the camera's first movement to the opening clearing the screen,
    /// closer together and stronger each time, the last and strongest as the zoom completes.
    static func dive(slow k: Double = 1) -> HapticCue {
        let n = max(FixedChoices.splashDiveHapticTaps, 2)
        let span = SplashTimeline.duration - SplashTimeline.diveStart
        let strength = FixedChoices.splashDiveHapticIntensity, sharp = FixedChoices.splashDiveHapticSharpness
        let taps = (0..<n).map { i -> HapticCue.Tap in
            let u = Double(i) / Double(n - 1)
            return HapticCue.Tap(
                time: (SplashTimeline.diveStart + span * pow(u, FixedChoices.splashDiveHapticSpacing)) * k,
                intensity: strength.from + (strength.to - strength.from) * u,
                sharpness: sharp.from + (sharp.to - sharp.from) * u
            )
        }
        return HapticCue("splashDive", taps: taps)
    }
}

/// Mirrors `Uniforms` in `splashFoldShaderSource`, field for field.
nonisolated struct SplashFoldUniforms {
    var view: SIMD4<Float>
    var rect: SIMD4<Float>
    var peel: SIMD4<Float>
    var curl: SIMD4<Float>
    var shade: SIMD4<Float>
    var tile: SIMD4<Float>
    var hole: SIMD4<Float>
}

nonisolated extension SplashFold {
    /// Vertices per side of the corner's mesh (`splashFoldShaderSource`): under 2 pt a cell over
    /// its picture, so the roll's arc spans several cells until it tightens to the crease. A
    /// constant: no screen changes what the fold costs.
    static let grid = 48
    /// The roll's radius as the turn starts and as it lands (points): a soft curl of paper that
    /// tightens to a crease, so the landed corner lies flat on the ring as the icon's fold does.
    static let roll: (from: Float, to: Float) = (5, 0.05)
    /// The corner's shadow on the ring while it is up, and how far it falls per point of height.
    static let cornerShadow: Float = 0.3
    static let shadowReach: Float = 0.5

    /// The roll's radius at `progress` of the travel: round until `rollHolds`, then tightening to
    /// nothing as the fold line reaches the crease.
    static func radius(_ progress: Float) -> Float {
        let k = Float(SplashTimeline.smooth(Double((progress - rollHolds) / (1 - rollHolds))))
        return roll.from + (roll.to - roll.from) * k
    }

    /// The fold's uniforms `f` seconds into the turn (clamped to the turn).
    static func uniforms(at f: Double, layout: SplashLayout) -> SplashFoldUniforms {
        let u = Float(layout.unit)
        let n = SplashGeometry.normal
        let progress = Float(progress(at: f))
        let reach = Float(StemGeometry.outer - StemGeometry.creaseDistance) * u
        let tip = SIMD2(Float(layout.center.x + n.x * StemGeometry.outer * layout.unit),
                        Float(layout.center.y + n.y * StemGeometry.outer * layout.unit))
        let rect = SplashFoldArt.capFrame(scale: layout.scale).offsetBy(dx: layout.markRect.minX, dy: layout.markRect.minY)
        let baked = Float(SplashTimeline.smooth((f / duration - shadowFrom) / (landTime / duration - shadowFrom)))
        return SplashFoldUniforms(
            view: SIMD4(Float(layout.size.width / 2), Float(layout.size.height / 2), Float(layout.size.width), Float(layout.size.height)),
            rect: SIMD4(Float(rect.minX), Float(rect.minY), Float(rect.width), Float(rect.height)),
            peel: SIMD4(tip.x, tip.y, -Float(n.x), -Float(n.y)),
            curl: SIMD4(reach * progress, radius(progress), .pi, Float(eye)),
            shade: SIMD4(cornerShadow, shadowReach, baked, 0),
            tile: SIMD4(Float(layout.tileRect.minX), Float(layout.tileRect.minY), Float(layout.tileRect.width), Float(layout.tileRect.height)),
            hole: SIMD4(Float(layout.center.x), Float(layout.center.y), Float(layout.holeRadius), 0)
        )
    }
}
