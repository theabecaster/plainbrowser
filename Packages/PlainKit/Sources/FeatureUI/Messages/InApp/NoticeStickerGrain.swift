import Foundation

/// The sticker's own surface, made once from a fixed seed: r and g fibers and specks, b and a the
/// slope of the sheet. It tiles, belongs to the sheet and never moves over it.
nonisolated enum NoticeStickerGrain {
    static let side = 384

    static func pixels() -> [UInt8] {
        let n = side
        var state: UInt64 = 7
        func random(_ from: Float, _ to: Float) -> Float {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return from + (to - from) * Float((z ^ (z >> 31)) >> 40) / Float(1 << 24)
        }
        var h = [Float](repeating: 0, count: n * n)
        for (cell, weight) in [(2, 0.45), (3, 0.35), (6, 0.25), (12, 0.2), (48, 0.35), (96, 0.5)] as [(Int, Float)] {
            let m = n / cell
            let v = (0..<m * m).map { _ in random(-1, 1) }
            for y in 0..<n {
                for x in 0..<n {
                    let ix = x / cell, iy = y / cell
                    var tx = Float(x % cell) / Float(cell), ty = Float(y % cell) / Float(cell)
                    tx = tx * tx * (3 - 2 * tx)
                    ty = ty * ty * (3 - 2 * ty)
                    let r = (ix + 1) % m, d = (iy + 1) % m
                    let top = v[iy * m + ix] * (1 - tx) + v[iy * m + r] * tx, low = v[d * m + ix] * (1 - tx) + v[d * m + r] * tx
                    h[y * n + x] += weight * (top * (1 - ty) + low * ty)
                }
            }
        }
        for _ in 0..<900 {
            var x = random(0, Float(n)), y = random(0, Float(n)), a = random(0, 2 * .pi)
            let bright = random(-0.5, 0.5)
            for _ in 0..<Int(random(8, 26)) {
                h[(Int(y) % n) * n + Int(x) % n] += bright
                a += random(-0.25, 0.25)
                x = (x + cos(a) + Float(n)).truncatingRemainder(dividingBy: Float(n))
                y = (y + sin(a) + Float(n)).truncatingRemainder(dividingBy: Float(n))
            }
        }
        var out = [UInt8](repeating: 0, count: n * n * 4)
        func byte(_ v: Float) -> UInt8 { UInt8(max(0, min(255, 127.5 + v * 127.5))) }
        for y in 0..<n {
            for x in 0..<n {
                let i = y * n + x
                out[i * 4] = byte(h[i] * 0.7)
                out[i * 4 + 1] = byte(h[((y + 131) % n) * n + (x + 57) % n] * 0.7)
                out[i * 4 + 2] = byte(h[y * n + (x + 1) % n] - h[i])
                out[i * 4 + 3] = byte(h[((y + 1) % n) * n + x] - h[i])
            }
        }
        return out
    }
}
