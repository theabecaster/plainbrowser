import Foundation
import simd

/// How a sticker leaves by itself: a sheet of paper whose glue gives up. A coarse grid of points
/// with stiffness, weight, damping and glue that breaks under load, solved at a fixed step. No
/// pose is written down anywhere: what it looks like is what the numbers below do.
///
/// Solved once, off the main thread, while the sticker still lies flat; each frame then only reads
/// the points. The same seed gives the same leaving, and no two seeds the same.
nonisolated struct NoticeStickerPaper: Sendable {
    static let columns = 33, rows = 7
    static let count = columns * rows

    /// It dries for this long, the last part of its stay; then the glue fails.
    static let dries = 1.3
    private static let frame = 1.0 / 120, steps = 8

    /// The points, frame after frame, from the sheet's middle (y down, z toward the eye).
    private(set) var points: [SIMD4<Float>] = []
    /// Frame by frame: the sheet's middle, how high its highest point is, how much glue still holds.
    private(set) var middle: [SIMD3<Float>] = []
    private(set) var height: [Float] = []
    private(set) var glue: [Int] = []
    /// The points as it lies.
    let flat: [SIMD4<Float>]
    /// When its last corner let go, and when it is off the screen, from the start of the drying.
    private(set) var free = 0.0
    var end: Double { Double(middle.count - 1) * Self.frame }

    // Lengths in points, times in seconds, loads in weights of one grid point.
    // A phone's true gravity would take a sheet off the screen in 0.17 s: this is a sheet as large
    // as it looks.
    private static let gravity: Float = 3300
    /// How far a strip of it stands out before its own weight bends it down.
    private static let stiff: Float = 95
    /// The air: on its broad side by the square of its speed, along it a little, and never still.
    private static let broad: Float = 0.0045, along: Float = 1.05, draught: Float = 190
    /// The glue: how soft, how strong against lifting and sliding, how fast it gives when loaded.
    private static let glueGive: Float = 2.5e-5, lifts: Float = 9, slides: Float = 60, gives: Float = 4.6
    /// The more of it hangs, the harder it pulls at what still holds: the peel runs away, and the
    /// last of it goes fastest.
    private static let urges: Float = 38, last: Float = 150
    /// What the last corner holds, in weights of one point: more than the sheet's, so it swings.
    private static let holds: Float = 265
    /// However softly it swings, that corner is tired after this long.
    private static let tires: Float = 0.45
    /// How tightly a dry corner curls, how far in, and how lazily all loose paper does.
    private static let dryCurl: Float = 1 / 30, dryReach = SIMD3<Float>(56, 48, 38), looseCurl: Float = 1 / 170
    private static let shear: Float = 4e-7, damping: Float = 0.05

    /// `room`: from the sheet's middle down to the bottom of the screen.
    init(sheet: SIMD2<Float>, room: Float, mirrored: Bool = false, seed: UInt64) {
        let nx = Self.columns, ny = Self.rows, n = Self.count, g = Self.gravity
        let hx = sheet.x / Float(nx - 1), hy = sheet.y / Float(ny - 1), dt = Float(Self.frame) / Float(Self.steps)
        var state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
        func random(_ a: Float, _ b: Float) -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return a + (b - a) * Float((state >> 40) & 0xFFFF) / 65535
        }
        func uneven() -> Float { exp(0.38 * (-2 * log(max(random(0, 1), 1e-4))).squareRoot() * cos(random(0, 2 * .pi))) }

        // MARK: What makes it its own

        // It goes first where the words end, and holds last where they begin.
        let far: Float = mirrored ? -1 : 1, half = 0.5 * sheet
        let first = SIMD2(far, random(0, 1) < 0.65 ? -1 : 1), second = random(0, 1) < 0.7 ? SIMD2(far, -first.y) : SIMD2(-far, 1)
        // And a stretch of one long edge, somewhere along it.
        let edge = SIMD2(far * random(-0.24, 0.16) * sheet.x, random(0, 1) < 0.5 ? -1 : 1)
        func slope(_ c: SIMD2<Float>) -> SIMD2<Float> { let a = random(0.75, 1.10); return SIMD2(cos(a) * c.x, sin(a) * c.y) }
        let ways = [slope(first), slope(second), SIMD2(0, edge.y)]
        /// The curl comes in small uneven steps, and not everywhere at once.
        func curls(_ k: Int, from: Float, _ span: Float, of whole: Float) -> [(at: Float, share: Float)] {
            let at = (0..<k).map { _ in from + random(0, span) }.sorted(), share = (0..<k).map { _ in random(0.6, 1.4) }, sum = share.reduce(0, +)
            return (0..<k).map { ($0 == 0 && from == 0 ? 0 : at[$0] * Float(Self.dries), whole * share[$0] / sum) }
        }
        let dryings = [curls(5, from: 0, 0.85, of: 1), curls(4, from: 0.18, 0.7, of: 0.85), curls(3, from: 0.25, 0.55, of: 1.3)]
        let lazy = Self.looseCurl * random(0.8, 1.25), twist = random(-0.35, 0.35), hold = Self.holds * random(0.8, 1.18) * g
        let gust = SIMD2(random(0, 6.28), random(0, 6.28))

        var rest = [SIMD3<Float>](repeating: .zero, count: n), dry = [SIMD3<Float>](repeating: .zero, count: n)
        var patch = [Float](repeating: 1, count: n), lift = patch, slide = patch, rim = [Bool](repeating: false, count: n), dried = rim
        // Spread unevenly along it too, so the peel hurries and hesitates.
        let spread = (0..<nx).map { _ in uneven().squareRoot() }
        for j in 0..<ny { for i in 0..<nx {
            let k = j * nx + i, q = SIMD2(Float(i) * hx, Float(j) * hy) - half
            rest[k] = SIMD3(q, 0)
            // How far each of the three is.
            let from = SIMD3(
                simd_dot(first * half - q, ways[0]), simd_dot(second * half - q, ways[1]), half.y - edge.y * q.y + pow(abs(q.x - edge.x) / 55, 2) * 14
            )
            dry[k] = simd_clamp(1 - from / Self.dryReach, .zero, .one)
            patch[k] = uneven() * spread[i]
            let near = simd_clamp(from / SIMD3(52, 42, 34), .zero, .one), tired = (SIMD3(0.22, 0.24, 0.12) + SIMD3(0.78, 0.76, 0.88) * near).min()
            lift[k] = Self.lifts * g * patch[k] * (1.05 - 0.1 * (0.5 + far * q.x / sheet.x)) * tired
            slide[k] = Self.slides * g * patch[k]
            dried[k] = near.min() < 0.8
            rim[k] = (i == 0 || j == 0 || i == nx - 1 || j == ny - 1) && from.min() < 22
        } }
        flat = rest.map { SIMD4($0, 0) }
        let last = mirrored ? nx - 1 : 0

        // MARK: Solving it

        let bends = 4 * g * pow(Self.stiff, 3), diagonal = simd_length(SIMD2(hx, hy))
        let giveX = pow(hx, 4) / (bends * dt * dt), giveY = pow(hy, 4) / (bends * dt * dt)
        let giveShear = Self.shear / (dt * dt), giveGlue = 1 / (1 + Self.glueGive / (dt * dt))
        var x = rest, v = [SIMD3<Float>](repeating: .zero, count: n), was = x, normal = [SIMD3<Float>](repeating: SIMD3(0, 0, 1), count: n), eased = v
        var stuck = [Bool](repeating: true, count: n), worn = [Float](repeating: 0, count: n), loose = worn, left = n, alone: Float = 0
        points.reserveCapacity(n * 420)

        x.withUnsafeMutableBufferPointer { x in v.withUnsafeMutableBufferPointer { v in was.withUnsafeMutableBufferPointer { was in
        normal.withUnsafeMutableBufferPointer { normal in eased.withUnsafeMutableBufferPointer { eased in
            /// Two points stay as far apart as the paper between them is long.
            @inline(__always) func keep(_ a: Int, _ b: Int, _ length: Float, _ give: Float) {
                let d = x[b] - x[a], l = simd_length(d), c = (l - length) / ((l + 1e-6) * (2 + give)) * d
                x[a] += c
                x[b] -= c
            }
            /// Three in a row want the curl the paper has there.
            @inline(__always) func bend(_ a: Int, _ b: Int, _ c: Int, _ curl: Float, _ h: Float, _ give: Float) {
                let off = (0.5 * (x[a] + x[c]) - x[b] - normal[b] * (curl * h * h * 0.5)) / (1.5 + give)
                x[a] -= 0.5 * off
                x[c] -= 0.5 * off
                x[b] += off
            }
            var time: Float = 0
            for _ in 0..<480 {
                for _ in 0..<Self.steps {
                    time += dt
                    let late = time - Float(Self.dries)
                    var curled = SIMD3<Float>.zero
                    for c in 0..<3 { for s in dryings[c] { curled[c] += s.share * min(max((time - s.at) / 0.09, 0), 1) } }
                    curled *= Self.dryCurl
                    let air = late > 0 ? Self.draught * SIMD3(sin(5 * time + gust.x), 0, sin(7 * time + gust.y)) : .zero
                    for j in 0..<ny { for i in 0..<nx {
                        let k = j * nx + i
                        let across = x[j * nx + min(i + 1, nx - 1)] - x[j * nx + max(i - 1, 0)], down = x[min(j + 1, ny - 1) * nx + i] - x[max(j - 1, 0) * nx + i]
                        normal[k] = simd_normalize(simd_cross(across, down))
                        let through = v[k] - air, broad = simd_dot(through, normal[k])
                        v[k] += (SIMD3(0, g, 0) - Self.broad * abs(broad) * broad * normal[k] - Self.along * through) * dt
                        was[k] = x[k]
                    } }
                    for k in 0..<n {
                        x[k] += v[k] * dt
                        if !stuck[k] { loose[k] = min(loose[k] + dt / 0.12, 1) }
                    }
                    for k in 0..<n {
                        let i = k % nx, j = k / nx, one = curled.x * dry[k].x, two = curled.y * dry[k].y, three = curled.z * dry[k].z, y = Float(j) / Float(ny - 1) * 2 - 1
                        if i > 0, i < nx - 1 {
                            bend(k - 1, k, k + 1, one * ways[0].x * ways[0].x + two * ways[1].x * ways[1].x + loose[k] * lazy * (1 + twist * y), hx, giveX)
                        }
                        if j > 0, j < ny - 1 {
                            bend(k - nx, k, k + nx, one * ways[0].y * ways[0].y + two * ways[1].y * ways[1].y + three + loose[k] * lazy * 0.25, hy, giveY)
                        }
                    }
                    for j in 0..<(ny - 1) { for i in 0..<(nx - 1) {
                        let k = j * nx + i
                        keep(k, k + nx + 1, diagonal, giveShear)
                        keep(k + 1, k + nx, diagonal, giveShear)
                    } }
                    for k in 0..<(n - nx) { keep(k, k + nx, hy, 0) }
                    // Both ways along the sheet by turns: one way alone would drag it.
                    for j in 0..<ny {
                        for i in stride(from: 0, to: nx - 1, by: 2) { keep(j * nx + i, j * nx + i + 1, hx, 0) }
                        for i in stride(from: 1, to: nx - 1, by: 2) { keep(j * nx + i, j * nx + i + 1, hx, 0) }
                    }
                    var gone: [Int] = []
                    let hangs = Float(n - left) / Float(n), gives = Self.gives * (1 + Self.urges * pow(hangs, 3) + Self.last * pow(hangs, 8))
                    for k in 0..<n {
                        if stuck[k] {
                            x[k] -= (x[k] - rest[k]) * giveGlue
                            let off = x[k] - rest[k], up = abs(off.z) / Self.glueGive, aside = simd_length(SIMD2(off.x, off.y)) / Self.glueGive
                            if k == last {
                                if left == 1 {
                                    alone += dt
                                    if aside > hold || alone > Self.tires { gone.append(k) }
                                }
                                continue
                            }
                            // Only the line where it is already loose gives, and the edge at a dry corner. Until
                            // it all fails, only where it has dried.
                            let i = k % nx, j = k / nx
                            let open = (i > 0 && !stuck[k - 1]) || (i < nx - 1 && !stuck[k + 1]) || (j > 0 && !stuck[k - nx]) || (j < ny - 1 && !stuck[k + nx])
                            guard open || rim[k], late > 0 || dried[k] else { continue }
                            let load = up / lift[k] + aside / slide[k]
                            if late > 0 { worn[k] += gives * dt * (1 + load) * (1 + load) * min(late / 0.1, 1) }
                            if load > 1 || worn[k] > patch[k] { gone.append(k) }
                        }
                        // The page is behind it.
                        x[k].z = max(x[k].z, 0)
                    }
                    for k in gone { stuck[k] = false }
                    left -= gone.count
                    if left == 0, free == 0 { free = Double(time) }
                    // The paper's own damping takes the shiver out of a bend, not the speed of a fall.
                    for k in 0..<n { v[k] = (x[k] - was[k]) / dt }
                    for j in 0..<ny { for i in 0..<nx {
                        let k = j * nx + i
                        var s = SIMD3<Float>.zero
                        if i > 0, i < nx - 1 { s += v[k - 1] + v[k + 1] - 2 * v[k] }
                        if j > 0, j < ny - 1 { s += v[k - nx] + v[k + nx] - 2 * v[k] }
                        eased[k] = (v[k] + Self.damping * s) * (stuck[k] ? 1 - 60 * dt : 1)
                    } }
                    for k in 0..<n { v[k] = eased[k] }
                }
                var sum = SIMD3<Float>.zero, high: Float = 0, top = Float.infinity
                for k in 0..<n {
                    points.append(SIMD4(x[k], 0))
                    sum += x[k]
                    high = max(high, x[k].z)
                    top = min(top, x[k].y)
                }
                middle.append(sum / Float(n))
                height.append(high)
                glue.append(left)
                if top > room { break }
            }
        } } } } }
    }

    /// When some of it first hangs `below` under the sheet's middle.
    func hangs(below: Float) -> Double {
        let n = Self.count, first = (0..<middle.count).first { f in (0..<n).contains { points[f * n + $0].y > below } }
        return Double(first ?? middle.count) * Self.frame
    }

    /// The points `t` seconds after it began to dry, `laid` of the way back to flat.
    func points(at t: Double, laid: Float = 0) -> [SIMD4<Float>] {
        let f = min(max(t / Self.frame - 1, 0), Double(middle.count - 1)), a = Int(f), b = min(a + 1, middle.count - 1), part = Float(f - Double(a)), n = Self.count
        return points.withUnsafeBufferPointer { p in (0..<n).map {
            let at = p[a * n + $0] + (p[b * n + $0] - p[a * n + $0]) * part
            return laid == 0 ? at : at + (flat[$0] - at) * laid
        } }
    }

    private func value<T>(_ v: [T], _ t: Double) -> T { v[min(max(Int((t / Self.frame).rounded()) - 1, 0), v.count - 1)] }
    func height(at t: Double) -> Float { value(height, t) }
    func glue(at t: Double) -> Int { value(glue, t) }
}
