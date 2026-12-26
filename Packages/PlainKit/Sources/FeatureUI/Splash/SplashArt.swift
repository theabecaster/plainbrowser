import BrowserCore
import CoreGraphics
import CryptoKit
import DesignSystem
import Foundation
import Synchronization

/// A picture drawn once with Core Graphics: premultiplied BGRA in sRGB, top row first. The same
/// pixels go to a layer (`image`) and to a GPU texture (`bytes`), which is what makes the swap
/// from one to the other invisible.
///
/// `@unchecked Sendable`: nothing draws into the context after `init`, so it is only read.
nonisolated final class SplashBitmap: @unchecked Sendable {
    let width: Int
    let height: Int
    let image: CGImage
    private let context: CGContext

    /// The pixels, `bytesPerRow` apart, for as long as this object lives.
    var bytes: UnsafeRawPointer? { UnsafeRawPointer(context.data) }
    var bytesPerRow: Int { context.bytesPerRow }

    /// `draw` gets a context whose y axis runs down, in pixels.
    init?(width: Int, height: Int, draw: (CGContext) -> Void) {
        guard width > 0, height > 0,
              let context = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: SplashColor.space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else { return nil }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        draw(context)
        guard let image = context.makeImage() else { return nil }
        self.width = width
        self.height = height
        self.context = context
        self.image = image
    }

    /// Creates a bitmap from tightly packed premultiplied BGRA pixels (`width * height * 4` bytes,
    /// top row first) in `SplashColor.space`, matching the layout produced by `init?(width:height:draw:)`.
    init?(width: Int, height: Int, pixels: UnsafeRawBufferPointer) {
        let (pixelCount, overflow1) = width.multipliedReportingOverflow(by: height)
        let (expectedBytes, overflow2) = pixelCount.multipliedReportingOverflow(by: 4)
        guard width > 0, height > 0, !overflow1, !overflow2, pixels.count == expectedBytes,
              let src = pixels.baseAddress,
              let context = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: SplashColor.space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ),
              let dst = context.data else { return nil }
        let rowBytes = width * 4
        if context.bytesPerRow == rowBytes {
            memcpy(dst, src, expectedBytes)
        } else {
            for y in 0..<height {
                memcpy(dst.advanced(by: y * context.bytesPerRow), src.advanced(by: y * rowBytes), rowBytes)
            }
        }
        guard let image = context.makeImage() else { return nil }
        self.width = width
        self.height = height
        self.context = context
        self.image = image
    }

    /// One pixel as premultiplied (r, g, b, a) in 0...255, for tests.
    func pixel(x: Int, y: Int) -> (r: Int, g: Int, b: Int, a: Int) {
        guard let bytes, x >= 0, y >= 0, x < width, y < height else { return (0, 0, 0, 0) }
        let p = bytes.advanced(by: y * bytesPerRow + x * 4).assumingMemoryBound(to: UInt8.self)
        return (Int(p[2]), Int(p[1]), Int(p[0]), Int(p[3]))
    }
}

/// The launch splash's pictures: the chosen icon's world, drawn from the same shapes and colors
/// as the icon (`StemGeometry`, `SplashTheme`; Brand/tools/gen_icon.py).
///
/// - `field`: the icon's background gradient and bloom, a small square stretched over the screen
///   (it has no detail, and the square is the icon's own shape).
/// - `mark`: the ring, the stem and the fold, with their shadow on the field, at the screen's
///   scale. The window is a real hole in it.
/// - `view`: the dawn in the window, drawn a little past the window's edge so it lies under the
///   ring.
///
/// They depend only on the theme and the screen's scale (`SplashLayout`), so they are drawn off
/// the main thread from the moment the scene connects, before any window has a size.
nonisolated struct SplashArt: Sendable {
    let theme: SplashTheme
    let scale: CGFloat
    let field: SplashBitmap
    let mark: SplashBitmap
    let view: SplashBitmap
    /// The paper's grain on the field (`SplashGrain`), made apart from the pictures, which never wait
    /// for it; nil: flat, as Plain's paper is under Increase Contrast and Reduce Transparency.
    var grain: SplashBitmap?

    /// The field's size in pixels. Its gradients turn slowly: stretched to the largest screen,
    /// neighbouring pixels still differ by less than one 8-bit step.
    static let fieldSize = 256
    /// Bumped whenever the bitmap recipe changes so cached bitmaps regenerate cleanly.
    static let cacheRecipeVersion: UInt32 = 2

    static func draw(
        theme: SplashTheme,
        scale: CGFloat,
        cacheDirectory: URL? = nil,
        readCache: Bool = true,
        writeSynchronously: Bool = false
    ) -> SplashArt? {
        let s = max(scale, 1)
        let tile = SplashLayout.tileFrame(scale: s), window = SplashLayout.viewFrame(scale: s)
        let markWidth = Int((tile.width * s).rounded()), markHeight = Int((tile.height * s).rounded())
        let viewWidth = Int((window.width * s).rounded()), viewHeight = Int((window.height * s).rounded())
        let expected = [(fieldSize, fieldSize), (markWidth, markHeight), (viewWidth, viewHeight)]
        let cacheURL = cacheDirectory.map { dir in
            let key = SplashDiskCache.artKey(
                prefix: "art", theme: theme, scale: s, recipeVersion: cacheRecipeVersion,
                metrics: [CGFloat(fieldSize), tile.minX, tile.minY, tile.width, tile.height,
                          window.minX, window.minY, window.width, window.height, CGFloat(FixedChoices.splashMarkWidth)]
            )
            return dir.appending(path: key + ".bin")
        }
        let began = DispatchTime.now()
        if readCache, let cacheURL, let data = try? Data(contentsOf: cacheURL, options: .mappedIfSafe),
           let bitmaps = SplashDiskCache.decodeBitmaps(data, expectedSizes: expected) {
            SplashDiskCache.took("art", read: true, since: began)
            return SplashArt(theme: theme, scale: s, field: bitmaps[0], mark: bitmaps[1], view: bitmaps[2])
        }
        let k = s * SplashLayout.unit
        let box = StemGeometry.box
        guard let field = SplashBitmap(width: fieldSize, height: fieldSize, draw: { ctx in
                  ctx.scaleBy(x: CGFloat(fieldSize), y: CGFloat(fieldSize))
                  drawField(ctx, theme: theme)
              }),
              let mark = SplashBitmap(width: markWidth, height: markHeight, draw: { ctx in
                  ctx.scaleBy(x: s, y: s)
                  ctx.translateBy(x: -tile.minX, y: -tile.minY)
                  ctx.scaleBy(x: SplashLayout.unit, y: SplashLayout.unit)
                  ctx.translateBy(x: -box.minX, y: -box.minY)
                  drawMark(ctx, theme: theme, pixelsPerUnit: k)
              }),
              let view = SplashBitmap(width: viewWidth, height: viewHeight, draw: { ctx in
                  ctx.scaleBy(x: s, y: s)
                  ctx.translateBy(x: -window.minX, y: -window.minY)
                  ctx.scaleBy(x: SplashLayout.unit, y: SplashLayout.unit)
                  ctx.translateBy(x: -box.minX, y: -box.minY)
                  drawView(ctx, theme: theme)
              }) else { return nil }
        let art = SplashArt(theme: theme, scale: s, field: field, mark: mark, view: view)
        SplashDiskCache.took("art", read: false, since: began)
        if let cacheURL {
            SplashDiskCache.saveBitmaps(
                [field, mark, view], to: cacheURL, prefix: "art", recipeVersion: cacheRecipeVersion, synchronously: writeSynchronously
            )
        }
        return art
    }

    // MARK: Field

    /// The icon's fill and bloom in the unit square (y down), as the icon document lays them out.
    static func drawField(_ ctx: CGContext, theme: SplashTheme) {
        linear(ctx, theme.field, [0, 1], from: CGPoint(x: 0.2, y: 0), to: CGPoint(x: 0.8, y: 1))
        radial(ctx, [theme.bloomNear, theme.bloomNear.alpha(0)], [0, 1], center: CGPoint(x: 150.0 / 1024, y: 120.0 / 1024), radius: 640.0 / 1024)
        radial(ctx, [theme.bloomFar, theme.bloomFar.alpha(0)], [0, 1], center: CGPoint(x: 960.0 / 1024, y: 980.0 / 1024), radius: 660.0 / 1024)
    }

    // MARK: Mark

    /// The mark's shadow on the field: soft and low, so the paper sits on the field as it does in
    /// the icon. Canvas units.
    static let markShadow = (drop: CGFloat(10), blur: CGFloat(16), alpha: 0.24)

    /// The ring, the stem and the fold in the icon's canvas. `pixelsPerUnit` sizes the shadows,
    /// which Core Graphics measures in pixels.
    /// `cut`: the ring's paper ends there, along the crease's normal (the fold's strip goes on from it).
    static func drawMark(_ ctx: CGContext, theme: SplashTheme, pixelsPerUnit k: CGFloat, parts: MarkParts = .all, cut: CGFloat? = nil) {
        let g = StemGeometry()
        let c = StemGeometry.center, box = StemGeometry.box, outer = StemGeometry.outer, inner = StemGeometry.inner
        let window = CGRect(x: c.x - inner, y: c.y - inner, width: 2 * inner, height: 2 * inner)

        // The shadow on the field. None in the window: the dawn is far behind the ring.
        if parts.contains(.fieldShadow) {
            ctx.saveGState()
            ctx.addRect(box.insetBy(dx: -400, dy: -400))
            ctx.addEllipse(in: window)
            ctx.clip(using: .evenOdd)
            ctx.setShadow(offset: CGSize(width: 0, height: -markShadow.drop * k), blur: 2 * markShadow.blur * k,
                          color: SplashColor(0x000000, alpha: markShadow.alpha).cgColor)
            ctx.addPath(g.paper)
            ctx.addPath(g.flap)
            ctx.setFillColor(theme.paper[1].cgColor)
            ctx.fillPath()
            ctx.restoreGState()
        }

        // The paper: soft top-left light, warm lower right, and the flap's contact shadow (tight
        // at the hinge, softer under the lift).
        guard parts.contains(.paper) || parts.contains(.flapShadow) || parts.contains(.flap) else { return }
        ctx.saveGState()
        ctx.addPath(g.paper)
        ctx.clip()
        if let cut {
            ctx.addPath(StemGeometry.polygon(SplashGeometry.side(of: cut, outward: false)))
            ctx.clip()
        }
        if parts.contains(.paper) { drawPaper(ctx, theme: theme) }
        // A blurred copy of the flap: the flap itself is drawn far off the picture and only its
        // shadow, thrown back by the same distance, lands on the paper.
        let far: CGFloat = 8192
        for (dx, dy, deviation, opacity) in [(CGFloat(3), CGFloat(10), CGFloat(12), 0.28), (1, 3, 2.5, 0.36)] where parts.contains(.flapShadow) {
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: far + dx * k, height: -dy * k), blur: 2 * deviation * k,
                          color: theme.flapShade.alpha(opacity).cgColor)
            ctx.translateBy(x: -far / k, y: 0)
            ctx.addPath(g.flap)
            ctx.setFillColor(SplashColor(0x000000).cgColor)
            ctx.fillPath()
            ctx.restoreGState()
        }
        ctx.restoreGState()

        // The fold, its underside up: crease to free edge.
        guard parts.contains(.flap) else { return }
        ctx.saveGState()
        ctx.addPath(g.flap)
        ctx.clip()
        let reach = outer - StemGeometry.creaseDistance
        linear(ctx, theme.curl, SplashTheme.curlStops, from: g.creasePoint,
               to: CGPoint(x: g.creasePoint.x - g.normal.x * reach, y: g.creasePoint.y - g.normal.y * reach))
        ctx.restoreGState()
    }

    /// What `drawMark` draws: all of it for the splash, parts for the fold's pictures.
    struct MarkParts: OptionSet {
        let rawValue: Int
        /// The mark's soft shadow on the field (the ring, the stem and the flap's).
        static let fieldShadow = MarkParts(rawValue: 1)
        /// The ring's and the stem's paper.
        static let paper = MarkParts(rawValue: 2)
        /// The flap's contact shadow on the paper.
        static let flapShadow = MarkParts(rawValue: 4)
        /// The flap, underside up.
        static let flap = MarkParts(rawValue: 8)
        static let all: MarkParts = [.fieldShadow, .paper, .flapShadow, .flap]
    }

    /// The paper's fill in whatever the context is clipped to: the body, its top-left light and
    /// warm lower right, across the whole mark's box (so the ring and its flat corner are one
    /// sheet).
    static func drawPaper(_ ctx: CGContext, theme: SplashTheme) {
        let box = StemGeometry.box, outer = StemGeometry.outer
        linear(ctx, theme.paper, [0, 0.5, 1], from: CGPoint(x: box.minX, y: box.minY),
               to: CGPoint(x: box.minX + box.width * 0.35, y: box.maxY))
        let white = SplashColor(0xFFFFFF)
        radial(ctx, [white.alpha(theme.highlight), white.alpha(0)], [0, 1],
               center: CGPoint(x: box.minX + 60, y: box.minY + 40), radius: outer * 1.2)
        radial(ctx, [theme.paperWarm.alpha(0.38), theme.paperWarm.alpha(0)], [0, 1],
               center: CGPoint(x: box.maxX, y: box.maxY), radius: outer * 1.6)
    }

    // MARK: View

    /// The part of the canvas the dawn is drawn in: the window and its overscan, cut
    /// where the ring's paper can bend: past the crease it is folded away and the field shows.
    static func viewClip() -> CGPath {
        let c = StemGeometry.center, r = StemGeometry.inner + SplashLayout.viewOverscan
        let side = StemGeometry.polygon(SplashGeometry.side(of: SplashFold.bendsFrom, outward: false))
        return CGPath(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r), transform: nil).intersection(side)
    }

    /// The dawn seen through the ring, in the icon's canvas.
    static func drawView(_ ctx: CGContext, theme: SplashTheme) {
        let g = StemGeometry()
        let c = StemGeometry.center, r = StemGeometry.inner + 10
        let top = c.y - r, bottom = c.y + r
        let horizon = g.horizonY, sun = g.sunCenter, sunRadius = StemGeometry.sunRadius, planetRadius: CGFloat = 520
        ctx.saveGState()
        ctx.addPath(viewClip())
        ctx.clip()

        linear(ctx, theme.sky, [0, 0.6, 1], from: CGPoint(x: c.x, y: top), to: CGPoint(x: c.x, y: horizon))
        // The sun, its corona and its haze along the horizon: the icon's sun (`SunArt`).
        SunArt.draw(in: ctx, center: sun, radius: sunRadius, colors: theme.sunColors)

        // The planet's thin mint atmosphere: a soft line just outside its edge.
        let planet = CGPoint(x: sun.x, y: horizon + planetRadius)
        if let rim = gradient([theme.rim.alpha(0.9), theme.rim.alpha(0.45), theme.rim.alpha(0)], [0, 0.5, 1]) {
            ctx.drawRadialGradient(rim, startCenter: planet, startRadius: planetRadius - 7, endCenter: planet,
                                   endRadius: planetRadius + 17, options: [])
        }
        ctx.saveGState()
        ctx.addEllipse(in: CGRect(x: planet.x - planetRadius, y: planet.y - planetRadius, width: 2 * planetRadius, height: 2 * planetRadius))
        ctx.clip()
        radial(ctx, theme.planet, [0, 1], center: CGPoint(x: sun.x, y: horizon), radius: bottom - horizon + 40, extend: true)
        ctx.restoreGState()

        // The ring's shade on the top of the view.
        let shade = SplashColor(0x0A0830)
        linear(ctx, [shade.alpha(0.45), shade.alpha(0)], [0, 1], from: CGPoint(x: c.x, y: top), to: CGPoint(x: c.x, y: top + 60))
        ctx.restoreGState()
    }

    // MARK: Gradients

    static func gradient(_ colors: [SplashColor], _ stops: [CGFloat]) -> CGGradient? {
        CGGradient(colorsSpace: SplashColor.space, colors: colors.map(\.cgColor) as CFArray, locations: stops)
    }

    static func linear(_ ctx: CGContext, _ colors: [SplashColor], _ stops: [CGFloat], from: CGPoint, to: CGPoint) {
        guard let gradient = gradient(colors, stops) else { return }
        ctx.drawLinearGradient(gradient, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }

    static func radial(_ ctx: CGContext, _ colors: [SplashColor], _ stops: [CGFloat], center: CGPoint, radius: CGFloat, extend: Bool = false) {
        guard let gradient = gradient(colors, stops) else { return }
        ctx.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius,
                               options: extend ? [.drawsAfterEndLocation] : [])
    }
}

/// What only the Core Animation iris needs (`LaunchSplashView`, when the GPU dive isn't ready in
/// time), drawn off the main thread once the window has its size:
///
/// - the field again, with a hole under the ring where the app will show through. Its soft edge
///   lies under the ring's band and under the flap, never in sight;
/// - the hole's depth: what makes the opening read as a hole whatever shows through it. The
///   splash is a sheet with some thickness lying over the app, lit from the top left: it shades
///   what is under it (a soft shadow inside the opening, under the top-left edge), and the cut
///   edge catches the light (a thin rim, brightest on the
///   far side). One bitmap, drawn once; it scales with the hole.
nonisolated struct SplashIrisArt: Sendable {
    let field: SplashBitmap
    let depth: SplashBitmap
    /// Where `depth` lies on the screen, in points.
    let depthRect: CGRect

    /// Depth bitmap pixels per point: sharp up to a few times zoom; past that the edge moves fast.
    static let depthScale: CGFloat = 6
    /// The field's hole: a circle through the middle of the ring's band, cut straight under the
    /// flap (canvas units).
    static let fieldHoleRadius = (StemGeometry.inner + StemGeometry.outer) / 2
    static let fieldHoleCut = (SplashGeometry.flapReach + StemGeometry.creaseDistance) / 2 + 7

    /// Dimming over the whole opening: barely any. More made the page look like it sat behind
    /// dirty glass; the shadow under the edge is what gives the depth.
    static let ambient: CGFloat = 0.03
    /// The sheet's shadow on the app, cast down and right, away from the light (points).
    static let shadowAlpha: CGFloat = 0.28
    static let shadowBlur: CGFloat = 6
    static let shadowOffset = CGSize(width: 2.2, height: 3)
    /// The rim's width in points, and its strength on the edges facing away from the light and
    /// toward it.
    static let rimWidth: CGFloat = 0.7
    static let rimNear: CGFloat = 0.34
    static let rimFar: CGFloat = 0.62

    /// The opening in screen points: the window less the flap, drawn in by half a point so its
    /// edge stays under the mark's own.
    static func opening(in layout: SplashLayout) -> CGPath {
        let g = StemGeometry()
        let u = layout.unit, box = StemGeometry.box
        var toScreen = CGAffineTransform(translationX: layout.markRect.minX, y: layout.markRect.minY)
            .scaledBy(x: u, y: u).translatedBy(x: -box.minX, y: -box.minY)
        let r = layout.holeRadius, c = layout.center
        let window = CGPath(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r), transform: nil)
        let flap = g.flap.copy(using: &toScreen) ?? g.flap
        let open = window.subtracting(flap)
        let edge = open.copy(strokingWithWidth: 1, lineCap: .round, lineJoin: .round, miterLimit: 1)
        return open.subtracting(edge)
    }

    static func draw(theme: SplashTheme, layout: SplashLayout) -> SplashIrisArt? {
        let size = SplashArt.fieldSize
        let u = layout.unit, c = layout.center, n = SplashGeometry.normal
        guard layout.size.width > 0, layout.size.height > 0,
              let field = SplashBitmap(width: size, height: size, draw: { ctx in
                  ctx.saveGState()
                  ctx.scaleBy(x: CGFloat(size), y: CGFloat(size))
                  SplashArt.drawField(ctx, theme: theme)
                  ctx.restoreGState()
                  // The hole, in screen points.
                  ctx.scaleBy(x: CGFloat(size) / layout.size.width, y: CGFloat(size) / layout.size.height)
                  let r = fieldHoleRadius * u, cut = fieldHoleCut * u, far: CGFloat = 4000
                  let axis = CGPoint(x: -n.y, y: n.x)
                  let p = CGPoint(x: c.x + n.x * cut, y: c.y + n.y * cut)
                  let side = CGMutablePath()
                  side.move(to: CGPoint(x: p.x + axis.x * far, y: p.y + axis.y * far))
                  side.addLine(to: CGPoint(x: p.x - axis.x * far, y: p.y - axis.y * far))
                  side.addLine(to: CGPoint(x: p.x - axis.x * far - n.x * far, y: p.y - axis.y * far - n.y * far))
                  side.addLine(to: CGPoint(x: p.x + axis.x * far - n.x * far, y: p.y + axis.y * far - n.y * far))
                  side.closeSubpath()
                  ctx.addPath(CGPath(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r), transform: nil).intersection(side))
                  ctx.setBlendMode(.clear)
                  ctx.fillPath()
              }) else { return nil }

        let k = depthScale
        let pad = shadowBlur + 4
        let rect = CGRect(x: c.x - layout.holeRadius - pad, y: c.y - layout.holeRadius - pad,
                          width: 2 * (layout.holeRadius + pad), height: 2 * (layout.holeRadius + pad))
        let open = opening(in: layout)
        guard let depth = SplashBitmap(width: Int((rect.width * k).rounded(.up)), height: Int((rect.height * k).rounded(.up)), draw: { ctx in
            ctx.scaleBy(x: k, y: k)
            ctx.translateBy(x: -rect.minX, y: -rect.minY)
            ctx.addPath(open)
            ctx.clip()
            ctx.setFillColor(SplashColor(0x000000, alpha: Double(ambient)).cgColor)
            ctx.fill(rect)

            // The sheet around the opening, filled only so that it casts its shadow into it.
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: shadowOffset.width * k, height: -shadowOffset.height * k), blur: 2 * shadowBlur * k / 2,
                          color: SplashColor(0x000000, alpha: Double(shadowAlpha)).cgColor)
            ctx.addRect(rect.insetBy(dx: -4 * pad, dy: -4 * pad))
            ctx.addPath(open)
            ctx.setFillColor(SplashColor(0x000000).cgColor)
            ctx.fillPath(using: .evenOdd)
            ctx.restoreGState()

            // The lit edge: the inner half of a stroke along the opening, stronger down and right.
            ctx.saveGState()
            ctx.addPath(open.copy(strokingWithWidth: rimWidth * 2, lineCap: .round, lineJoin: .round, miterLimit: 1))
            ctx.clip()
            let white = SplashColor(0xFFFFFF)
            SplashArt.linear(ctx, [white.alpha(Double(rimNear)), white.alpha(Double(rimFar))], [0, 1],
                             from: CGPoint(x: rect.minX, y: rect.minY), to: CGPoint(x: rect.maxX, y: rect.maxY))
            ctx.restoreGState()
        }) else { return nil }
        return SplashIrisArt(field: field, depth: depth, depthRect: rect)
    }
}

/// The fold's pictures (`SplashFold`), drawn off the main thread beside `SplashArt` and from the same
/// shapes, so that once the corner has landed they compose to the mark's own picture:
///
/// - `base`: the mark up to where its paper can bend (`SplashFold.bendsFrom`), without its fold: the field
///   shadow, the ring's and the stem's paper;
/// - `shadow`: the fold's resting shadow on the paper, alone (it comes in as the paper lands);
/// - `front`: the rest of the ring's paper, lying flat, in `capFrame`;
/// - `strips`: the same piece of paper turned so that the crease runs level, four times one under the
///   other: its paper side, its coral underside, and what each turns to in the shade. Core Animation's strips are cut
///   from it (`SplashFoldStrips`).
///
/// Drawn only for a splash that folds (not under Reduce Motion), never on the main thread.
nonisolated struct SplashFoldArt: Sendable {
    let base: SplashBitmap
    let shadow: SplashBitmap
    let front: SplashBitmap
    let strips: SplashBitmap

    /// The ring's paper from `from` outward (canvas units along the crease's normal).
    static func corner(from: CGFloat) -> CGPath {
        StemGeometry.polygon(StemGeometry.clip(StemGeometry.circle(StemGeometry.center, StemGeometry.outer),
                                               through: StemGeometry.center + SplashGeometry.normal * from,
                                               normal: SplashGeometry.normal, keepPositive: true))
    }

    /// The corner's box in the canvas, worked out once (the render thread asks for it every frame).
    private static let cornerBox = corner(from: SplashFold.bendsFrom).boundingBoxOfPath

    /// The corner's picture, from the mark's corner (points): the corner's box and two points' margin,
    /// on whole pixels.
    static func capFrame(scale: CGFloat) -> CGRect {
        let box = cornerBox
        let a = SplashLayout.point(CGPoint(x: box.minX, y: box.minY)), b = SplashLayout.point(CGPoint(x: box.maxX, y: box.maxY))
        let minX = ((a.x - 2) * scale).rounded(.down) / scale, minY = ((a.y - 2) * scale).rounded(.down) / scale
        let maxX = ((b.x + 2) * scale).rounded(.up) / scale, maxY = ((b.y + 2) * scale).rounded(.up) / scale
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// One of `strips`' four pictures, in lengths of `unit` to a canvas unit: half its width along the
    /// crease, and from where to where it goes along the crease's normal.
    static func stripCell(unit: CGFloat, pixel: CGFloat) -> (half: CGFloat, from: CGFloat, to: CGFloat) {
        let from = max(SplashFold.bendsFrom * unit - pixel, StemGeometry.inner * unit), outer = StemGeometry.outer * unit
        return ((outer * outer - from * from).squareRoot() + 2 * pixel, from, outer + 2 * pixel)
    }

    /// Empty rows under each of `strips`' pictures, so a strip's soft edge never takes in the next one's.
    static let stripGap = 2

    /// The four pictures of the corner with its crease level, `scale` pixels to a length.
    static func drawStrips(theme: SplashTheme, unit: CGFloat, scale: CGFloat) -> SplashBitmap? {
        let cell = stripCell(unit: unit, pixel: 1 / scale)
        let width = Int((2 * cell.half * scale).rounded(.up)), height = Int(((cell.to - cell.from) * scale).rounded(.up))
        let n = SplashGeometry.normal, axis = CGPoint(x: -n.y, y: n.x), c = StemGeometry.center, crease = StemGeometry().creasePoint
        let outline = corner(from: 0)
        return SplashBitmap(width: width, height: 4 * (height + stripGap)) { ctx in
            for part in 0..<4 {
                ctx.saveGState()
                ctx.clip(to: CGRect(x: 0, y: part * (height + stripGap), width: width, height: height))
                ctx.translateBy(x: 0, y: CGFloat(part * (height + stripGap)))
                ctx.scaleBy(x: CGFloat(width) / (2 * cell.half), y: CGFloat(height) / (cell.to - cell.from))
                ctx.translateBy(x: cell.half, y: cell.to)
                // Along the crease to the right, out of the ring upward.
                ctx.concatenate(CGAffineTransform(a: axis.x * unit, b: -n.x * unit, c: axis.y * unit, d: -n.y * unit, tx: 0, ty: 0))
                ctx.translateBy(x: -c.x, y: -c.y)
                ctx.addPath(outline)
                ctx.clip()
                switch part {
                case 0: SplashArt.drawPaper(ctx, theme: theme)
                case 1:
                    let tip = crease + n * (StemGeometry.outer - StemGeometry.creaseDistance)
                    SplashArt.linear(ctx, theme.curl, SplashTheme.curlStops, from: crease, to: tip)
                default:
                    ctx.setFillColor((part == 2 ? theme.flapShade : SplashFold.deep(theme)).cgColor)
                    ctx.fill(StemGeometry.box)
                }
                ctx.restoreGState()
            }
        }
    }

    /// Bumped whenever the fold bitmap recipe changes so cached bitmaps regenerate cleanly.
    static let cacheRecipeVersion: UInt32 = 2

    static func draw(
        theme: SplashTheme,
        scale: CGFloat,
        cacheDirectory: URL? = nil,
        readCache: Bool = true,
        writeSynchronously: Bool = false
    ) -> SplashFoldArt? {
        let s = max(scale, 1)
        let tile = SplashLayout.tileFrame(scale: s), cap = capFrame(scale: s), cell = stripCell(unit: SplashLayout.unit, pixel: 1 / s)
        let tileWidth = Int((tile.width * s).rounded()), tileHeight = Int((tile.height * s).rounded())
        let capWidth = Int((cap.width * s).rounded()), capHeight = Int((cap.height * s).rounded())
        let expected = [(tileWidth, tileHeight), (tileWidth, tileHeight), (capWidth, capHeight),
                        (Int((2 * cell.half * s).rounded(.up)), 4 * (Int(((cell.to - cell.from) * s).rounded(.up)) + stripGap))]
        let cacheURL = cacheDirectory.map { dir in
            let key = SplashDiskCache.artKey(
                prefix: "fold", theme: theme, scale: s, recipeVersion: cacheRecipeVersion,
                metrics: [tile.minX, tile.minY, tile.width, tile.height,
                          cap.minX, cap.minY, cap.width, cap.height, CGFloat(FixedChoices.splashMarkWidth)]
            )
            return dir.appending(path: key + ".bin")
        }
        let began = DispatchTime.now()
        if readCache, let cacheURL, let data = try? Data(contentsOf: cacheURL, options: .mappedIfSafe),
           let bitmaps = SplashDiskCache.decodeBitmaps(data, expectedSizes: expected) {
            SplashDiskCache.took("fold", read: true, since: began)
            return SplashFoldArt(base: bitmaps[0], shadow: bitmaps[1], front: bitmaps[2], strips: bitmaps[3])
        }
        let k = s * SplashLayout.unit
        func picture(_ frame: CGRect, _ draw: (CGContext) -> Void) -> SplashBitmap? {
            SplashBitmap(width: Int((frame.width * s).rounded()), height: Int((frame.height * s).rounded())) { ctx in
                ctx.scaleBy(x: s, y: s)
                ctx.translateBy(x: -frame.minX, y: -frame.minY)
                ctx.scaleBy(x: SplashLayout.unit, y: SplashLayout.unit)
                ctx.translateBy(x: -StemGeometry.box.minX, y: -StemGeometry.box.minY)
                draw(ctx)
            }
        }
        guard let base = picture(tile, {
                  SplashArt.drawMark($0, theme: theme, pixelsPerUnit: k, parts: [.fieldShadow, .paper], cut: SplashFold.bendsFrom)
              }),
              let shadow = picture(tile, { SplashArt.drawMark($0, theme: theme, pixelsPerUnit: k, parts: .flapShadow) }),
              let front = picture(cap, { ctx in
                  // A physical pixel into the ring: the two part-covered edges would otherwise leave a
                  // faint seam on the flat corner (design review). That pixel never lifts.
                  ctx.addPath(corner(from: max(SplashFold.bendsFrom - 1 / k, StemGeometry.inner)))
                  ctx.clip()
                  SplashArt.drawPaper(ctx, theme: theme)
              }),
              let strips = drawStrips(theme: theme, unit: SplashLayout.unit, scale: s) else { return nil }
        let foldArt = SplashFoldArt(base: base, shadow: shadow, front: front, strips: strips)
        SplashDiskCache.took("fold", read: false, since: began)
        if let cacheURL {
            SplashDiskCache.saveBitmaps(
                [base, shadow, front, strips], to: cacheURL, prefix: "fold", recipeVersion: cacheRecipeVersion,
                synchronously: writeSynchronously
            )
        }
        return foldArt
    }
}

/// Isolation-safe disk cache for the splash's rendered bitmaps and compiled Metal pipeline archives.
/// Lives in `TestIsolation.folder("SplashCache")` during isolated runs and in `Caches/SplashCache`
/// otherwise; never touched on the main thread.
nonisolated enum SplashDiskCache {
    private static let bitmapMagic: UInt32 = 0x4253_4C50 // "PLSB"
    /// Format v2 adds a 64-bit FNV-1a payload checksum at bytes 16..<24.
    private static let bitmapFormatVersion: UInt32 = 2
    static let bitmapHeaderBytes = 24
    /// Maximum cached bitmap files kept per kind (`art` / `fold`): covers all 4 icon choices across 2 scales.
    static let maxBitmapEntriesPerKind = 8

    /// Skip persistent splash caching during `-PlainResetStore` launches so splash workers never
    /// race async test-store deletion and cold-launch perf runs stay deterministic.
    static func isEnabled(arguments: [String]) -> Bool {
        !arguments.contains(TestIsolation.resetArgument)
    }

    private static let times = Mutex<[String]>([])

    /// Whether a part was read back or made, and how long that took: for an isolated run's report.
    static func took(_ part: String, read: Bool, since: DispatchTime) {
        guard TestIsolation.isActive else { return }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - since.uptimeNanoseconds) / 1_000_000
        times.withLock { $0.append(part + (read ? " read " : " made ") + String(format: "%.1f", ms)) }
    }

    static var taken: String? {
        let all = times.withLock { $0.sorted() }
        return all.isEmpty ? nil : "pictures " + all.joined(separator: ", ")
    }

    static func directory() -> URL? {
        if let isolated = TestIsolation.folder("SplashCache") { return isolated }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appending(path: "SplashCache", directoryHint: .isDirectory)
    }

    /// Deterministic FNV-1a 64-bit hash (stable across launches, unlike `Hasher`).
    struct FNV64 {
        private(set) var state: UInt64 = 0xCBF2_9CE4_8422_2325

        mutating func mix(bytes: UnsafeRawBufferPointer) {
            for byte in bytes {
                state ^= UInt64(byte)
                state &*= 0x0000_0100_0000_01B3
            }
        }

        mutating func mix(_ value: UInt64) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { mix(bytes: $0) }
        }

        mutating func mix(_ value: UInt32) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { mix(bytes: $0) }
        }

        mutating func mix(_ value: Double) {
            mix(value.bitPattern)
        }

        mutating func mix(_ string: String) {
            mix(UInt64(string.utf8.count))
            for byte in string.utf8 {
                state ^= UInt64(byte)
                state &*= 0x0000_0100_0000_01B3
            }
        }

        mutating func mix(_ color: SplashColor) {
            mix(color.r)
            mix(color.g)
            mix(color.b)
            mix(color.a)
        }

        mutating func mix(_ colors: [SplashColor]) {
            mix(UInt64(colors.count))
            for color in colors { mix(color) }
        }

        var hex: String { String(format: "%016llx", state) }
    }

    static func artKey(prefix: String, theme: SplashTheme, scale: CGFloat, recipeVersion: UInt32, metrics: [CGFloat]) -> String {
        let scaleKey = Int((scale * 100).rounded())
        var hash = FNV64()
        hash.mix(recipeVersion)
        hash.mix(UInt64(scaleKey))
        hash.mix(theme.field)
        hash.mix(theme.bloomNear)
        hash.mix(theme.bloomFar)
        hash.mix(theme.paper)
        hash.mix(theme.paperWarm)
        hash.mix(theme.flapShade)
        hash.mix(theme.highlight)
        hash.mix(theme.curl)
        hash.mix(theme.sky)
        hash.mix(theme.planet)
        hash.mix(theme.rim)
        hash.mix(theme.sun)
        hash.mix(theme.glow)
        for m in metrics { hash.mix(Double(m)) }
        return "\(prefix)-v\(recipeVersion)-s\(scaleKey)-\(hash.hex)"
    }

    /// Hardware-accelerated SHA-256 (truncated to 64 bits) over raw bitmap payload bytes so
    /// same-size pixel corruption is reliably detected on load with no linear XOR collisions.
    static func payloadChecksum(_ buffer: UnsafeRawBufferPointer) -> UInt64 {
        let digest = SHA256.hash(data: buffer)
        return digest.withUnsafeBytes { raw in
            UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: 0, as: UInt64.self))
        }
    }

    /// Bitmaps of the opening's paper, which depend on the screen's size too: read back if kept, else
    /// made and kept for the next start. Two screens (the Duo's) of the icon worn and the one before.
    static func kept(
        _ prefix: String, theme: SplashTheme, layout: SplashLayout, recipeVersion: UInt32, sizes: [(width: Int, height: Int)],
        in directory: URL?, reads: Bool, writeSynchronously: Bool, make: () -> [SplashBitmap]?
    ) -> [SplashBitmap]? {
        let url = directory?.appending(path: artKey(
            prefix: prefix, theme: theme, scale: layout.scale, recipeVersion: recipeVersion, metrics: [layout.size.width, layout.size.height, CGFloat(FixedChoices.splashMarkWidth)]
        ) + ".bin")
        let began = DispatchTime.now()
        if reads, let url, let data = try? Data(contentsOf: url, options: .mappedIfSafe), let kept = decodeBitmaps(data, expectedSizes: sizes) {
            took(prefix, read: true, since: began)
            return kept
        }
        guard let made = make() else { return nil }
        took(prefix, read: false, since: began)
        if let url { saveBitmaps(made, to: url, prefix: prefix, recipeVersion: recipeVersion, synchronously: writeSynchronously, maxEntries: 4) }
        return made
    }

    static func encodeBitmaps(_ bitmaps: [SplashBitmap]) -> Data? {
        var total = bitmapHeaderBytes
        for bitmap in bitmaps {
            let (pixels, o1) = bitmap.width.multipliedReportingOverflow(by: bitmap.height)
            let (bytes, o2) = pixels.multipliedReportingOverflow(by: 4)
            let (withHeader, o3) = bytes.addingReportingOverflow(8)
            let (nextTotal, o4) = total.addingReportingOverflow(withHeader)
            guard !o1, !o2, !o3, !o4, bitmap.bytes != nil else { return nil }
            total = nextTotal
        }
        guard total <= Int(UInt32.max) else { return nil }
        var data = Data()
        data.reserveCapacity(total)
        func append(_ value: UInt32) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func append(_ value: UInt64) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        append(bitmapMagic)
        append(bitmapFormatVersion)
        append(UInt32(bitmaps.count))
        append(UInt32(total))
        append(UInt64(0)) // payload checksum patched below
        for bitmap in bitmaps {
            guard let bytes = bitmap.bytes else { return nil }
            append(UInt32(bitmap.width))
            append(UInt32(bitmap.height))
            let rowBytes = bitmap.width * 4
            if bitmap.bytesPerRow == rowBytes {
                data.append(bytes.assumingMemoryBound(to: UInt8.self), count: rowBytes * bitmap.height)
            } else {
                for y in 0..<bitmap.height {
                    data.append(bytes.advanced(by: y * bitmap.bytesPerRow).assumingMemoryBound(to: UInt8.self), count: rowBytes)
                }
            }
        }
        guard data.count == total else { return nil }
        let checksum = data.withUnsafeBytes { raw in
            payloadChecksum(UnsafeRawBufferPointer(rebasing: raw[bitmapHeaderBytes..<raw.count]))
        }
        var leChecksum = checksum.littleEndian
        withUnsafeBytes(of: &leChecksum) { bytes in
            data.replaceSubrange(16..<24, with: bytes)
        }
        return data
    }

    static func decodeBitmaps(_ data: Data, expectedSizes: [(width: Int, height: Int)]) -> [SplashBitmap]? {
        data.withUnsafeBytes { raw -> [SplashBitmap]? in
            guard raw.count >= bitmapHeaderBytes else { return nil }
            let magic = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
            let version = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
            let count = Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self)))
            let totalBytes = Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 12, as: UInt32.self)))
            let storedChecksum = UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: 16, as: UInt64.self))
            guard magic == bitmapMagic, version == bitmapFormatVersion, count == expectedSizes.count, totalBytes == raw.count else {
                return nil
            }
            let payload = UnsafeRawBufferPointer(rebasing: raw[bitmapHeaderBytes..<raw.count])
            guard payloadChecksum(payload) == storedChecksum else { return nil }
            var offset = bitmapHeaderBytes
            var out: [SplashBitmap] = []
            out.reserveCapacity(count)
            for expected in expectedSizes {
                guard offset + 8 <= raw.count else { return nil }
                let w = Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
                let h = Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self)))
                offset += 8
                guard w == expected.width, h == expected.height, w > 0, h > 0 else { return nil }
                let (pixels, o1) = w.multipliedReportingOverflow(by: h)
                let (byteCount, o2) = pixels.multipliedReportingOverflow(by: 4)
                guard !o1, !o2, byteCount >= 0, offset + byteCount <= raw.count else { return nil }
                let slice = UnsafeRawBufferPointer(rebasing: raw[offset..<(offset + byteCount)])
                guard let bitmap = SplashBitmap(width: w, height: h, pixels: slice) else { return nil }
                out.append(bitmap)
                offset += byteCount
            }
            guard offset == raw.count else { return nil }
            return out
        }
    }

    static func saveBitmaps(
        _ bitmaps: [SplashBitmap],
        to url: URL,
        prefix: String,
        recipeVersion: UInt32,
        synchronously: Bool,
        maxEntries: Int = maxBitmapEntriesPerKind
    ) {
        let write: @Sendable () -> Void = {
            guard let data = encodeBitmaps(bitmaps) else { return }
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
            pruneBitmapCache(in: dir, keeping: url.lastPathComponent, prefix: prefix, recipeVersion: recipeVersion, maxEntries: maxEntries)
        }
        if synchronously {
            write()
        } else {
            DispatchQueue.global(qos: .utility).async(execute: write)
        }
    }

    /// Removes superseded recipe-version bitmap files for `prefix` and caps current-version entries
    /// to `maxEntries` most recently modified files so cache growth stays bounded.
    static func pruneBitmapCache(
        in directory: URL,
        keeping keepName: String,
        prefix: String,
        recipeVersion: UInt32,
        maxEntries: Int = maxBitmapEntriesPerKind
    ) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let kindPrefix = "\(prefix)-"
        let versionPrefix = "\(prefix)-v\(recipeVersion)-"
        var currentVersion: [(url: URL, modified: Date)] = []
        for file in files {
            let name = file.lastPathComponent
            guard name.hasPrefix(kindPrefix), name.hasSuffix(".bin"), name != keepName else { continue }
            if !name.hasPrefix(versionPrefix) {
                try? fm.removeItem(at: file)
                continue
            }
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            currentVersion.append((file, modified))
        }
        let allowedOthers = max(0, maxEntries - 1)
        guard currentVersion.count > allowedOthers else { return }
        currentVersion.sort { lhs, rhs in
            if lhs.modified != rhs.modified { return lhs.modified > rhs.modified }
            return lhs.url.lastPathComponent > rhs.url.lastPathComponent
        }
        for stale in currentVersion.dropFirst(allowedOthers) {
            try? fm.removeItem(at: stale.url)
        }
    }
}
