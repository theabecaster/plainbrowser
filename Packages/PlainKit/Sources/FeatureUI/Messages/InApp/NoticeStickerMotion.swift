import Foundation
import simd

/// Where a sticker is in its life, and the sheet's shape at that moment: pure, one clock in, one
/// set of uniforms out, so the app and the still frames draw the same thing. Points, seconds,
/// radians; y down, z toward the eye.
nonisolated struct NoticeStickerMotion: Sendable {
    enum Phase: Sendable, Equatable {
        /// Pressed on; the time since it came into view.
        case press(Double)
        /// Stuck. How old it is, 0 to 1, comes from `age(at:)`.
        case rest
        /// Under a finger moving this way.
        case peel(SIMD2<Float>)
        /// Let go by a finger moving this way, that fast (points a second), so long ago.
        case thrown(SIMD2<Float>, speed: Float, Double)
        /// Its time is over; the time since its top edge let go.
        case fall(Double)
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
    /// Ageing is a few short gives, not a slow slide: between them nothing is drawn.
    static let giveTime = 0.45
    /// How old it gets at rest: a corner standing off the page, its back not yet seen (lead).
    static let oldest: Float = 0.6

    /// The drawn area, the sheet, its corner radius, and where its middle is from the area's.
    var area: SIMD2<Float>
    var sheet: SIMD2<Float>
    var radius: Float
    var middle: SIMD2<Float>
    var isDark = false

    /// When its last corner lets go, and how it falls from there: a start and gravity (points, seconds).
    private static let letsGo = 0.20, startsAt: Float = 150, gravity: Float = 2700

    /// How long it takes to fall off the bottom of its drawn area, all of it, however it has turned:
    /// the way there decides, never a clock.
    var fallTime: Double {
        let turned = 0.5 * sheet.y + 0.23 * sheet.x + 40, way = max(0.5 * area.y - middle.y, 0) + turned
        return Self.letsGo + Double((sqrt(Self.startsAt * Self.startsAt + 2 * Self.gravity * way) - Self.startsAt) / Self.gravity)
    }

    /// The same sticker in a drawn area of another size, whose top left corner has not moved.
    mutating func fit(_ new: SIMD2<Float>) {
        middle += 0.5 * (area - new)
        area = new
    }

    /// How far its free end is curled up as it comes, bent from its backing sheet (radians).
    private static let curled: Float = 1.25
    /// How much of it the last corner is (points).
    private static let lastCorner: Float = 24

    // What makes each one its own.
    private let tilt: Float
    private let cameTilted: Float
    private let corner: SIMD2<Float>
    private let slant: Float
    private let reach: Float
    private let gives: [(at: Double, share: Float)]
    private let sway: Float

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
        slant = random(0.5, 0.8)
        reach = random(17, 21)
        gives = [(Double(random(0.16, 0.26)), 0.3), (Double(random(0.42, 0.54)), 0.35), (Double(random(0.70, 0.80)), 0.35)]
        sway = random(0.85, 1.15)
    }

    private static func four(_ a: SIMD2<Float>, _ z: Float, _ w: Float) -> SIMD4<Float> { SIMD4(a.x, a.y, z, w) }

    private static func ease(_ x: Double) -> Float {
        let t = Float(min(max(x, 0), 1))
        return t * t * (3 - 2 * t)
    }

    /// How old it is after `time` seconds of the `whole` it stays, a finger's time not counted.
    func age(at time: Double, of whole: Double) -> Float {
        Self.oldest * gives.reduce(0) { $0 + $1.share * Self.ease((time - $1.at * whole) / Self.giveTime) }
    }

    /// When it next changes at rest: now, later, or never again.
    func nextChange(after time: Double, of whole: Double) -> Double? {
        for give in gives {
            let start = give.at * whole
            if time < start { return start }
            if time < start + Self.giveTime { return time }
        }
        return nil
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

    func uniforms(_ phase: Phase, age: Float, touch: SIMD3<Float> = .zero, travel: Float = 0) -> NoticeStickerUniforms {
        var u = NoticeStickerUniforms(
            view: Self.four(area, 900, isDark ? 0 : 1), sheet: Self.four(sheet, radius, 6), curl: .zero, curl2: SIMD4(0, 0.25, age, 1),
            bend: SIMD4(1, 0, 0, 0), made: SIMD4(5, 0, 0, 0), touch: SIMD4(touch, 0),
            row0: .zero, row1: .zero, row2: .zero, light: SIMD4(-0.1 + 0.08 * age, -0.12, isDark ? 1.5 : 1, 1)
        )
        // The corner's lift: it reaches in as it ages, and stands up more.
        let old = age / Self.oldest
        var way = simd_normalize(SIMD2(corner.x * cos(slant), corner.y * sin(slant)))
        var depth = reach * old, roll: Float = 0.075, most = 0.95 * old
        var at = SIMD3(middle, 0), turnX: Float = 0, turnY: Float = 0, turnZ = tilt, size: Float = 1
        var pivot = SIMD2<Float>.zero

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
        case let .fall(t):
            // The top edge comes away, the sheet swings on its last corner, and that one goes too.
            let off = Self.ease(t / 0.18), swing = Self.ease((t - 0.05) / 0.42)
            let down = Float(max(t - Self.letsGo, 0))
            way = simd_normalize(way * (1 - off) + SIMD2(corner.x * 0.35, -1) * off)
            depth += (sheet.y * 0.95 - depth) * off
            roll += (0.030 - roll) * off
            most += (1.05 - 0.45 * swing - most) * off
            pivot = SIMD2(-corner.x * (0.5 * sheet.x - radius), 0.5 * sheet.y - 4)
            // The swing it had goes on turning it as it falls.
            turnZ += corner.x * (0.20 * swing + 0.22 * down) * sway
            turnX = -0.34 * swing
            turnY = corner.x * 0.10 * swing
            at.y += Self.startsAt * down + 0.5 * Self.gravity * down * down
            at.x += corner.x * 10 * down
            // High enough that no end of the bent sheet goes through the page.
            at.z = 5 * off + 30 * swing + 26 * Self.ease(Double(down) / 0.3)
            // It never stops bending on its way: one slow wave through the sheet.
            let wave: Float = cos(Float(t) * 7 * sway)
            u.bend = Self.four(simd_normalize(SIMD2(corner.x, -0.35)), 0.0014 * swing * wave, 0)
            u.sheet.w = 40
        }
        if depth > 0.01, most > 0.001 { u.curl = Self.four(way, edge(way) - depth, roll) }
        u.curl2.x = most
        let q = simd_quatf(angle: turnZ, axis: [0, 0, 1]) * simd_quatf(angle: turnY, axis: [0, 1, 0]) * simd_quatf(angle: turnX, axis: [1, 0, 0])
        let m = simd_float3x3(q) * size
        // Turned about its pivot, which stays where it was on the page.
        let p = SIMD3(pivot, 0), level = simd_float3x3(simd_quatf(angle: tilt, axis: [0, 0, 1]))
        let o = at + level * p - m * p
        u.row0 = SIMD4(m[0][0], m[1][0], m[2][0], o.x)
        u.row1 = SIMD4(m[0][1], m[1][1], m[2][1], o.y)
        u.row2 = SIMD4(m[0][2], m[1][2], m[2][2], o.z)
        return u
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
