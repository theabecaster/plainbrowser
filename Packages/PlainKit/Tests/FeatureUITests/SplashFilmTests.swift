#if canImport(Metal)
import CoreGraphics
import Foundation
import ImageIO
import Metal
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
        return try SplashPainter(kit: kit, layout: layout, folds: true, grained: grained)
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

/// Strips to look at: PLAIN_FOLD_FILM=<folder> (with TEST_RUNNER_ on a simulator).
@Suite struct SplashFilmSheets {
    private static let folder = ProcessInfo.processInfo.environment["PLAIN_FOLD_FILM"]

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
            for (name, times, side) in [("turn", turn, CGFloat(172)), ("dive", dive, CGFloat(260))] {
                let k: CGFloat = 3
                let cell = Int(side * k), columns = 4, rows = (times.count + columns - 1) / columns
                let ctx = try #require(CGContext(data: nil, width: cell * columns, height: cell * rows, bitsPerComponent: 8, bytesPerRow: 0, space: SplashColor.space,
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                // The app behind the dive: a plain page.
                ctx.setFillColor(CGColor(gray: 0.93, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
                for (i, t) in times.enumerated() {
                    let image = try #require(try SplashFilm.frame(painter, at: t).image())
                    let crop = CGRect(x: (CGFloat(image.width) - CGFloat(cell)) / 2, y: (CGFloat(image.height) - CGFloat(cell)) / 2, width: CGFloat(cell), height: CGFloat(cell))
                    let part = try #require(image.cropping(to: crop))
                    ctx.draw(part, in: CGRect(x: (i % columns) * cell, y: (rows - 1 - i / columns) * cell, width: cell, height: cell))
                }
                if let sheet = ctx.makeImage() { SplashFilm.write(sheet, to: folder.appending(path: "\(icon.rawValue)-\(name).png")) }
            }
        }
    }
}
#endif
