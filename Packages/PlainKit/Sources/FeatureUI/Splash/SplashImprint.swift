import BrowserCore
import CoreGraphics
import DesignSystem
import Foundation

/// The splash's field is paper the color of the chosen icon: the start screen's own grain
/// (`PaperTexture`), as one tile that lightens or darkens whatever field lies under it. It is laid
/// from the mark's corner, so the pressed-up fibres of the imprint are the fibres that are seen.
nonisolated enum SplashGrain {
    static let side = PaperTexture.side

    /// The sheet whose grain an icon's field takes: night's quiet one on a dark field.
    static func sheet(for theme: SplashTheme) -> PaperTexture.Sheet { isDark(theme) ? .night : .day }

    static func isDark(_ theme: SplashTheme) -> Bool { (theme.field[0].luminance + theme.field[1].luminance) / 2 < 0.1 }

    /// Bumped with the paper's recipe or the light on a field, so kept tiles are made again.
    static let cacheRecipeVersion: UInt32 = 1

    /// The tile of `theme`'s field on this screen, kept between starts in `directory`.
    static func tile(theme: SplashTheme, layout: SplashLayout, in directory: URL? = nil, reads: Bool = true, writeSynchronously: Bool = false) -> SplashBitmap? {
        SplashDiskCache.kept(
            "grain", theme: theme, layout: layout, recipeVersion: cacheRecipeVersion, sizes: [(side, side)], in: directory, reads: reads,
            writeSynchronously: writeSynchronously
        ) {
            guard let field = SplashField(theme: theme) else { return nil }
            return tile(sheet(for: theme), over: field.color(at: layout.center, in: layout.size)).map { [$0] }
        }?.first
    }

    /// The tile over a field whose color is about `field` (0 to 1). A lighter spot adds light
    /// (color with no opacity: premultiplied, so Core Animation and the renderer both add it), a
    /// darker one takes some of the field's own away, so the grain is never gray.
    static func tile(_ sheet: PaperTexture.Sheet, over field: SIMD3<Float>) -> SplashBitmap? {
        let pixels = PaperTexture.pixels(sheet)
        // The green channel moves one level for one level of grain, less a little on night paper.
        let base: Float = sheet == .day ? 246 : 33, step: Float = sheet == .day ? 1 : 0.9
        let most: Float = sheet == .day ? 6 : 3.5
        let tint = SplashImprintLook.lit(field)
        let mean = max((field.x + field.y + field.z) / 3, 0.2)
        // Where fibres cross, a fleck stands out that the eye finds again one tile over: held down. So
        // does a patch a little darker than the next: only what is finer than a fibre's length stays.
        let levels = fine((0 ..< side * side).map { min(max((Float(pixels[$0 * 4 + 1]) - base) / step, -most), most) })
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        for i in 0 ..< side * side {
            let level = levels[i]
            if level > 0 {
                let add = tint * level + 0.5
                bytes[i * 4] = UInt8(max(add.z, 0))
                bytes[i * 4 + 1] = UInt8(max(add.y, 0))
                bytes[i * 4 + 2] = UInt8(max(add.x, 0))
            } else {
                bytes[i * 4 + 3] = UInt8(min(-level / mean + 0.5, 255))
            }
        }
        return bytes.withUnsafeBytes { SplashBitmap(width: side, height: side, pixels: $0) }
    }

    /// `levels` less their mean over the `2 * reach + 1` pixels around, across the tile's edges.
    private static func fine(_ levels: [Float], reach: Int = 10) -> [Float] {
        let last = side - 1, width = Float(2 * reach + 1)
        var soft = levels, line = [Float](repeating: 0, count: side)
        // Along the rows, then along the columns.
        for (step, next) in [(1, side), (side, 1)] {
            for row in 0 ..< side {
                let at = row * next
                for i in 0 ..< side { line[i] = soft[at + i * step] }
                var sum = (-reach ... reach).reduce(Float(0)) { $0 + line[$1 & last] }
                for i in 0 ..< side {
                    soft[at + i * step] = sum / width
                    sum += line[(i + reach + 1) & last] - line[(i - reach) & last]
                }
            }
        }
        return zip(levels, soft).map { $0 - $1 }
    }
}

/// How the light looks on paper of any color: the start screen's cream and night paper
/// (`StartReliefArt.Look`), carried over to a field's own color. The shade takes the field's weakest
/// channel first, so a shadow stays the field's hue; the lit edge is the field's own light tone; and
/// its strength is worked out so that the relief stands as deep to the eye as it does on cream.
nonisolated struct SplashImprintLook: Sendable, Equatable {
    var shade: SIMD3<Float>, foot: SIMD3<Float>
    var sheenGain: Float

    init(field c: SIMD3<Float>) {
        shade = Self.shade(c)
        foot = shade * 0.94
        // The strongest walls of the relief: what the light takes and gives there.
        let under: Float = 0.3, over: Float = 0.1, low: Float = 0.1
        let day = StartReliefArt.Look.day
        func depth(_ paper: SIMD3<Float>, _ shade: SIMD3<Float>, _ foot: SIMD3<Float>, _ sheen: SIMD3<Float>, _ gain: Float) -> Float {
            let bright = min(over * gain, 1)
            let kept = ((1 - under * shade) * (1 - low * foot)).clamped(lowerBound: .zero, upperBound: .one)
            return Self.lightness(paper * (1 - bright) + sheen * bright) - Self.lightness(paper * kept)
        }
        let wanted = depth(day.paper, day.shade, day.foot, day.sheen, day.sheenGain)
        let sheen = Self.lit(c)
        var least: Float = 1.2, most: Float = 7
        for _ in 0 ..< 16 {
            let gain = (least + most) / 2
            if depth(c, shade, foot, sheen, gain) < wanted { least = gain } else { most = gain }
        }
        sheenGain = most
    }

    private static func shade(_ c: SIMD3<Float>) -> SIMD3<Float> {
        let base = 1.3 - 0.5 * min(lightness(c) / 95, 1)
        let missing = 1 - c / max(c.max(), 0.01)
        return (base * (1 + 1.1 * missing)).clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 1.35))
    }

    /// The light tone of a color: nearly white on a pale one, its own hue on a dark one.
    static func lit(_ c: SIMD3<Float>) -> SIMD3<Float> {
        let white = 0.6 + 0.35 * min(lightness(c) / 95, 1)
        return c / max(c.max(), 0.01) * (1 - white) + white
    }

    /// CIE L* of an sRGB color.
    static func lightness(_ c: SIMD3<Float>) -> Float {
        func linear(_ v: Float) -> Float { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        let y = 0.2126 * linear(c.x) + 0.7152 * linear(c.y) + 0.0722 * linear(c.z)
        return y > 0.008856 ? 116 * cbrt(y) - 16 : 903.3 * y
    }
}

/// What the light does to the mark pressed up from under paper, without any color: made ahead of
/// time by `make` (the start screen's own relief, `StartReliefArt`) and shipped in the app, one for
/// each grain and screen scale, so that no start draws it, the very first one included.
/// `SplashImprintTests` holds the files to the code.
nonisolated struct SplashImprintMap: Sendable, Equatable {
    var width: Int, height: Int
    /// Three bytes a pixel: turned from the light, toward it, in a wall's foot.
    var bytes: [UInt8]

    static let files: [(sheet: PaperTexture.Sheet, scale: Int)] = [(.day, 2), (.day, 3), (.night, 2), (.night, 3)]

    // Roots, so that the faint slopes keep their steps.
    private static let mostUnder: Float = 0.4, mostOver: Float = 0.13, mostFoot: Float = 0.2
    static let under = (0 ..< 256).map { byte in mostUnder * pow(Float(byte) / 255, 2) }
    static let over = (0 ..< 256).map { byte in mostOver * pow(Float(byte) / 255, 2) }
    static let foot = (0 ..< 256).map { byte in mostFoot * pow(Float(byte) / 255, 2) }

    /// The mark as the splash's first frame has it, its corner lying flat, in points from its corner.
    static func part(_ sheet: PaperTexture.Sheet) -> StartReliefArt.Part {
        // Night's light shows every step. On a paler field the window lies deeper and the dawn in it
        // stands higher than on the start screen, or its horizon is a scratch; the ring stays the
        // strongest line.
        let low: CGFloat = sheet == .day ? 0.12 : 0.30, sun: CGFloat = sheet == .day ? 0.62 : 0.34, land: CGFloat = sheet == .day ? 0.70 : 0.62
        let g = StemGeometry(), box = StemGeometry.box, u = SplashLayout.unit
        var place = CGAffineTransform(scaleX: u, y: u).translatedBy(x: -box.minX, y: -box.minY)
        func placed(_ path: CGPath) -> CGPath { path.copy(using: &place) ?? path }
        func disc(_ c: CGPoint, _ r: CGFloat) -> CGPath { CGPath(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r), transform: nil) }
        let c = StemGeometry.center, inner = StemGeometry.inner, outer = StemGeometry.outer
        let window = disc(c, inner), hill = disc(CGPoint(x: g.sunCenter.x, y: g.horizonY + 520), 520)
        return StartReliefArt.Part(
            frame: CGRect(x: 0, y: 0, width: box.width * u, height: box.height * u),
            stamps: [
                // The start screen's levels (`MarkView.reliefStamps`), without the fold.
                .fill(placed(window), level: low),
                .dome(center: SplashLayout.point(g.sunCenter), radius: inner * 0.28 * u, foot: low, rise: sun),
                .fill(placed(hill.intersection(window)), level: land),
                .fill(placed(g.paper), level: 1),
                // The ring whole, so the crease leaves no line.
                .stroke(placed(disc(c, (inner + outer) / 2)), width: (outer - inner) * u, level: 1),
            ],
            wall: .mark
        )
    }

    static func make(_ sheet: PaperTexture.Sheet, scale: CGFloat) -> SplashImprintMap? {
        var bytes: [UInt8] = []
        func byte(_ value: Float, _ most: Float) -> UInt8 { UInt8(min((value / most).squareRoot(), 1) * 255 + 0.5) }
        let fibre = sheet == .day ? StartReliefArt.Look.day.fibre : StartReliefArt.Look.night.fibre
        guard let size = StartReliefArt.light(on: part(sheet), sheet: sheet, fibre: fibre, scale: scale, begin: { count in
            bytes = [UInt8](repeating: 0, count: count * 3)
        }, pixel: { i, under, over, foot in
            bytes[i * 3] = byte(under, mostUnder)
            bytes[i * 3 + 1] = byte(over, mostOver)
            bytes[i * 3 + 2] = byte(foot, mostFoot)
        }) else { return nil }
        return SplashImprintMap(width: size.width, height: size.height, bytes: bytes)
    }

    // MARK: Files

    static func fileName(_ sheet: PaperTexture.Sheet, scale: Int) -> String { "imprint-\(sheet == .day ? "day" : "night")-\(scale)x" }

    /// The shipped map; nil when there is none for this scale, or it is not whole.
    static func shipped(_ sheet: PaperTexture.Sheet, scale: CGFloat) -> SplashImprintMap? {
        guard scale == scale.rounded(),
              let url = Bundle.module.url(forResource: fileName(sheet, scale: Int(scale)), withExtension: "bin", subdirectory: "SplashImprint"),
              let data = try? Data(contentsOf: url) else { return nil }
        return SplashImprintMap(file: data)
    }

    init(width: Int, height: Int, bytes: [UInt8]) {
        self.width = width
        self.height = height
        self.bytes = bytes
    }

    init?(file: Data) {
        guard file.count > 4, let raw = try? (file.dropFirst(4) as NSData).decompressed(using: .lzfse) as Data else { return nil }
        let head = file.prefix(4).map(Int.init)
        width = head[0] | head[1] << 8
        height = head[2] | head[3] << 8
        guard width > 0, height > 0, raw.count == width * height * 3 else { return nil }
        // Kept as differences from the pixel to the left, which pack smaller.
        bytes = [UInt8](raw)
        bytes.withUnsafeMutableBufferPointer { b in for i in 3 ..< b.count { b[i] &+= b[i - 3] } }
    }

    var file: Data? {
        var steps = bytes
        for i in 3 ..< steps.count { steps[i] = bytes[i] &- bytes[i - 3] }
        guard let packed = try? (Data(steps) as NSData).compressed(using: .lzfse) as Data else { return nil }
        return Data([UInt8(width & 255), UInt8(width >> 8), UInt8(height & 255), UInt8(height >> 8)]) + packed
    }
}

/// The mark pressed into the chosen icon's own field: two pictures of the light over it, the shade
/// and the lit edge, as the start screen has them. Colored off the main thread as the scene connects.
nonisolated struct SplashImprintArt: Sendable {
    let pictures: StartReliefArt.Pictures
    /// Bumped with the shipped maps or the light on a field, so kept pictures are made again.
    static let cacheRecipeVersion: UInt32 = 1

    /// The pictures on this screen, kept between starts in `directory`.
    static func draw(theme: SplashTheme, layout: SplashLayout, in directory: URL?, reads: Bool = true, writeSynchronously: Bool = false) -> SplashImprintArt? {
        let frame = SplashImprintMap.part(SplashGrain.sheet(for: theme)).pictureFrame(scale: layout.scale)
        let size = (width: Int((frame.width * layout.scale).rounded()), height: Int((frame.height * layout.scale).rounded()))
        _ = flat
        return SplashDiskCache.kept(
            "imprint", theme: theme, layout: layout, recipeVersion: cacheRecipeVersion, sizes: [size, size], in: directory, reads: reads,
            writeSynchronously: writeSynchronously
        ) {
            draw(theme: theme, layout: layout)?.bitmaps
        }.map { SplashImprintArt(frame: frame, bitmaps: $0) }
    }

    /// The mark with its corner flat, in the icon's canvas: what throws the rise's shadow. Made with the
    /// pictures, off the main thread.
    nonisolated(unsafe) static let flat: CGPath = {
        let stem = StemGeometry()
        return stem.paper.union(stem.cap)
    }()

    private let bitmaps: [SplashBitmap]

    private init(frame: CGRect, bitmaps: [SplashBitmap]) {
        self.bitmaps = bitmaps
        pictures = StartReliefArt.Pictures(frame: frame, shade: bitmaps[0].image, sheen: bitmaps[1].image)
    }

    /// `layout`: its size says how the field is stretched under the mark. Nil: no map for this scale,
    /// or memory is short.
    static func draw(theme: SplashTheme, layout: SplashLayout) -> SplashImprintArt? {
        let sheet = SplashGrain.sheet(for: theme)
        guard let map = SplashImprintMap.shipped(sheet, scale: layout.scale) ?? SplashImprintMap.make(sheet, scale: layout.scale) else { return nil }
        return draw(map, theme: theme, layout: layout)
    }

    static func draw(_ map: SplashImprintMap, theme: SplashTheme, layout: SplashLayout) -> SplashImprintArt? {
        guard let field = SplashField(theme: theme) else { return nil }
        return draw(map, sheet: SplashGrain.sheet(for: theme), layout: layout) { field.color(at: $0, in: layout.size) }
    }

    /// `field`: the paper's color at a place on the screen.
    static func draw(_ map: SplashImprintMap, sheet: PaperTexture.Sheet, layout: SplashLayout, field: (CGPoint) -> SIMD3<Float>) -> SplashImprintArt? {
        let frame = SplashImprintMap.part(sheet).pictureFrame(scale: layout.scale)
        let width = map.width, height = map.height
        guard width == Int((frame.width * layout.scale).rounded()), height == Int((frame.height * layout.scale).rounded()) else { return nil }
        let look = SplashImprintLook(field: field(layout.center))
        let onScreen = frame.offsetBy(dx: layout.markRect.minX, dy: layout.markRect.minY)
        // The field turns slowly: its color is read every eighth pixel.
        let block = 8
        var colors: [SIMD3<Float>] = [], tones: [SIMD3<Float>] = []
        let columns = (width + block - 1) / block
        for y in stride(from: 0, to: height, by: block) {
            for x in stride(from: 0, to: width, by: block) {
                let at = CGPoint(x: onScreen.minX + CGFloat(x + block / 2) / layout.scale, y: onScreen.minY + CGFloat(y + block / 2) / layout.scale)
                let color = field(at)
                colors.append(color)
                tones.append(SplashImprintLook.lit(color))
            }
        }
        let count = width * height
        var shade = [UInt8](repeating: 0, count: count * 4), sheen = shade
        map.bytes.withUnsafeBufferPointer { light in
            shade.withUnsafeMutableBufferPointer { dark in
                sheen.withUnsafeMutableBufferPointer { bright in
                    for y in 0 ..< height {
                        for x in 0 ..< width {
                            let i = y * width + x
                            let under = light[i * 3], over = light[i * 3 + 1], foot = light[i * 3 + 2]
                            let place = (y / block) * columns + x / block
                            if under | foot != 0 {
                                let kept = ((1 - SplashImprintMap.under[Int(under)] * look.shade) * (1 - SplashImprintMap.foot[Int(foot)] * look.foot))
                                    .clamped(lowerBound: .zero, upperBound: .one)
                                let alpha = 1 - kept.min()
                                StartReliefArt.write(dark, i, color: (kept - (1 - alpha)) * colors[place], alpha: alpha)
                            }
                            if over != 0 {
                                let alpha = min(SplashImprintMap.over[Int(over)] * look.sheenGain, 1)
                                StartReliefArt.write(bright, i, color: tones[place] * alpha, alpha: alpha)
                            }
                        }
                    }
                }
            }
        }
        guard let dark = shade.withUnsafeBytes({ SplashBitmap(width: width, height: height, pixels: $0) }),
              let bright = sheen.withUnsafeBytes({ SplashBitmap(width: width, height: height, pixels: $0) }) else { return nil }
        return SplashImprintArt(frame: frame, bitmaps: [dark, bright])
    }

    /// How much of the lit edge goes as the color comes in: as on the start screen's paper.
    static func sheenLeaves(_ theme: SplashTheme) -> Double {
        // A light that suits pale paper is too much on Paper's ink ring.
        theme.hasInkRing ? 1 : (SplashGrain.isDark(theme) ? StartReliefArt.Look.night : .day).sheenLeaves
    }
}

/// The imprint as iOS's launch screen has it (`LaunchMark` in Plain/Assets.xcassets, over
/// `LaunchBackground`): the same mark, as large and in the same place as on the splash's first
/// frame, pressed into plain paper, so the P is there from the icon's tap and iOS's fade brings only
/// the color in under it. The app never draws it: `scripts/make-splash-imprint.sh` makes the files and
/// `SplashImprintTests` holds them to the code.
nonisolated enum SplashLaunchImage {
    /// iOS lays the picture around the screen's centre. Points; even in pixels at every scale.
    static let side: CGFloat = 200
    static let files: [(sheet: PaperTexture.Sheet, scale: Int)] = SplashImprintMap.files

    static func fileName(_ sheet: PaperTexture.Sheet, scale: Int) -> String { "mark-\(sheet == .day ? "day" : "dark")@\(scale)x.png" }

    /// `Palette.background`, which is the launch screen's color.
    static func paper(_ sheet: PaperTexture.Sheet) -> SIMD3<Float> {
        sheet == .day ? SIMD3(255, 246, 230) / 255 : SIMD3(10, 33, 51) / 255
    }

    static func draw(_ sheet: PaperTexture.Sheet, scale: Int) -> SplashBitmap? {
        let k = CGFloat(scale), layout = SplashLayout(size: CGSize(width: side, height: side), scale: k)
        guard let map = SplashImprintMap.shipped(sheet, scale: k) ?? SplashImprintMap.make(sheet, scale: k),
              let art = SplashImprintArt.draw(map, sheet: sheet, layout: layout, field: { _ in paper(sheet) }) else { return nil }
        let frame = art.pictures.frame.offsetBy(dx: layout.markRect.minX, dy: layout.markRect.minY)
        return SplashBitmap(width: Int(side * k), height: Int(side * k)) { ctx in
            let place = CGRect(x: frame.minX * k, y: frame.minY * k, width: frame.width * k, height: frame.height * k)
            ctx.interpolationQuality = .none
            ctx.setAlpha(SplashRise.relief(at: 0))
            // The context's y runs down; a picture's rows do too.
            ctx.translateBy(x: 0, y: place.minY + place.maxY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(art.pictures.shade, in: place)
            ctx.draw(art.pictures.sheen, in: place)
        }
    }
}

/// The icon's field as numbers: its picture, small, read where a place on the screen shows it.
nonisolated struct SplashField {
    private let bitmap: SplashBitmap
    private static let side = 64

    init?(theme: SplashTheme) {
        let side = Self.side
        guard let made = SplashBitmap(width: side, height: side, draw: { ctx in
            ctx.scaleBy(x: CGFloat(side), y: CGFloat(side))
            SplashArt.drawField(ctx, theme: theme)
        }) else { return nil }
        bitmap = made
    }

    func color(at p: CGPoint, in size: CGSize) -> SIMD3<Float> {
        let last = Self.side - 1
        func index(_ v: CGFloat, _ length: CGFloat) -> Int { min(max(Int(v / max(length, 1) * CGFloat(Self.side)), 0), last) }
        let c = bitmap.pixel(x: index(p.x, size.width), y: index(p.y, size.height))
        return SIMD3(Float(c.r), Float(c.g), Float(c.b)) / 255
    }
}

/// The mark coming up out of its imprint, before the fold (owner: "the logo bursts through"): it strains
/// at the paper in the small steps of `SplashPress`, breaks free at full speed, stands off the paper for a
/// moment, larger and over a wider shadow, and settles onto it, once. Its color comes with the first part
/// of the way up. Pure math, in seconds after the press starts; Core Animation plays it from these values.
nonisolated enum SplashRise {
    /// It breaks free.
    static let burst = SplashPress.length
    /// The highest point: 5 frames up, 10 down.
    static let top = burst + 0.08
    /// It lies flat.
    static let duration = burst + 0.25
    /// How much larger the mark is at the top: it is nearer.
    static let scale = 1.08
    /// How much of that height the paper gives before it breaks.
    static let strained = 0.4

    /// How high the mark stands: 0 on the paper, 1 at the top.
    static func height(at t: Double) -> Double {
        if t <= 0 || t >= duration { return 0 }
        if t < burst { return strained * SplashPress.strain(at: t) }
        let from = strained * SplashPress.strain(at: burst)
        return t < top ? from + (1 - from) * sin(.pi / 2 * (t - burst) / (top - burst)) : (1 + cos(.pi * (t - top) / (duration - top))) / 2
    }

    /// The ring and its flat corner: there within three frames, so none shows it half clear and still.
    static func ring(at t: Double) -> Double { StartReliefMotion.ramp(t, burst, burst + 0.05) }
    /// The dawn goes on under the ring, so it waits until the ring all but covers it.
    static func dawn(at t: Double) -> Double { StartReliefMotion.ramp(t, burst + 0.04, burst + 0.08) }

    /// The light on the pressed paper: as strong as the start screen's blank imprint, stronger as the paper
    /// is pulled tighter, and gone little by little as the mark comes down, the fibres it shows on the mark
    /// with it.
    static func relief(at t: Double) -> Double {
        // The imprint's last moment before its color.
        let blank = StartReliefMotion.pose(StartReliefMotion.breaks / StartReliefMotion.rests).relief
        return (blank + (1 - blank) * min(SplashPress.strain(at: min(t, burst)), 1)) * (1 - StartReliefMotion.ramp(t, burst + 0.02, burst + 0.2))
    }

    /// The same light once more on top of `relief`, while the paper is pulled: the edges deepen step by
    /// step and flinch with every grain, so the eye sees at real size what the hand feels (the size alone
    /// was not seen). None on the imprint at rest, and gone as the ring covers the paper.
    static func pull(at t: Double) -> Double {
        let p = min(t, burst)
        return min(0.6 * SplashPress.strain(at: p) + 0.4 * SplashPress.flinch(at: p), 1) * (1 - StartReliefMotion.ramp(t, burst, burst + 0.05))
    }

    /// What the mark throws on the paper round it while it is up, on top of its own shadow at rest: down
    /// and to the right, away from the light, wider and softer the higher it stands. Points. Under the
    /// strained paper it is already most of what it is at the top: it says how hard the mark pushes.
    static func shadow(at t: Double) -> (offset: CGSize, radius: CGFloat, opacity: Double) {
        func thrown(_ height: Double, _ opacity: Double) -> (CGSize, CGFloat, Double) {
            (CGSize(width: 4 * height, height: 11 * height), 2 + 8 * height, opacity)
        }
        guard t < top else { return thrown(height(at: t), 0.5 * height(at: t)) }
        let pulled = SplashPress.strain(at: min(t, burst)), up = t <= burst ? 0 : sin(.pi / 2 * (t - burst) / (top - burst))
        return thrown(0.6 * pulled + (1 - 0.6 * pulled) * up, 0.42 * pulled + (0.5 - 0.42 * pulled) * up)
    }
}
