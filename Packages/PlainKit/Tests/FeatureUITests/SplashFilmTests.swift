#if canImport(Metal)
import CoreGraphics
import Foundation
import ImageIO
import Metal
import QuartzCore
import Testing
import UniformTypeIdentifiers
@testable import BrowserCore
@testable import FeatureUI

/// The splash's frames drawn off screen, on a Mac as on a phone: the renderer's own painter into a
/// texture (docs/decisions.md, "Launch splash: one sheet of paper").
enum SplashFilm {
    struct Frame {
        let width: Int, height: Int
        var bytes: [UInt8]

        /// Premultiplied (r, g, b, a), 0...255.
        func pixel(_ x: Int, _ y: Int) -> SIMD4<Int> {
            let i = (y * width + x) * 4
            return SIMD4(Int(bytes[i + 2]), Int(bytes[i + 1]), Int(bytes[i]), Int(bytes[i + 3]))
        }

        func image() -> CGImage? {
            var copy = bytes
            return copy.withUnsafeMutableBytes { buffer in
                CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: SplashColor.space,
                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)?.makeImage()
            }
        }
    }

    static func painter(_ theme: SplashTheme, size: CGSize, scale: CGFloat, grained: Bool = true) throws -> SplashPainter {
        let layout = SplashLayout(size: size, scale: scale)
        var art = try #require(SplashArt.draw(theme: theme, scale: scale))
        if grained { art.grain = SplashGrain.tile(theme: theme, layout: layout) }
        let foldArt = try #require(SplashFoldArt.draw(theme: theme, scale: scale))
        let kit = try SplashKit(art: { art }, fold: { foldArt })
        let painter = try SplashPainter(kit: kit, layout: layout, folds: true, grained: grained)
        // The kit does without a fold it cannot build: here that is a failure.
        try #require(painter.folds)
        return painter
    }

    /// The frame `t` seconds after the dive's start (before 0: the still splash and, before that, the fold).
    static func frame(_ painter: SplashPainter, at t: Double) throws -> Frame {
        let layout = painter.timeline.layout
        let w = Int((layout.size.width * layout.scale).rounded()), h = Int((layout.size.height * layout.scale).rounded())
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .shared
        let target = try #require(painter.kit.device.makeTexture(descriptor: d))
        let cb = try #require(painter.encode(t: t, into: target))
        cb.commit()
        cb.waitUntilCompleted()
        try #require(cb.status == .completed)
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        target.getBytes(&bytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        return Frame(width: w, height: h, bytes: bytes)
    }

    /// `f` seconds into the fold, on the dive's clock.
    static func fold(_ f: Double) -> Double { f - SplashFold.added }

    static func write(_ image: CGImage, to url: URL) {
        guard let out = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(out, image, nil)
        CGImageDestinationFinalize(out)
    }
}

#if os(macOS)
/// The Core Animation fold drawn off screen (`CARenderer`), over what the splash has around it.
@MainActor enum StripFilm {
    /// The corner at `progress`, set still, or, with `seconds`, as its animations have it that long after they start.
    static func frame(_ theme: SplashTheme, size: CGSize, scale: CGFloat, at progress: Double, played seconds: Double? = nil) throws -> SplashFilm.Frame {
        let layout = SplashLayout(size: size, scale: scale)
        let art = try #require(SplashArt.draw(theme: theme, scale: scale)), fold = try #require(SplashFoldArt.draw(theme: theme, scale: scale))
        let strips = SplashFoldStrips(pictures: fold.strips.image, theme: theme, unit: layout.unit, pixel: 1 / scale)
        let whole = CGRect(origin: .zero, size: size)
        let root = CALayer(), points = CALayer()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.frame = CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale)
        root.addSublayer(points)
        points.bounds = whole
        points.anchorPoint = .zero
        points.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
        // iOS's way up: y down, in the layers and in their pictures.
        root.isGeometryFlipped = true
        func add(_ picture: SplashBitmap, _ frame: CGRect, _ opacity: Double = 1) {
            let layer = CALayer()
            layer.contents = picture.image
            layer.frame = frame
            layer.opacity = Float(opacity)
            points.addSublayer(layer)
        }
        add(art.field, whole)
        add(art.view, layout.viewRect)
        add(fold.base, layout.tileRect)
        strips.place(center: layout.center, bounds: whole)
        points.addSublayer(strips.paper)
        add(fold.shadow, layout.tileRect, SplashFold.resting(progress))
        points.addSublayer(strips.shadow)
        points.addSublayer(strips.underside)
        CATransaction.commit()
        CATransaction.flush()

        let device = try #require(MTLCreateSystemDefaultDevice())
        let w = Int(size.width * scale), h = Int(size.height * scale)
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .shared
        let target = try #require(device.makeTexture(descriptor: d)), queue = try #require(device.makeCommandQueue())
        let renderer = CARenderer(mtlTexture: target, options: [kCARendererMetalCommandQueue: queue, kCARendererColorSpace: SplashColor.space])
        renderer.layer = root
        renderer.bounds = root.frame
        CATransaction.flush()
        // Only layers that are shown somewhere keep an animation.
        let eye = CGPoint(x: size.width / 2, y: size.height / 2), start: CFTimeInterval = 100
        if seconds == nil {
            strips.show(progress, eye: eye)
        } else {
            // The layers' clock stands at that moment.
            root.speed = 0
            root.timeOffset = start + (seconds ?? 0)
            strips.play(at: start, duration: SplashFold.duration, eye: eye, rate: .default) { SplashFold.progress(at: $0 * SplashFold.duration) }
        }
        CATransaction.flush()
        renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
        renderer.addUpdate(renderer.bounds)
        renderer.render()
        renderer.endFrame()
        let done = try #require(queue.makeCommandBuffer())
        done.commit()
        done.waitUntilCompleted()
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        target.getBytes(&bytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        // The renderer's rows run up.
        let rows = stride(from: h - 1, through: 0, by: -1).flatMap { bytes[($0 * w * 4)..<(($0 + 1) * w * 4)] }
        return SplashFilm.Frame(width: w, height: h, bytes: rows)
    }
}
#endif

/// The fold as it is drawn, against what the owner asked of it (docs/decisions.md, "Launch splash: one
/// sheet of paper").
@Suite @MainActor struct SplashFoldFrameTests {
    private static let size = CGSize(width: 240, height: 240), scale: CGFloat = 3

    /// The pixel over a place in the ring: canvas units out along the crease's normal and along the crease.
    private static func pixel(_ along: CGFloat, _ across: CGFloat, in frame: SplashFilm.Frame) -> SIMD4<Int> {
        let layout = SplashLayout(size: size, scale: scale), n = SplashGeometry.normal
        let x = layout.center.x + (n.x * along - n.y * across) * layout.unit, y = layout.center.y + (n.y * along + n.x * across) * layout.unit
        return frame.pixel(Int(x * scale), Int(y * scale))
    }

    private static func apart(_ a: SIMD4<Int>, _ b: SIMD4<Int>) -> Int {
        max(abs(a.x - b.x), abs(a.y - b.y), abs(a.z - b.z), abs(a.w - b.w))
    }

    /// The window is a still circle through the whole turn: outside what the corner and its shadow cover,
    /// not a pixel of the ring or the window changes.
    @Test func theWindowNeverMoves() throws {
        let painter = try SplashFilm.painter(.dawn, size: Self.size, scale: Self.scale, grained: false)
        let still = try SplashFilm.frame(painter, at: SplashFilm.fold(0))
        for step in 1...11 {
            let frame = try SplashFilm.frame(painter, at: SplashFilm.fold(SplashFold.duration * Double(step) / 12))
            for along in stride(from: CGFloat(-300), through: 80, by: 6) {
                for across in stride(from: CGFloat(-300), through: 300, by: 6) {
                    #expect(Self.apart(Self.pixel(along, across, in: frame), Self.pixel(along, across, in: still)) <= 1, "step \(step) at \(along), \(across)")
                }
            }
        }
        // Up to the window's own edge, before anything hangs over it.
        for step in 1...5 {
            let frame = try SplashFilm.frame(painter, at: SplashFilm.fold(SplashFold.duration * Double(step) / 13))
            for along in stride(from: CGFloat(80), through: 210, by: 2) {
                for across in stride(from: CGFloat(-210), through: 210, by: 3) {
                    #expect(Self.apart(Self.pixel(along, across, in: frame), Self.pixel(along, across, in: still)) <= 1, "step \(step) at \(along), \(across)")
                }
            }
        }
        // The corner does move.
        let midway = try SplashFilm.frame(painter, at: SplashFilm.fold(SplashFold.duration * 0.6)), mark = try SplashFilm.frame(painter, at: -0.01)
        for end in [still, mark] { #expect(zip(midway.bytes, end.bytes).count { abs(Int($0) - Int($1)) > 40 } > 1000) }
        // The paper that bends is all outside the window.
        #expect(SplashFold.bendsFrom > StemGeometry.inner)
    }

    /// The last of the turn is the icon's fold, so the mark's picture takes over unseen.
    @Test func theLastFrameIsTheIconsFold() throws {
        for icon in AppIconChoice.allCases {
            let painter = try SplashFilm.painter(SplashTheme.theme(for: icon), size: Self.size, scale: Self.scale, grained: false)
            let last = try SplashFilm.frame(painter, at: SplashFilm.fold(SplashFold.duration - 0.0005))
            let mark = try SplashFilm.frame(painter, at: -0.01)
            var far = 0, sum = 0
            for y in 0..<last.height { for x in 0..<last.width {
                let d = Self.apart(last.pixel(x, y), mark.pixel(x, y))
                sum += d
                if d > 24 { far += 1 }
            } }
            // Only edge pixels may differ, by their smoothing.
            #expect(far < 250, "\(icon): \(far) pixels far apart")
            #expect(Double(sum) / Double(last.width * last.height) < 0.25, "\(icon)")
        }
    }

    /// Where the still ring ends and the bending paper begins there is no line, at any moment before the
    /// corner hangs over it.
    @Test func thereIsNoSeamInThePaper() throws {
        for icon in AppIconChoice.allCases {
            let painter = try SplashFilm.painter(SplashTheme.theme(for: icon), size: Self.size, scale: Self.scale, grained: false)
            for step in 0...5 {
                let frame = try SplashFilm.frame(painter, at: SplashFilm.fold(SplashFold.duration * Double(step) / 13))
                for across in [CGFloat(-196), -150, 150, 196] {
                    var last = Self.pixel(180, across, in: frame)
                    for along in stride(from: CGFloat(181), through: 226, by: 1) {
                        let next = Self.pixel(along, across, in: frame)
                        #expect(Self.apart(next, last) <= 9, "\(icon) step \(step) at \(along): \(last) \(next)")
                        last = next
                    }
                }
            }
        }
    }

    #if os(macOS)
    /// One fold however it is drawn: the renderer's and Core Animation's are the same picture.
    @Test func bothPathsDrawTheSameFold() throws {
        let painter = try SplashFilm.painter(.dawn, size: Self.size, scale: Self.scale, grained: false)
        // As its animations play it: before they start, between their keyframes, and at the end.
        for step in [-1.0, 0, 1.4, 3, 4.5, 5.6, 6.1, 6.7, 7.3, 8.5, 10, 11.6, 12.99] {
            let t = SplashFold.duration * step / 13
            let a = try SplashFilm.frame(painter, at: SplashFilm.fold(max(t, 0)))
            let b = try StripFilm.frame(.dawn, size: Self.size, scale: Self.scale, at: SplashFold.progress(at: t), played: t)
            var sum = 0, far = 0, count = 0
            for along in stride(from: CGFloat(120), through: 296, by: 2) {
                for across in stride(from: CGFloat(-220), through: 220, by: 2) {
                    let d = Self.apart(Self.pixel(along, across, in: a), Self.pixel(along, across, in: b))
                    sum += d
                    if d > 40 { far += 1 }
                    count += 1
                }
            }
            #expect(Double(sum) / Double(count) < 4, "step \(step): \(Double(sum) / Double(count))")
            #expect(Double(far) / Double(count) < 0.02, "step \(step): \(far) of \(count)")
            // The corner's shadow on the ring beside it, where the paper is up (its red: the underside has all of its own).
            guard step == 7.3 else { continue }
            func shadow(_ frame: SplashFilm.Frame) -> Int {
                var least = 255
                for along in stride(from: CGFloat(150), through: 205, by: 2) {
                    for across in stride(from: CGFloat(150), through: 200, by: 2) where (222...290).contains(hypot(along, across)) {
                        least = min(least, Self.pixel(along, across, in: frame).x)
                    }
                }
                return least
            }
            #expect(shadow(a) < 246 && abs(shadow(a) - shadow(b)) < 14, "\(shadow(a)) \(shadow(b))")
        }
    }
    #endif
}

#if os(macOS)
/// Strips to look at: PLAIN_FOLD_FILM=<folder> (with TEST_RUNNER_ on a simulator).
@Suite @MainActor struct SplashFilmSheets {
    private nonisolated static let folder = ProcessInfo.processInfo.environment["PLAIN_FOLD_FILM"]

    @Test(.enabled(if: folder != nil)) func sheets() throws {
        let folder = URL(fileURLWithPath: Self.folder ?? "")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let env = ProcessInfo.processInfo.environment
        let icons = env["PLAIN_FOLD_ICONS"].map { $0.split(separator: ",").compactMap { AppIconChoice(rawValue: String($0)) } } ?? [.dawn]
        for icon in icons {
            let size = CGSize(width: 402, height: 874)
            let painter = try SplashFilm.painter(SplashTheme.theme(for: icon), size: size, scale: 3)
            let turn = (0..<12).map { SplashFilm.fold(SplashFold.duration * Double($0 + 1) / 13) }
            let dive = (0..<8).map { 0.02 + 0.055 * Double($0) }
            // The corner alone, each frame of a 120 Hz screen from where the underside first shows.
            let frames = (0..<24).map { SplashFilm.fold(SplashFold.duration - Double(23 - $0) / 120 - 0.0005) }
            for (name, times, side) in [("turn", turn, CGFloat(172)), ("turn-ca", turn, CGFloat(172)), ("frames", frames, CGFloat(90)),
                                        ("frames-ca", frames, CGFloat(90)), ("dive", dive, CGFloat(260)), ("dive-dark", dive, CGFloat(260))] {
                let k: CGFloat = 3, aside: CGFloat = name.hasPrefix("frames") ? 100 : 0
                let cell = Int(side * k), columns = aside > 0 ? 6 : 4, rows = (times.count + columns - 1) / columns
                let ctx = try #require(CGContext(data: nil, width: cell * columns, height: cell * rows, bitsPerComponent: 8, bytesPerRow: 0, space: SplashColor.space,
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                // The app behind the dive: a plain page.
                ctx.setFillColor(CGColor(gray: name.hasSuffix("dark") ? 0.11 : 0.93, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
                for (i, t) in times.enumerated() {
                    let frame = name.hasSuffix("ca")
                        ? try StripFilm.frame(SplashTheme.theme(for: icon), size: size, scale: 3, at: SplashFold.progress(at: t + SplashFold.added))
                        : try SplashFilm.frame(painter, at: t)
                    let image = try #require(frame.image())
                    let crop = CGRect(x: (CGFloat(image.width) - CGFloat(cell)) / 2 + aside, y: (CGFloat(image.height) - CGFloat(cell)) / 2 - aside, width: CGFloat(cell), height: CGFloat(cell))
                    let part = try #require(image.cropping(to: crop))
                    ctx.draw(part, in: CGRect(x: (i % columns) * cell, y: (rows - 1 - i / columns) * cell, width: cell, height: cell))
                }
                if let sheet = ctx.makeImage() { SplashFilm.write(sheet, to: folder.appending(path: "\(icon.rawValue)-\(name).png")) }
            }
        }
    }
}
#endif
#endif
