import CoreGraphics
import DesignSystem
import Foundation

/// The lost page and its world, drawn with Core Graphics on Plain's own paper: the grain is
/// `PaperTexture`'s and the light is `PaperLight`'s. No UIKit, so tests and tools draw it on macOS.
///
/// The plane is a real folded sheet, a handful of flat faces in space, each lit by where it turns: a
/// pose is a change of the wings' angles, never another drawing. Call it off the main thread.
nonisolated enum LostPageArt {
    typealias Vector = SIMD3<Double>

    /// The paper it stands on.
    enum Look: Sendable, CaseIterable { case day, night, coal }

    /// The plane's pictures. In flight only these change; tilt is a turn of the layer.
    enum Pose: Int, Sendable, CaseIterable {
        case rest, climb, level, glide, down

        /// The wings' angle over level, their bend past the middle, in degrees; how far the eye is
        /// closed; the tilt the light is drawn for.
        var wing: (angle: Double, bend: Double, lid: Double, tilt: Double) {
            switch self {
            case .rest: (54, 0, 0.45, -5)
            case .climb: (60, 16, 0, 16)
            case .level: (55, 6, 0.1, 4)
            case .glide: (50, -4, 0.2, -8)
            case .down: (38, -14, 1, -5)
            }
        }
    }

    struct Tones {
        var paper: Vector, shade: Vector, ink: Vector, strip: Vector, core: Vector, ground: Vector
        var shadow: Double, line: Double
        var sheet: PaperTexture.Sheet

        static func of(_ look: Look) -> Tones {
            switch look {
            case .day: Tones(
                paper: rgb(0xFFF9EC), shade: rgb(0xC9A985), ink: rgb(0x0A2133), strip: rgb(0xF9EAD0), core: rgb(0xFFFDF8),
                ground: rgb(0xFFF6E6), shadow: 0.46, line: 0.34, sheet: .day
            )
            case .night: Tones(
                paper: rgb(0xFBF0E0), shade: rgb(0x8F7F78), ink: rgb(0x0A2133), strip: rgb(0x1B3D55), core: rgb(0x33607E),
                ground: rgb(0x0A2133), shadow: 0.55, line: 0.18, sheet: .night
            )
            case .coal: Tones(
                paper: rgb(0xF4F4F4), shade: rgb(0x7A7A7A), ink: rgb(0x121212), strip: rgb(0x2C2C2C), core: rgb(0x545454),
                ground: rgb(0x121212), shadow: 0.65, line: 0.18, sheet: .coal
            )
            }
        }
    }

    /// The page's own paper, flat.
    static func paper(_ look: Look) -> CGColor { color(Tones.of(look).ground) }

    /// The fold's coral, as on the app's mark, in private too: there it is the one colour.
    private static let coral = [rgb(0xFFB096), rgb(0xFF6E5E), rgb(0xEC4A57)]
    private static let white = Vector(255, 255, 255)
    private static let space = CGColorSpace(name: CGColorSpace.sRGB)!

    // MARK: The plane

    /// The sheet and its folds. A sheet as wide as 1.414 and 2 long (A4, in half lengths of the
    /// plane) becomes a dart; places on it are `(t, d)`: `t` back from the nose, `d` out from the
    /// middle. Its rules are the paper's own:
    /// 1. in half along the middle: the body's lower edge (`d` = 0);
    /// 2. the front corners to the middle, inside, never seen from the side;
    /// 3. the slanted edges to the middle again, 22.5 degrees: the leading edge, `d` = 0.414 `t`;
    /// 4. the wing down along the line from `root` to `rear`: the one crease seen from the side;
    /// 5. the back corner folded in, back side up: the coral.
    /// 6. a crash folds the nose's tip over.
    enum Fold {
        static let half = 0.7071
        /// Where the leading edge meets the sheet's own side edge.
        static let shoulder = SIMD2(half / 0.41421, half)
        static let root = SIMD2(0.36, 0.36 * 0.41421), rear = SIMD2(2, 0.31)
        static let corner = SIMD2(2.0, half)
        /// The corner's fold, from the side edge to the rear edge.
        static let cornerFold = (SIMD2(1.715, half), SIMD2(2.0, 0.355))
        /// The nose's fold after a crash.
        static let tipFold = (SIMD2(0.33, 0.33 * 0.41421), SIMD2(0.44, 0.0))
        static let eye = SIMD2(0.80, 0.105)

        /// `p` folded over the line through `line`, turned by `degrees`, as seen from the side.
        static func turned(_ p: SIMD2<Double>, over line: (SIMD2<Double>, SIMD2<Double>), by degrees: Double = 180) -> SIMD2<Double> {
            let along = line.1 - line.0, e = along / (along * along).sum().squareRoot()
            let foot = line.0 + e * ((p - line.0) * e).sum()
            return foot + (p - foot) * cos(degrees * .pi / 180)
        }
    }

    /// The size of a plane's picture for a plane of `half` points from its middle to its nose: room
    /// for the wings and the shadow.
    static func planeSize(half: CGFloat) -> CGSize { CGSize(width: half * 2.6, height: half * 1.7) }

    static func plane(_ pose: Pose, look: Look, half: CGFloat, scale: CGFloat, grain: CGFloat = 1, tiles: Tiles) -> CGImage? {
        let size = planeSize(half: half)
        return picture(size, scale: scale) { ctx in
            ctx.translateBy(x: size.width / 2, y: size.height / 2)
            PlanePainter(pose: pose, tones: .of(look), half: Double(half), scale: Double(scale), grain: Double(grain), tiles: tiles).draw(ctx)
        }
    }

    /// The plane seen exactly from the side, nose right, in half lengths from its middle; y up.
    struct PlanePainter {
        let pose: Pose
        let tones: Tones
        let half: Double, scale: Double, grain: Double
        let tiles: Tiles

        /// A place on the folded sheet, on screen. The body lies in the picture's plane. The wing
        /// turns about its crease, so from the side it is only as high as its angle lets it be.
        func place(_ p: SIMD2<Double>, wing far: Bool? = nil) -> CGPoint {
            let along = Fold.rear - Fold.root, e = along / (along * along).sum().squareRoot()
            let q = p - Fold.root
            let back = (q * e).sum(), out = q.y * e.x - q.x * e.y
            var up = out
            if let far, out > 0 {
                let angle = pose.wing.angle + (far ? 7 : 0), bend = 0.2
                up = min(out, bend) * sin(angle * .pi / 180) + max(0, out - bend) * sin((angle + pose.wing.bend) * .pi / 180)
            }
            return CGPoint(x: 0.64 - back, y: up - 0.06)
        }

        func path(_ points: [CGPoint]) -> CGPath {
            let path = CGMutablePath()
            path.addLines(between: points)
            path.closeSubpath()
            return path
        }

        /// The wing, its back corner folded away.
        func wing(far: Bool) -> [CGPoint] {
            [Fold.root, Fold.shoulder, Fold.cornerFold.0, Fold.cornerFold.1, Fold.rear].map { place($0, wing: far) }
        }

        var body: [CGPoint] {
            let nose = pose == .down ? [Fold.tipFold.1, Fold.tipFold.0] : [SIMD2(0, 0)]
            return (nose + [Fold.root, Fold.rear, SIMD2(2, 0)]).map { place($0) }
        }

        func draw(_ ctx: CGContext) {
            ctx.scaleBy(x: half, y: half)
            let near = path(wing(far: false)), far = path(wing(far: true)), body = path(body)
            let whole = near.union(far).union(body), day = tones.sheet == .day
            for (drop, blur, alpha) in [(0.10, 0.15, tones.shadow), (0.012, 0.05, tones.shadow * 0.8)] {
                ctx.saveGState()
                ctx.setShadow(
                    offset: CGSize(width: drop * 0.45 * half * scale, height: -drop * half * scale), blur: blur * half * scale,
                    color: color(day ? rgb(0x5B3A1E) : Vector(0, 0, 0), alpha)
                )
                ctx.addPath(whole)
                ctx.setFillColor(color(tones.paper))
                ctx.fillPath()
                ctx.restoreGState()
            }
            if day {
                // Cream on cream: a thin warm edge all round holds the plane apart from sky and strips.
                ctx.addPath(whole)
                ctx.setLineJoin(.round)
                ctx.setLineWidth(1.5 * grain / half)
                ctx.setStrokeColor(color(rgb(0x7A5636), 0.42))
                ctx.strokePath()
            }
            let angle = pose.wing.angle * .pi / 180, outer = (pose.wing.angle + pose.wing.bend) * .pi / 180
            // The far wing shows its upper side, the near one its lower side, the body its flank.
            face(ctx, far, normal: [0, cos(angle), sin(angle)])
            face(ctx, body, normal: [0, 0.05, 1])
            // What the wing's own shadow leaves on the body, close under the crease.
            ctx.saveGState()
            ctx.addPath(body)
            ctx.clip()
            linear(ctx, [(tones.shade * 0.6, 0.34), (tones.shade * 0.6, 0)], [0, 1], CGPoint(x: 0, y: place(Fold.root).y), CGPoint(x: 0, y: place(Fold.root).y - 0.11))
            ctx.restoreGState()
            face(ctx, near, normal: [0, -cos(angle), sin(angle)], towards: [0, -cos(outer), sin(outer)])
            // The back corner, turned in: the sheet's other side.
            let tip = Fold.turned(Fold.corner, over: Fold.cornerFold)
            let corner = path([Fold.cornerFold.0, Fold.cornerFold.1, tip].map { place($0, wing: false) })
            face(ctx, corner, normal: [0, -0.35, 1], isBack: true)
            // The one crease seen from the side.
            crease(ctx, place(Fold.root), place(Fold.rear))
            if pose == .down {
                let bent = Fold.turned([0, 0], over: Fold.tipFold, by: 125)
                face(ctx, path([Fold.tipFold.0, Fold.tipFold.1, bent].map { place($0) }), normal: [0.75, -0.45, 0.5])
                crease(ctx, place(Fold.tipFold.0), place(Fold.tipFold.1))
            }
            drawEye(ctx)
        }

        /// One flat face: its paper, as bright as the light makes it. `towards`: the light at its
        /// far edge, where the paper bends.
        func face(_ ctx: CGContext, _ shape: CGPath, normal: SIMD3<Double>, towards other: SIMD3<Double>? = nil, isBack: Bool = false) {
            func tone(_ normal: SIMD3<Double>) -> Vector {
                let t = pose.wing.tilt * .pi / 180
                var n = SIMD3(normal.x * cos(t) - normal.y * sin(t), normal.x * sin(t) + normal.y * cos(t), normal.z)
                n /= (n * n).sum().squareRoot()
                // The light's y runs down the screen.
                let lit = Double(PaperLight.lit(SIMD3<Float>(Float(n.x), Float(-n.y), Float(n.z))))
                let base = isBack ? coral[1] : tones.paper
                return lit < 1
                    ? mix(base, isBack ? coral[2] * 0.9 : tones.shade, min(isBack ? 0.6 : 0.62, (1 - lit) * 1.5))
                    : mix(base, isBack ? coral[0] : white, min(1, (lit - 1) * 2.2))
            }
            let here = tone(normal), box = shape.boundingBox
            ctx.saveGState()
            ctx.addPath(shape)
            ctx.clip()
            tiles.fill(ctx, .day, here, tile: Double(PaperTexture.side) / scale / half * grain)
            if let other {
                let there = tone(other), lighter = (there - here).sum() > 0
                linear(ctx, [(lighter ? white : tones.shade * 0.7, 0), (lighter ? white : tones.shade * 0.7, min(0.5, abs((there - here).sum()) / 220))], [0, 1], CGPoint(x: 0, y: box.minY), CGPoint(x: 0, y: box.maxY))
            }
            linear(ctx, [(white, 0.14), (white, 0), (here * 0.55, 0.12)], [0, 0.5, 1], CGPoint(x: box.minX, y: box.maxY), CGPoint(x: box.maxX, y: box.minY))
            ctx.restoreGState()
            // The sheet's edge catches the light.
            ctx.addPath(shape)
            ctx.setLineJoin(.round)
            ctx.setLineWidth(0.35 * grain / half)
            ctx.setStrokeColor(color(white, 0.6))
            ctx.strokePath()
        }

        func crease(_ ctx: CGContext, _ a: CGPoint, _ b: CGPoint) {
            for (dy, tone, alpha) in [(0.0, tones.shade * 0.62, 0.55), (-0.5 * grain / half, white, 0.55)] {
                ctx.setStrokeColor(color(tone, alpha))
                ctx.setLineWidth(0.5 * grain / half)
                ctx.move(to: CGPoint(x: a.x, y: a.y + dy))
                ctx.addLine(to: CGPoint(x: b.x, y: b.y + dy))
                ctx.strokePath()
            }
        }

        /// One small, calm eye on the body, its lid a flat cut. Closed when it lies there.
        func drawEye(_ ctx: CGContext) {
            let q = place(Fold.eye), r = 0.05, ink = color(tones.ink)
            if pose == .down {
                ctx.setStrokeColor(ink)
                ctx.setLineWidth(r * 0.55)
                ctx.setLineCap(.round)
                ctx.addArc(center: CGPoint(x: q.x, y: q.y + r * 0.5), radius: r, startAngle: .pi * 1.15, endAngle: .pi * 1.85, clockwise: false)
                ctx.strokePath()
                return
            }
            ctx.saveGState()
            ctx.clip(to: CGRect(x: q.x - r * 2, y: q.y - r * 2, width: r * 4, height: r * 2 + r * 1.25 * (1 - pose.wing.lid * 0.75)))
            ctx.setFillColor(ink)
            ctx.fillEllipse(in: CGRect(x: q.x - r * 0.9, y: q.y - r * 1.15, width: r * 1.8, height: r * 2.3))
            ctx.restoreGState()
            ctx.setFillColor(color(white, 0.95))
            ctx.fillEllipse(in: CGRect(x: q.x + r * 0.05, y: q.y + r * 0.1, width: r * 0.55, height: r * 0.55))
        }
    }

    // MARK: The world

    /// Room round a strip's picture for its shadow, in points.
    static let stripMargin: CGFloat = 16

    /// One end of a strip with its middle torn out, `length` points long. `stands`: it comes from the
    /// floor and its tear is on top. Both ends of one `seed` share the tear: they once were one strip.
    static func strip(stands: Bool, seed: UInt64, look: Look, width: CGFloat, length: CGFloat, scale: CGFloat, tiles: Tiles) -> CGImage? {
        let tones = Tones.of(look), m = stripMargin, size = CGSize(width: width + 2 * m, height: length + m)
        var random = PaperTexture.SplitMix(seed: seed)
        // y runs up here; the tear is at the picture's top or bottom, `m` in.
        let far = stands ? 0 : size.height, tearY = stands ? length : m, way: CGFloat = stands ? 1 : -1
        let slant = CGFloat(random.unit() - 0.5) * 9
        var tear: [CGPoint] = [], y: CGFloat = 0, x: CGFloat = 0
        while x <= width {
            y = y * 0.7 + CGFloat(random.unit() - 0.5) * 2.6
            tear.append(CGPoint(x: m + x, y: tearY + slant * (x / width - 0.5) + y))
            x += 2
        }
        func shape(_ inset: CGFloat) -> CGPath {
            let path = CGMutablePath()
            path.move(to: CGPoint(x: m, y: far))
            for (i, p) in tear.enumerated() { path.addLine(to: CGPoint(x: p.x, y: p.y - way * inset * (0.7 + 0.5 * sin(CGFloat(i) * 1.7)))) }
            path.addLine(to: CGPoint(x: m + width, y: far))
            path.closeSubpath()
            return path
        }
        return picture(size, scale: scale) { ctx in
            let day = look == .day, all = shape(0)
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 3 * scale, height: -4 * scale), blur: 11 * scale, color: color(day ? rgb(0x5B3A1E) : Vector(0, 0, 0), day ? 0.24 : 0.5))
            ctx.addPath(all)
            ctx.setFillColor(color(tones.strip))
            ctx.fillPath()
            ctx.restoreGState()
            // The tear shows the paper's core, then the sheet itself.
            let tile = Double(PaperTexture.side) / Double(scale)
            for (path, tone) in [(all, tones.core), (shape(2.6), tones.strip)] {
                ctx.saveGState()
                ctx.addPath(path)
                ctx.clip()
                tiles.fill(ctx, tones.sheet, tone, tile: tile)
                ctx.restoreGState()
            }
            ctx.saveGState()
            ctx.addPath(all)
            ctx.clip()
            // It was folded once like a letter, and is flat again: every other panel still leans a little
            // from the light. Pressed lines, the light under the dark. Never shaded across, which is a pipe.
            var fold = tearY - way * 46
            var panel = fold
            while panel > 0, panel < size.height {
                ctx.setFillColor(color(tones.shade * 0.5, day ? 0.10 : 0.16))
                ctx.fill(CGRect(x: 0, y: min(panel, panel - way * 78), width: size.width, height: 78))
                panel -= way * 156
            }
            while fold > 0, fold < size.height {
                for (dy, tone, alpha) in [(CGFloat(0), day ? rgb(0x8A6A44) : Vector(0, 0, 0), day ? 0.3 : 0.45), (-0.8, white, day ? 0.85 : 0.1)] {
                    ctx.setLineWidth(0.7)
                    ctx.setStrokeColor(color(tone, alpha))
                    ctx.move(to: CGPoint(x: 0, y: fold + dy))
                    ctx.addLine(to: CGPoint(x: size.width, y: fold + dy))
                    ctx.strokePath()
                }
                fold -= way * 78
            }
            ctx.restoreGState()
        }
    }

    /// The dawn far behind: a little out of focus, so one pixel for each point is enough. The top
    /// half stays the page's own paper, where the sentence is. `floor`: where the ground begins.
    static func dawn(size: CGSize, floor: CGFloat, look: Look, tiles: Tiles) -> CGImage? {
        let day = look == .day, h = size.height, w = size.width, base = h - floor
        let warm = [Look.day: rgb(0xFFC08E), .night: rgb(0xFF9A78), .coal: rgb(0x5A5A5A)][look]!
        let sunTone = [Look.day: rgb(0xFF9A78), .night: rgb(0xFF8A70), .coal: rgb(0x6A6A6A)][look]!
        let short = min(1, floor / 640)
        return picture(size, scale: 1) { ctx in
            tiles.fill(ctx, Tones.of(look).sheet, Tones.of(look).ground, tile: 86)
            linear(ctx, [(warm, day ? 0.42 : 0.2), (warm, 0)], [0, 1], CGPoint(x: 0, y: base), CGPoint(x: 0, y: base + floor * 0.5))
            let ridge = base + 84 * short, sun = CGPoint(x: w * 0.72, y: ridge + 12), r = 38 * max(0.7, short)
            if let halo = gradient([(sunTone, 0.30), (sunTone, 0)], [0, 1]) {
                ctx.drawRadialGradient(halo, startCenter: sun, startRadius: 0, endCenter: sun, endRadius: r * 2.8, options: [])
            }
            ctx.setFillColor(color(sunTone, day ? 0.62 : 0.55))
            ctx.fillEllipse(in: CGRect(x: sun.x - r, y: sun.y - r, width: 2 * r, height: 2 * r))
        }
    }

    /// The hills behind the ground, one round back after the other. Each ends a little under the
    /// ground's edge, so where two meet is never seen.
    struct Hills {
        /// From one crest to the next, and the picture's height.
        let length: CGFloat, height: CGFloat
        /// The picture's top (y runs down), and how many cover the page wherever they have drifted.
        let top: CGFloat, count: Int
        fileprivate let radius: CGFloat
        private let start: CGFloat

        init(size: CGSize, floor: CGFloat) {
            let rise = 84 * min(1, floor / 640), drop = rise + 10
            radius = size.width * 1.25 + 300
            length = 2 * (2 * radius * drop - drop * drop).squareRoot()
            height = drop + 2
            top = floor - rise - 2
            count = Int((size.width / length).rounded(.up)) + 1
            start = size.width * 0.60 - length / 2
        }

        /// Where the first one begins, `moved` points on.
        func first(moved: CGFloat) -> CGFloat {
            let x = (start - moved).truncatingRemainder(dividingBy: length)
            return x > 0 ? x - length : x
        }
    }

    static func hill(size: CGSize, floor: CGFloat, look: Look, tiles: Tiles) -> CGImage? {
        let hills = Hills(size: size, floor: floor), r = hills.radius
        let tone = [Look.day: rgb(0xDCE3EE), .night: rgb(0x14385A), .coal: rgb(0x1E1E1E)][look]!
        let rim = [Look.day: (rgb(0x33DBC7), 0.45), .night: (rgb(0x9CFFE8), 0.35), .coal: (rgb(0x8C8C8C), 0.4)][look]!
        let path = CGPath(ellipseIn: CGRect(x: hills.length / 2 - r, y: hills.height - 2 - 2 * r, width: 2 * r, height: 2 * r), transform: nil)
        return picture(CGSize(width: hills.length, height: hills.height), scale: 1) { ctx in
            ctx.saveGState()
            ctx.addPath(path)
            ctx.clip()
            tiles.fill(ctx, Tones.of(look).sheet, tone, tile: 86)
            ctx.restoreGState()
            ctx.addPath(path)
            ctx.setLineWidth(1.2)
            ctx.setStrokeColor(color(rim.0, rim.1))
            ctx.strokePath()
        }
    }

    /// One length of the ground, which meets itself: cut paper in front of everything, a soft wave
    /// along its edge. The edge is `groundRise` under the picture's top.
    static let groundLength: CGFloat = 480, groundRise: CGFloat = 16

    static func ground(depth: CGFloat, look: Look, scale: CGFloat, tiles: Tiles) -> CGImage? {
        let tones = Tones.of(look), day = look == .day, size = CGSize(width: groundLength, height: depth + groundRise)
        let tone = [Look.day: rgb(0xF6E7CC), .night: rgb(0x123049), .coal: rgb(0x212121)][look]!
        let path = CGMutablePath()
        path.move(to: CGPoint(x: -40, y: -40))
        var x: CGFloat = -40
        while x <= groundLength + 40 {
            let a = x / groundLength * 2 * .pi
            path.addLine(to: CGPoint(x: x, y: depth + 2.2 * sin(a) + 1.1 * sin(3 * a + 1)))
            x += 4
        }
        path.addLine(to: CGPoint(x: groundLength + 40, y: -40))
        path.closeSubpath()
        return picture(size, scale: scale) { ctx in
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: 1 * scale), blur: 10 * scale, color: color(day ? rgb(0x5B3A1E) : Vector(0, 0, 0), day ? 0.24 : 0.5))
            ctx.addPath(path)
            ctx.setFillColor(color(tone))
            ctx.fillPath()
            ctx.restoreGState()
            ctx.saveGState()
            ctx.addPath(path)
            ctx.clip()
            tiles.fill(ctx, tones.sheet, tone, tile: Double(PaperTexture.side) / Double(scale))
            ctx.restoreGState()
            ctx.addPath(path)
            ctx.setLineWidth(1.2)
            ctx.setStrokeColor(color(white, day ? 0.9 : 0.16))
            ctx.strokePath()
        }
    }

    // MARK: Drawing

    /// The paper tiles of one set of pictures, each dyed once. Used by one thread, then dropped.
    final class Tiles {
        private struct Key: Hashable { var sheet: PaperTexture.Sheet, tone: SIMD3<Int> }
        private var made: [Key: CGImage] = [:]

        /// Fills the clip with `sheet`'s paper dyed `tone`; `tile` is one tile's side in the context's units.
        func fill(_ ctx: CGContext, _ sheet: PaperTexture.Sheet, _ tone: Vector, tile side: Double) {
            // Tones four levels apart share a tile: the eye can't part them, and each costs 1.5 ms.
            let near = SIMD3<Int>(Int((tone.x / 4).rounded()) * 4, Int((tone.y / 4).rounded()) * 4, Int((tone.z / 4).rounded()) * 4)
            let key = Key(sheet: sheet, tone: near)
            let image = made[key] ?? PaperTexture.makeImage(sheet, dyed: (Double(min(255, near.x)), Double(min(255, near.y)), Double(min(255, near.z))))
            made[key] = image
            guard let image else { return }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side), byTiling: true)
        }
    }

    /// A picture of `size` points, drawn with y up.
    private static func picture(_ size: CGSize, scale: CGFloat, _ draw: (CGContext) -> Void) -> CGImage? {
        let width = Int((size.width * scale).rounded(.up)), height = Int((size.height * scale).rounded(.up))
        guard width > 0, height > 0, let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        ctx.interpolationQuality = .high
        draw(ctx)
        return ctx.makeImage()
    }

    private static func rgb(_ value: Int) -> Vector {
        Vector(Double((value >> 16) & 255), Double((value >> 8) & 255), Double(value & 255))
    }

    private static func mix(_ a: Vector, _ b: Vector, _ t: Double) -> Vector { a + (b - a) * t }

    private static func color(_ c: Vector, _ alpha: Double = 1) -> CGColor {
        CGColor(srgbRed: min(255, max(0, c.x)) / 255, green: min(255, max(0, c.y)) / 255, blue: min(255, max(0, c.z)) / 255, alpha: alpha)
    }

    private static func gradient(_ stops: [(Vector, Double)], _ at: [CGFloat]) -> CGGradient? {
        CGGradient(colorsSpace: space, colors: stops.map { color($0.0, $0.1) } as CFArray, locations: at)
    }

    private static func linear(_ ctx: CGContext, _ stops: [(Vector, Double)], _ at: [CGFloat], _ from: CGPoint, _ to: CGPoint) {
        guard let gradient = gradient(stops, at) else { return }
        ctx.drawLinearGradient(gradient, start: from, end: to, options: [])
    }
}

/// The pictures of one error page's world, made off the main thread. `Key` says exactly what they
/// show: another size, scale or paper is another set.
nonisolated struct LostPagePictures {
    struct Key: Equatable, Sendable {
        var layout: LostPageLayout
        var look: LostPageArt.Look
        var scale: CGFloat
        /// Only the planes need the screen's own sharpness: the rest is large and soft, and at 3x
        /// would be most of the memory.
        var softScale: CGFloat { min(scale, 2) }
        var half: CGFloat { LostPageLayout.planeHalf * layout.unit }
    }

    /// What the page shows before anyone plays.
    struct Still: @unchecked Sendable {
        let dawn: CGImage, hill: CGImage, ground: CGImage, plane: CGImage

        init?(_ key: Key) {
            let tiles = LostPageArt.Tiles(), layout = key.layout
            guard let dawn = LostPageArt.dawn(size: layout.size, floor: layout.ground, look: key.look, tiles: tiles),
                  let hill = LostPageArt.hill(size: layout.size, floor: layout.ground, look: key.look, tiles: tiles),
                  let ground = LostPageArt.ground(depth: layout.size.height - layout.ground, look: key.look, scale: key.softScale, tiles: tiles),
                  let plane = LostPageArt.plane(.rest, look: key.look, half: key.half, scale: key.scale, tiles: tiles)
            else { return nil }
            (self.dawn, self.hill, self.ground, self.plane) = (dawn, hill, ground, plane)
        }
    }

    /// What a run adds. Two strips that look different; more would only cost memory.
    struct Run: @unchecked Sendable {
        static let kinds = 2
        let planes: [CGImage]
        let hanging: [CGImage], standing: [CGImage]

        init?(_ key: Key) {
            let tiles = LostPageArt.Tiles(), width = LostPageFlight.Rule.stripWidth * key.layout.unit
            planes = LostPageArt.Pose.allCases.compactMap {
                LostPageArt.plane($0, look: key.look, half: key.half, scale: key.scale, tiles: tiles)
            }
            func strips(_ stands: Bool) -> [CGImage] {
                (0 ..< Self.kinds).compactMap {
                    LostPageArt.strip(
                        stands: stands, seed: UInt64($0 + 3), look: key.look, width: width, length: key.layout.ground,
                        scale: key.softScale, tiles: tiles
                    )
                }
            }
            hanging = strips(false)
            standing = strips(true)
            guard planes.count == LostPageArt.Pose.allCases.count, hanging.count == Self.kinds, standing.count == Self.kinds
            else { return nil }
        }
    }
}
