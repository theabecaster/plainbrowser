#if os(iOS)
import BrowserCore
import CoreGraphics
import DesignSystem
import Metal
import QuartzCore
import SwiftUI
import UIKit

/// Everything a picture of the card depends on (docs/decisions.md, "Passport: the card turns as
/// paper"): a new picture when any of it changes, never one from before. The card shows no photo.
/// The code is not in the pictures: it is issued as the back comes up and renewed while it shows,
/// so the renderer takes it apart (`PassportCardTurn.showCode`), cleared the moment it changes.
struct PassportCardArtKey: Hashable {
    var face: PassportCardFace
    var icon: AppIconChoice
    var colorScheme: ColorScheme
    var contrast: ColorSchemeContrast
    var typeSize: DynamicTypeSize
    var width: CGFloat
    var scale: CGFloat
    var showsSheen: Bool

    /// A stable number for the renderer to compare (this process only).
    var id: Int { hashValue }
}

/// The card's layout for its pictures and its layer, in points.
nonisolated enum PassportCardPictureLayout {
    /// Room around the card in its shadow's picture: the live card's shadow (radius 14, 6 pt down)
    /// fades out within it.
    static let shadowMargin: CGFloat = 36

    /// The layer around the card: its shadow, and the turned card's near edge, which perspective
    /// makes taller than the card (about 29% of half its height at a quarter turn) and whose shadow
    /// falls lower as it rises.
    static func margins(width: CGFloat, height: CGFloat) -> CGSize {
        let rise = width / 2 * CGFloat(PaperCardLook.shadowFall)
        let overhang = height / 2 * 0.3
        return CGSize(width: shadowMargin + 4, height: max(shadowMargin + rise, overhang) + 8)
    }
}

/// Makes the card's pictures. SwiftUI draws its own views only on the main thread
/// (`ImageRenderer`): those steps run there in short slices, one picture per run-loop turn, after
/// the Passport has opened; the mark, a Core Animation drawing (`StemMarkView`), is drawn by Core
/// Animation's own renderer (`CARenderer`) so it is the pixels the screen shows. The QR code, the
/// pixel work and the upload run on a utility queue.
@MainActor
enum PassportCardPictures {
    /// The last step that failed, for the probe.
    static var lastFailure = ""
    /// The pictures for `key`, nil when the card cannot be drawn this way (no Metal, cancelled).
    static func make(key: PassportCardArtKey, environment: EnvironmentValues, passport: PassportEnvironment,
                     kit: PaperCardKit) async -> PaperCardArt? {
        let width = key.width, scale = key.scale
        let size = PassportCardMetrics.size(width: width)
        let unit = width / 354
        func slice() async -> Bool {
            try? await Task.sleep(for: .milliseconds(16))
            return !Task.isCancelled
        }
        func render(_ view: some View, _ size: CGSize) -> CGImage? {
            let renderer = ImageRenderer(content: view.environment(\.self, environment).frame(width: size.width, height: size.height))
            renderer.scale = scale
            renderer.isOpaque = false
            return renderer.cgImage
        }
        let padded = CGSize(width: size.width + 2 * PassportCardPictureLayout.shadowMargin,
                            height: size.height + 2 * PassportCardPictureLayout.shadowMargin)
        let face = key.face
        lastFailure = "faces"
        guard let front = render(PassportCardFront(face: face, width: width, showsSheen: false, picture: .card), size), await slice(),
              let ink = render(PassportCardFront(face: face, width: width, showsSheen: false, picture: .ink), size), await slice(),
              // The back's paper and mark: the code is the renderer's own (`showCode`).
              let back = render(PassportCardBack(code: nil, environment: passport, width: width, picture: .some(nil)), size), await slice(),
              let shadowFront = render(PassportCardGround(shadowed: true).padding(PassportCardPictureLayout.shadowMargin), padded), await slice(),
              let shadowBack = render(PassportCardGround(color: Color(uiColor: BrandArt.paperField), shadowed: true)
                .padding(PassportCardPictureLayout.shadowMargin).environment(\.colorScheme, .light), padded), await slice(),
              let sheen = render(PassportCardFront.sheenGradient(colorScheme: key.colorScheme), CGSize(width: width * 0.9, height: 1)),
              await slice()
        else { return nil }
        let frontMarkRect = CGRect(x: 18 * unit, y: 18 * unit, width: 34 * unit * MarkGeometry.aspect, height: 34 * unit)
        let backMarkRect = CGRect(x: Spacing.m, y: Spacing.m, width: 24 * MarkGeometry.aspect, height: 24)
        lastFailure = "mark"
        guard let frontMark = await markImage(icon: key.icon, size: frontMarkRect.size, scale: scale, kit: kit), await slice(),
              let backMark = await markImage(icon: .dawn, size: backMarkRect.size, scale: scale, kit: kit)
        else { return nil }
        let traits = UITraitCollection(traitsFrom: [
            UITraitCollection(userInterfaceStyle: key.colorScheme == .dark ? .dark : .light),
            UITraitCollection(accessibilityContrast: key.contrast == .increased ? .high : .normal),
        ])
        let light = UITraitCollection(traitsFrom: [traits, UITraitCollection(userInterfaceStyle: .light)])
        let ground = Palette.surface.resolvedColor(with: traits)
        let paperField = BrandArt.paperField.resolvedColor(with: light)
        let inputs = Inputs(
            key: key.id, width: size.width, height: size.height, scale: scale,
            front: front, ink: ink, back: back, shadowFront: shadowFront, shadowBack: shadowBack, sheen: sheen,
            frontMark: frontMark, frontMarkRect: frontMarkRect, backMark: backMark, backMarkRect: backMarkRect, code: nil,
            ground: rgb(ground), edge: rgb(ground) * 0.5 + rgb(paperField) * 0.5,
            shadowFrontColor: rgb(Palette.floatingShadow.resolvedColor(with: traits)),
            shadowBackColor: rgb(Palette.floatingShadow.resolvedColor(with: light)),
            sheenMode: key.colorScheme == .dark ? 1 : 0, showsSheen: key.showsSheen
        )
        lastFailure = "bitmaps"
        return await Task.detached(priority: .utility) { () -> PaperCardArt? in
            guard let pictures = inputs.pictures() else { return nil }
            return try? PaperCardArt(pictures, kit: kit)
        }.value
    }

    private static func rgb(_ color: UIColor) -> SIMD3<Float> {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        return SIMD3(Float(r), Float(g), Float(b))
    }

    /// The code's picture as a texture the back's shader lays at `rect` (points from the back's
    /// top left), centred as the live back centres its image. Off the main thread.
    nonisolated static func codeTexture(_ string: String, width: CGFloat, scale: CGFloat, kit: PaperCardKit) -> (texture: MTLTexture, rect: CGRect)? {
        let size = PassportCardMetrics.size(width: width)
        let side = size.height - 2 * 16
        let pixels = Int((side * scale).rounded(.down))
        guard let rendered = PassportQR.render(string, sidePixels: pixels) else { return nil }
        let image = rendered.image
        let w = image.width, h = image.height
        var data = Data(count: w * h * 4)
        let drawn = data.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: SplashColor.space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn, let texture = try? data.withUnsafeBytes({ raw -> MTLTexture in
            try PaperMetal.texture(bytes: raw.baseAddress!, width: w, height: h, bytesPerRow: w * 4, device: kit.device, queue: kit.queue)
        }) else { return nil }
        let cardW = (size.width * scale).rounded(), cardH = (size.height * scale).rounded()
        let x = ((cardW - CGFloat(w)) / 2).rounded() / scale, y = ((cardH - CGFloat(h)) / 2).rounded() / scale
        return (texture, CGRect(x: x, y: y, width: CGFloat(w) / scale, height: CGFloat(h) / scale))
    }

    /// The mark as Core Animation draws it on screen, at `scale`, premultiplied BGRA.
    static func markImage(icon: AppIconChoice, size: CGSize, scale: CGFloat, kit: PaperCardKit) async -> CGImage? {
        // Its layers are made and laid out in their own transaction, committed before Core
        // Animation's renderer reads them (an uncommitted tree draws nothing).
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let view = StemMarkView(shadowed: false, theme: SplashTheme.theme(for: icon))
        view.frame = CGRect(origin: .zero, size: size)
        view.layoutIfNeeded()
        let width = Int((size.width * scale).rounded(.up)), height = Int((size.height * scale).rounded(.up))
        guard width > 0, height > 0 else { return nil }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .shared
        guard let texture = kit.device.makeTexture(descriptor: d) else { return nil }
        let root = CALayer()
        root.anchorPoint = .zero
        root.bounds = CGRect(x: 0, y: 0, width: width, height: height)
        root.sublayerTransform = CATransform3DMakeScale(scale, scale, 1)
        view.layer.anchorPoint = .zero
        view.layer.position = .zero
        root.addSublayer(view.layer)
        CATransaction.commit()
        CATransaction.flush()
        let renderer = CARenderer(mtlTexture: texture, options: [
            kCARendererColorSpace: SplashColor.space, kCARendererMetalCommandQueue: kit.queue,
        ])
        renderer.layer = root
        renderer.bounds = root.bounds
        renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
        renderer.addUpdate(renderer.bounds)
        renderer.render()
        renderer.endFrame()
        // Core Animation's renderer finishes on the GPU in its own time: the pixels are read off the
        // main thread once they are there (a few milliseconds), for at most 0.3 s.
        let box = MarkTexture(texture: texture, view: view, renderer: renderer)
        let read = await Task.detached(priority: .userInitiated) { () -> [UInt8]? in
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            var previous: [UInt8]?
            for _ in 0..<150 {
                box.texture.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
                // Done: drawn, and the same on two reads.
                if bytes.contains(where: { $0 != 0 }) {
                    if previous == bytes { return bytes }
                    previous = bytes
                }
                try? await Task.sleep(for: .milliseconds(2))
            }
            return nil
        }.value
        _ = box
        // Core Animation's renderer gave nothing: no pictures, the live card stays (Core Graphics
        // cannot draw the mark's folded corner, a 3D transform).
        guard let bytes = read else { return nil }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: SplashColor.space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// The mark's texture while its pixels are read, and what drew it, kept alive until then.
    nonisolated struct MarkTexture: @unchecked Sendable {
        let texture: MTLTexture
        let view: AnyObject
        let renderer: AnyObject
    }

    /// What the utility queue turns into bitmaps.
    nonisolated struct Inputs: @unchecked Sendable {
        var key: Int
        var width: CGFloat
        var height: CGFloat
        var scale: CGFloat
        var front, ink, back, shadowFront, shadowBack, sheen: CGImage
        var frontMark: CGImage
        var frontMarkRect: CGRect
        var backMark: CGImage
        var backMarkRect: CGRect
        /// The code's picture, drawn whole pixels to a module, centred, as the live back shows it.
        var code: CGImage?
        var ground, edge, shadowFrontColor, shadowBackColor: SIMD3<Float>
        var sheenMode: Float
        var showsSheen: Bool

        func pictures() -> PaperCardPictures? {
            let w = Int((width * scale).rounded()), h = Int((height * scale).rounded())
            let m = Int((PassportCardPictureLayout.shadowMargin * scale).rounded())
            guard let frontBits = bgra(front, w, h, mark: (frontMark, frontMarkRect)),
                  let inkBits = coverage(ink, w, h, mark: (frontMark, frontMarkRect)),
                  let backBits = bgra(back, w, h, mark: (backMark, backMarkRect), code: code),
                  let sheenBits = bgra(sheen, sheen.width, 1, mark: nil),
                  let cardCover = coverage(front, w, h, mark: nil),
                  let shadowF = shadow(shadowFront, cover: cardCover, w: w, h: h, margin: m),
                  let shadowB = shadow(shadowBack, cover: cardCover, w: w, h: h, margin: m)
            else { return nil }
            return PaperCardPictures(
                key: key, width: width, height: height, scale: scale, radius: PassportCardMetrics.radius,
                shadowMargin: PassportCardPictureLayout.shadowMargin,
                front: frontBits, ink: inkBits, sheen: sheenBits, back: backBits, shadowFront: shadowF, shadowBack: shadowB,
                ground: ground, edge: edge, shadowFrontColor: shadowFrontColor, shadowBackColor: shadowBackColor,
                sheenMode: sheenMode, showsSheen: showsSheen
            )
        }

        /// Draws `image` (and the mark over it) into premultiplied BGRA, sRGB, top row first.
        private func bgra(_ image: CGImage, _ w: Int, _ h: Int, mark: (CGImage, CGRect)?, code: CGImage? = nil) -> PaperBitmap? {
            var data = Data(count: w * h * 4)
            let ok = data.withUnsafeMutableBytes { raw -> Bool in
                guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                          space: SplashColor.space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
                else { return false }
                draw(image, mark: mark, in: ctx, w, h)
                if let code {
                    ctx.interpolationQuality = .none
                    let x = ((CGFloat(w) - CGFloat(code.width)) / 2).rounded(), y = ((CGFloat(h) - CGFloat(code.height)) / 2).rounded()
                    ctx.draw(code, in: CGRect(x: x, y: y, width: CGFloat(code.width), height: CGFloat(code.height)))
                }
                return true
            }
            return ok ? PaperBitmap(bytes: data, width: w, height: h, bytesPerRow: w * 4, format: .bgra8Unorm) : nil
        }

        /// The image's coverage (its alpha), one byte a pixel.
        private func coverage(_ image: CGImage, _ w: Int, _ h: Int, mark: (CGImage, CGRect)?) -> PaperBitmap? {
            guard let full = bgra(image, w, h, mark: mark) else { return nil }
            return Self.alpha(full)
        }

        /// The alpha of premultiplied BGRA (its fourth byte), one byte a pixel.
        static func alpha(_ b: PaperBitmap) -> PaperBitmap {
            var out = Data(count: b.width * b.height)
            out.withUnsafeMutableBytes { o in
                b.bytes.withUnsafeBytes { i in
                    let src = i.bindMemory(to: UInt8.self), dst = o.bindMemory(to: UInt8.self)
                    for p in 0..<(b.width * b.height) { dst[p] = src[p * 4 + 3] }
                }
            }
            return PaperBitmap(bytes: out, width: b.width, height: b.height, bytesPerRow: b.width, format: .r8Unorm)
        }

        private func draw(_ image: CGImage, mark: (CGImage, CGRect)?, in ctx: CGContext, _ w: Int, _ h: Int) {
            ctx.interpolationQuality = .none
            ctx.setBlendMode(.copy)
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let (markImage, rect) = mark else { return }
            ctx.setBlendMode(.normal)
            // Bitmap contexts run up from the bottom; the card's rect runs down from the top.
            let r = CGRect(x: (rect.minX * scale).rounded(), y: CGFloat(h) - (rect.minY * scale).rounded() - CGFloat(markImage.height),
                           width: CGFloat(markImage.width), height: CGFloat(markImage.height))
            ctx.draw(markImage, in: r)
        }

        /// The card's own shadow, alone, as coverage: the live picture's pixels where the card does
        /// not cover them (so at rest it is the live shadow to the pixel), and under the card, where
        /// the live picture shows paper, the same shadow drawn by Core Graphics.
        private func shadow(_ picture: CGImage, cover: PaperBitmap, w: Int, h: Int, margin m: Int) -> PaperBitmap? {
            let pw = w + 2 * m, ph = h + 2 * m
            guard var live = coverage(picture, pw, ph, mark: nil) else { return nil }
            // Under the card: the rounded card far off to the left, its shadow thrown back in.
            var bake = Data(count: pw * ph * 4)
            let s = scale
            let drawn = bake.withUnsafeMutableBytes { raw -> Bool in
                guard let ctx = CGContext(data: raw.baseAddress, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: pw * 4,
                                          space: SplashColor.space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
                else { return false }
                let far = CGFloat(pw) * 4
                let rect = CGRect(x: CGFloat(m) - far, y: CGFloat(m), width: CGFloat(w), height: CGFloat(h))
                let path = UIBezierPath(roundedRect: rect, cornerRadius: PassportCardMetrics.radius * s).cgPath
                ctx.setShadow(offset: CGSize(width: far, height: -6 * s), blur: 14 * s,
                              color: CGColor(gray: 0, alpha: 0.10))
                ctx.addPath(path)
                ctx.fillPath()
                return true
            }
            guard drawn else { return nil }
            let under = Self.alpha(PaperBitmap(bytes: bake, width: pw, height: ph, bytesPerRow: pw * 4, format: .bgra8Unorm)).bytes
            live.bytes.withUnsafeMutableBytes { liveRaw in
                under.withUnsafeBytes { underRaw in
                    cover.bytes.withUnsafeBytes { coverRaw in
                        let l = liveRaw.bindMemory(to: UInt8.self), u = underRaw.bindMemory(to: UInt8.self)
                        let c = coverRaw.bindMemory(to: UInt8.self)
                        for y in 0..<h {
                            for x in 0..<w where c[y * w + x] > 0 {
                                let i = (y + m) * pw + (x + m)
                                l[i] = u[i]
                            }
                        }
                    }
                }
            }
            return live
        }
    }
}

/// The card's pictures: one entry, made ahead, kept for the next opening while they still show
/// exactly that card (the key), given back on a memory warning, and in the background when no
/// Passport is open.
@MainActor
final class PassportCardArtCache {
    static let shared = PassportCardArtCache()

    private(set) var art: PaperCardArt?
    private var observer: NSObjectProtocol?

    private var background: NSObjectProtocol?

    private init() {
        // A memory warning: the card on screen gives its pictures back too (it shows live, and
        // makes them again later). The background: only kept pictures of a closed Passport go; an
        // open card keeps its own.
        observer = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                PassportCardArtCache.shared.onMemoryWarning?()
                PassportCardArtCache.shared.empty()
            }
        }
        background = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                if PassportCardArtCache.shared.onMemoryWarning == nil { PassportCardArtCache.shared.empty() }
            }
        }
    }

    /// Called on a memory warning: the card in use gives its pictures back (it shows live).
    var onMemoryWarning: (() -> Void)?

    func store(_ art: PaperCardArt?) { self.art = art }
    func empty() { art = nil }
}
#endif
