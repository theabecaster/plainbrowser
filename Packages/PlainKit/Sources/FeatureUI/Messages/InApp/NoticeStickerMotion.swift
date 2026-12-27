import Foundation
import simd

/// Where a sticker is in its life, and the sheet's shape at that moment: pure, one clock in, one
/// set of uniforms out, so the app and the still frames draw the same thing. Points, seconds,
/// radians; y down, z toward the eye.
nonisolated struct NoticeStickerMotion: Sendable {
    enum Phase: Sendable, Equatable {
        /// Pressed on; the time since it came into view.
        case press(Double)
        /// Stuck, flat.
        case rest
        /// Under a finger moving this way.
        case peel(SIMD2<Float>)
        /// Let go by a finger moving this way, that fast (points a second), so long ago.
        case thrown(SIMD2<Float>, speed: Float, Double)
    }

    // The times. It touches with one edge, is smoothed on toward the other, and its last corner
    // sticks: the first and the last are felt (`NoticeStickerHaptics`).
    static let lands = 0.12
    static let smoothed = 0.36
    static let stuck = 0.45
    #if DEBUG
    /// `-PlainStickerSlow`: an arrival long enough for a UI test's finger to catch it.
    static let slower: Double = ProcessInfo.processInfo.arguments.contains("-PlainStickerSlow") ? 10 : 1
    #else
    static let slower = 1.0
    #endif
    static let thrownTime = 0.24

    /// The drawn area, the sheet, its corner radius, and where its middle is from the area's.
    var area: SIMD2<Float>
    var sheet: SIMD2<Float>
    var radius: Float
    var middle: SIMD2<Float>
    var isDark = false

    /// How far its free end is curled up as it comes, bent from its backing sheet (radians).
    private static let curled: Float = 1.25
    /// How much of it the last corner is (points).
    private static let lastCorner: Float = 24

    // What makes each one its own.
    private let tilt: Float
    private let cameTilted: Float
    private let corner: SIMD2<Float>

    init(area: SIMD2<Float>, sheet: SIMD2<Float>, radius: Float, middle: SIMD2<Float>, isDark: Bool = false, mirrored: Bool = false, seed: UInt64) {
        self.area = area
        self.sheet = sheet
        self.radius = radius
        self.middle = middle
        self.isDark = isDark
        var state = seed
        func random(_ from: Float, _ to: Float) -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return from + (to - from) * Float((state >> 40) & 0xFFFF) / 65535
        }
        // Level enough to read: under 3 pt from end to end on a phone.
        tilt = random(-0.0065, 0.0065)
        cameTilted = tilt + (random(0, 1) < 0.5 ? -1 : 1) * random(0.018, 0.034)
        // The side where a line of words ends has the room for a lift.
        corner = SIMD2(mirrored ? -1 : 1, random(0, 1) < 0.65 ? -1 : 1)
    }

    private static func four(_ a: SIMD2<Float>, _ z: Float, _ w: Float) -> SIMD4<Float> { SIMD4(a.x, a.y, z, w) }

    private static func ease(_ x: Double) -> Float {
        let t = Float(min(max(x, 0), 1))
        return t * t * (3 - 2 * t)
    }

    /// How far the sheet reaches from its middle in direction `d`.
    private func edge(_ d: SIMD2<Float>) -> Float { simd_dot(abs(d), 0.5 * sheet - radius) + radius }

    /// A peel: how tight its roll is, how far it turns over, and how gently it starts (`made.x`).
    private static let peelRadius: Float = 9, peelMost: Float = 2.95, peelStart: Float = 5

    /// How far the edge has moved with `depth` of the sheet up, as the shader's `placed` bends it.
    static func moved(up depth: Float) -> Float {
        let k = 1 / peelRadius, from = min(depth, peelStart), step = from / 12
        var x: Float = 0
        for i in 0..<12 {
            let m = (Float(i) + 0.5) * step
            x += cos(min(k * m * m / (2 * peelStart), peelMost)) * step
        }
        if depth > peelStart {
            let turn = k * peelStart / 2, even = min((peelMost - turn) / k, depth - peelStart), a = turn + k * even
            x += (sin(a) - sin(turn)) / k + cos(a) * (depth - peelStart - even)
        }
        return depth - x
    }

    /// How much of the sheet is up when its edge has moved `travel` with the finger: a roll takes up
    /// some of what it lifts.
    static func rolled(for travel: Float, of whole: Float) -> Float {
        guard travel < moved(up: whole) else { return whole }
        var low: Float = 0, high = whole
        for _ in 0..<18 {
            let s = 0.5 * (low + high)
            if moved(up: s) < travel { low = s } else { high = s }
        }
        return high
    }

    func uniforms(_ phase: Phase, touch: SIMD3<Float> = .zero, travel: Float = 0) -> NoticeStickerUniforms {
        var u = NoticeStickerUniforms(
            view: Self.four(area, 900, isDark ? 0 : 1), sheet: Self.four(sheet, radius, 6), curl: .zero, curl2: SIMD4(0, 0.25, 0, 1),
            bend: SIMD4(1, 0, 0, 0), made: SIMD4(5, 0, 0, 0), touch: SIMD4(touch, 0),
            row0: .zero, row1: .zero, row2: .zero, light: SIMD4(-0.1, -0.12, isDark ? 1.5 : 1, 1)
        )
        var way = SIMD2<Float>(1, 0), depth: Float = 0, roll: Float = 0.075, most: Float = 0
        var at = SIMD3(middle, 0), turnZ = tilt

        switch phase {
        case let .press(t):
            rollOn(&u, t, &way, &depth, &roll, &most, &at, &turnZ)
        case .rest:
            break
        case let .peel(direction):
            peel(&u, direction: direction, travel: travel, &way, &depth, &roll, &most, &at)
        case let .thrown(direction, speed, t):
            // The rest lets go and it leaves the way it was thrown, still rolling, faster and faster.
            let t32 = Float(t), gone = speed * 0.6 * t32 + 5000 * t32 * t32
            peel(&u, direction: direction, travel: travel + speed * 0.4 * t32, &way, &depth, &roll, &most, &at)
            at += SIMD3(direction * gone, 60 * t32)
            u.light.w = 1 - Self.ease((t - 0.17) / (Self.thrownTime - 0.17))
        }
        if depth > 0.01, most > 0.001 { u.curl = Self.four(way, edge(way) - depth, roll) }
        u.curl2.x = most
        let m = simd_float3x3(simd_quatf(angle: turnZ, axis: [0, 0, 1]))
        u.row0 = SIMD4(m[0][0], m[1][0], m[2][0], at.x)
        u.row1 = SIMD4(m[0][1], m[1][1], m[2][1], at.y)
        u.row2 = SIMD4(m[0][2], m[1][2], m[2][2], at.z)
        return u
    }

    /// Leaving by itself, `t` seconds after it began to dry: its points say where it is. `laid`: how
    /// much of that has been smoothed out again, 0 to 1.
    func uniforms(leaving paper: NoticeStickerPaper, at t: Double, laid: Float = 0, touch: SIMD3<Float> = .zero) -> NoticeStickerUniforms {
        var u = uniforms(.rest, touch: touch)
        let dry = Self.ease(t / NoticeStickerPaper.dries) * (1 - laid)
        u.made.z = dry
        u.curl2.w = 1 - 0.4 * dry
        // Room for a shadow as soft as it is high.
        u.sheet.w = min(6 + 0.7 * paper.height(at: t) * (1 - laid), 60)
        return u
    }

    /// The same sticker in a drawn area of another size, whose top left corner has not moved.
    mutating func fit(_ new: SIMD2<Float>) {
        middle += 0.5 * (area - new)
        area = new
    }

    /// Put on as a sticker is: the edge where the words begin goes down first, a line runs from it to
    /// the far side with the sheet still bent up in front of it, and the last corner follows.
    private func rollOn(_ u: inout NoticeStickerUniforms, _ t: Double, _ way: inout SIMD2<Float>, _ depth: inout Float,
                        _ roll: inout Float, _ most: inout Float, _ at: inout SIMD3<Float>, _ turnZ: inout Float) {
        let come = Float(min(t / Self.lands, 1)), left = 1 - come * come
        way = simd_normalize(SIMD2(corner.x, corner.y * 0.42))
        let whole = edge(way) + edge(-way)
        let p = Float(min(max((t - Self.lands) / (Self.smoothed - Self.lands), 0), 1))
        let run = 1 - pow(1 - p, 1.7)
        depth = (whole - Self.lastCorner) * (1 - run) + Self.lastCorner * (1 - Self.ease((t - Self.smoothed) / (Self.stuck - Self.smoothed)))
        // Nearly flat by the line and curled up at its free end, however much is still loose; the
        // last corner a little less.
        let curl = Self.curled * (0.65 + 0.35 * min(depth / 160, 1))
        roll = depth > 0.01 ? 2 * curl / depth : 1
        most = 1.5
        u.made.x = max(depth, 1)
        u.made.y = min(depth / Self.lastCorner, 1)
        at.z = 34 * left
        turnZ = tilt + (cameTilted - tilt) * left
        u.light.w = Float(min(t / 0.05, 1))
        u.sheet.w = 60
    }

    /// The edge behind the finger rolls after it; once the whole sheet is up, it goes along.
    private func peel(_ u: inout NoticeStickerUniforms, direction: SIMD2<Float>, travel: Float, _ way: inout SIMD2<Float>,
                      _ depth: inout Float, _ roll: inout Float, _ most: inout Float, _ at: inout SIMD3<Float>) {
        way = -direction
        let whole = 2 * edge(way)
        depth = Self.rolled(for: max(travel, 0), of: whole)
        roll = 1 / Self.peelRadius
        most = Self.peelMost
        u.curl2.y = 0.12
        let carried = max(travel - Self.moved(up: whole), 0)
        at += SIMD3(direction * carried, 0)
        u.sheet.w = 30
    }
}
