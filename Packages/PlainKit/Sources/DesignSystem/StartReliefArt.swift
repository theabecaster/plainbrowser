import Accelerate
import CoreGraphics
import Foundation

/// Makes the pictures of the start screen's relief: what the one light (`PaperLight`) does to paper
/// pressed up from below by a shape. Made once per look and size, off the main thread; in the motion
/// only their opacity changes. No UIKit, so tests render it on macOS.
package nonisolated enum StartReliefArt {
    /// Room around a shape for its soft foot, in points.
    package static let margin: CGFloat = 12

    /// What a shape presses into the paper, drawn in order, in points of the part's own box. Levels:
    /// 1 is the ring's height.
    package enum Stamp: @unchecked Sendable {
        case fill(CGPath, level: CGFloat)
        case stroke(CGPath, width: CGFloat, level: CGFloat)
        /// A round hill: the sun.
        case dome(center: CGPoint, radius: CGFloat, foot: CGFloat, rise: CGFloat)
        /// A picture's opacity, over the whole box: a symbol.
        case ink(CGImage)
    }

    /// How a shape's edge falls to the paper, in points and in heights.
    package struct Wall: Sendable {
        package var fine: CGFloat, soft: CGFloat, wide: CGFloat
        package var gain: Float, foot: Float, height: Float

        package static let mark = Wall(fine: 0.5, soft: 4.0 / 3, wide: 3, gain: 1, foot: 1, height: 1)
        package static let button = Wall(fine: 1.7 / 3, soft: 5.0 / 3, wide: 3, gain: 1, foot: 1, height: 1.15)
        /// Thin lines lose height to the softening; they get it back, up to flat tops.
        package static let symbols = Wall(fine: 0.4, soft: 0.8, wide: 2, gain: 1.25, foot: 1.06, height: 0.85)
    }

    /// One part: its box in points, where the box lies on the sheet (for the grain), and its shape.
    package struct Part: Sendable {
        package var frame: CGRect
        package var stamps: [Stamp]
        package var wall: Wall

        package init(frame: CGRect, stamps: [Stamp], wall: Wall) {
            self.frame = frame
            self.stamps = stamps
            self.wall = wall
        }

        /// What the pictures cover: the box and its margin, on whole pixels.
        package func pictureFrame(scale: CGFloat) -> CGRect {
            let r = frame.insetBy(dx: -StartReliefArt.margin, dy: -StartReliefArt.margin)
            let x = (r.minX * scale).rounded(.down), y = (r.minY * scale).rounded(.down)
            return CGRect(
                x: x / scale, y: y / scale,
                width: ((r.maxX * scale).rounded(.up) - x) / scale, height: ((r.maxY * scale).rounded(.up) - y) / scale
            )
        }
    }

    /// One paper under the light.
    package struct Look: Sendable, Hashable {
        package var sheet: PaperTexture.Sheet
        /// The paper's color, 0 to 1.
        package var paper: SIMD3<Float>
        /// How fast each channel falls in shade, and in the foot of a wall. On warm paper the shade
        /// is warm: blue falls first, as in the paper's own fibres.
        package var shade: SIMD3<Float>, foot: SIMD3<Float>
        /// The lit edge's color and strength. Night paper needs a sheen to show one at all.
        package var sheen: SIMD3<Float>, sheenGain: Float
        /// How much the paper's fibres catch the light where it is stretched over the shape.
        package var fibre: Float
        /// How much of the lit edge goes as the color comes in.
        package var sheenLeaves: Double

        package static let day = Look(
            sheet: .day, paper: [1, 246 / 255, 230 / 255], shade: [0.80, 0.92, 1.05], foot: [0.75, 0.88, 1],
            sheen: [1, 1, 1], sheenGain: 6.2, fibre: 0.24, sheenLeaves: 0.9
        )
        package static let night = Look(
            sheet: .night, paper: [10 / 255, 33 / 255, 51 / 255], shade: [1.35, 1.35, 1.35], foot: [1.3, 1.3, 1.3],
            sheen: [0.674, 0.848, 1], sheenGain: 2.85, fibre: 0.13, sheenLeaves: 0.75
        )
        /// Private: the lit edge in Pine's own ink.
        package static let pine = Look(
            sheet: .pine, paper: [23 / 255, 54 / 255, 46 / 255], shade: [1.35, 1.35, 1.35], foot: [1.3, 1.3, 1.3],
            sheen: [0.65, 0.90, 0.81], sheenGain: 3.25, fibre: 0.13, sheenLeaves: 0.75
        )
    }

    /// A part's two pictures. The shade darkens what is under it; the lit edge is its own picture
    /// because it has to leave as the color comes: a sheen that suits bare paper is too much on blue.
    package struct Pictures: @unchecked Sendable {
        package var frame: CGRect
        package var shade: CGImage
        package var sheen: CGImage
        /// Their bytes lie in files (`onDisk`), outside Plain's memory.
        package var areOnDisk: Bool

        package init(frame: CGRect, shade: CGImage, sheen: CGImage, areOnDisk: Bool = false) {
            self.frame = frame
            self.shade = shade
            self.sheen = sheen
            self.areOnDisk = areOnDisk
        }

        package var bytes: Int { shade.bytesPerRow * shade.height + sheen.bytesPerRow * sheen.height }
    }

    /// The walls' height, in points: small, a printer's press and not a button.
    private static let depth: Float = 6.4 / 3
    /// Levels are drawn below 1, where the context would clip them.
    private static let headroom: CGFloat = 2

    /// The pictures of `part` at the relief's highest (`StartReliefMotion.peak`). Nil when the task
    /// was cancelled or memory is short.
    package static func pictures(_ part: Part, look: Look, scale: CGFloat) -> Pictures? {
        var shade: [UInt8] = [], sheen: [UInt8] = []
        guard let size = light(on: part, sheet: look.sheet, fibre: look.fibre, scale: scale, begin: { count in
            shade = [UInt8](repeating: 0, count: count * 4)
            sheen = shade
        }, pixel: { i, under, over, foot in
            let kept = ((1 - under * look.shade) * (1 - foot * look.foot)).clamped(lowerBound: .zero, upperBound: .one)
            // One opacity for three channels: what a channel keeps beyond the darkest one
            // is added back in the paper's own color.
            let alpha = 1 - kept.min()
            write(&shade, i, color: (kept - (1 - alpha)) * look.paper, alpha: alpha)
            let bright = min(over * look.sheenGain, 1)
            write(&sheen, i, color: look.sheen * bright, alpha: bright)
        }), let dark = image(shade, size.width, size.height), let lit = image(sheen, size.width, size.height) else { return nil }
        return Pictures(frame: size.frame, shade: dark.image, sheen: lit.image, areOnDisk: dark.isOnDisk && lit.isOnDisk)
    }

    /// What the light does to `part`, pixel by pixel: how far it turns away from the light, how far
    /// toward it, and how deep it lies in the foot of a wall. Flat paper is left out.
    package static func light(
        on part: Part, sheet: PaperTexture.Sheet, fibre: Float, scale: CGFloat, begin: (_ count: Int) -> Void,
        pixel: (_ index: Int, _ under: Float, _ over: Float, _ foot: Float) -> Void
    ) -> (frame: CGRect, width: Int, height: Int)? {
        let frame = part.pictureFrame(scale: scale)
        let width = Int((frame.width * scale).rounded()), height = Int((frame.height * scale).rounded())
        guard width > 2, height > 2, var field = levels(part, in: frame, width: width, height: height, scale: scale),
              !Task.isCancelled else { return nil }
        let wall = part.wall
        let fine = blurred(field, width, height, sigma: wall.fine * scale)
        let soft = blurred(field, width, height, sigma: wall.soft * scale)
        let far = blurred(field, width, height, sigma: wall.soft * 2.4 * scale)
        let around = blurred(field, width, height, sigma: wall.wide * scale)
        guard !Task.isCancelled else { return nil }
        for i in field.indices {
            let h = (0.5 * fine[i] + 0.32 * soft[i] + 0.18 * far[i]) * wall.gain
            field[i] = (wall.gain > 1 ? min(h, 1) : h) * wall.height
        }

        let grain = Grain(sheet)
        let left = Int((frame.minX * scale).rounded()), top = Int((frame.minY * scale).rounded())
        // Slopes are heights over a pixel, so the walls' height is in pixels too.
        let steep = depth * Float(scale) * Float(StartReliefMotion.peak) * 0.5
        let stretched = fibre * Float(StartReliefMotion.peak)
        begin(width * height)
        field.withUnsafeBufferPointer { h in
            around.withUnsafeBufferPointer { wide in
                for y in 1 ..< height - 1 {
                    for x in 1 ..< width - 1 {
                        let i = y * width + x
                        let near = wide[i] * wall.foot * wall.height
                        guard near > 0.002 || h[i] > 0.002 else { continue }
                        let fibre = grain.slope(left + x, top + y) * stretched * min(near * 1.6, 1)
                        let slope = SIMD2(h[i + 1] - h[i - 1], h[i + width] - h[i - width]) * steep + fibre
                        let n = SIMD3(-slope.x, -slope.y, 1)
                        let lit = PaperLight.lit(n / (n * n).sum().squareRoot())
                        let foot = min(max((near - h[i]) * Float(StartReliefMotion.peak), 0), 1) * 0.2
                        pixel(i, max(1 - lit, 0), max(lit - 1, 0), foot)
                    }
                }
            }
        }
        return (frame, width, height)
    }

    // MARK: Heights

    /// The shape's levels, one float a pixel, the top row first.
    private static func levels(_ part: Part, in frame: CGRect, width: Int, height: Int, scale: CGFloat) -> [Float]? {
        let gray = CGColorSpace(name: CGColorSpace.linearGray)!
        let info = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.none.rawValue
        var field = [Float](repeating: 0, count: width * height)
        let drawn = field.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(
                data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 32, bytesPerRow: width * 4, space: gray, bitmapInfo: info
            ) else { return false }
            // Points of the part's box, y down.
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: scale, y: -scale)
            context.translateBy(x: part.frame.minX - frame.minX, y: part.frame.minY - frame.minY)
            func color(_ level: CGFloat) -> CGColor { CGColor(colorSpace: gray, components: [level / headroom, 1])! }
            for stamp in part.stamps {
                switch stamp {
                case .fill(let path, let level):
                    context.addPath(path)
                    context.setFillColor(color(level))
                    context.fillPath()
                case .stroke(let path, let line, let level):
                    context.addPath(path)
                    context.setStrokeColor(color(level))
                    context.setLineWidth(line)
                    context.setLineCap(.round)
                    context.strokePath()
                case .dome(let center, let radius, let foot, let rise):
                    let stops = (0 ... 24).map { CGFloat($0) / 24 }
                    let colors = stops.map { color(foot + rise * (1 - $0 * $0).squareRoot()) }
                    guard let gradient = CGGradient(colorsSpace: gray, colors: colors as CFArray, locations: stops) else { return false }
                    context.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
                case .ink(let picture):
                    // The picture's opacity as a stencil: a flipped picture in a flipped context.
                    let box = CGRect(origin: .zero, size: part.frame.size)
                    context.saveGState()
                    context.translateBy(x: 0, y: box.height)
                    context.scaleBy(x: 1, y: -1)
                    context.beginTransparencyLayer(auxiliaryInfo: nil)
                    context.draw(picture, in: box)
                    context.setBlendMode(.sourceIn)
                    context.setFillColor(color(1))
                    context.fill(box)
                    context.endTransparencyLayer()
                    context.restoreGState()
                }
            }
            return true
        }
        guard drawn else { return nil }
        vDSP.multiply(Float(headroom), field, result: &field)
        return field
    }

    /// A Gaussian blur of `sigma` pixels; the edges carry on outward.
    private static func blurred(_ field: [Float], _ width: Int, _ height: Int, sigma: CGFloat) -> [Float] {
        let reach = max(1, Int((sigma * 3).rounded(.up)))
        var kernel = (-reach ... reach).map { Float(exp(-Double($0 * $0) / Double(2 * sigma * sigma))) }
        vDSP.divide(kernel, vDSP.sum(kernel), result: &kernel)
        var from = field, across = field, out = field
        let size = UInt32(kernel.count), flags = vImage_Flags(kvImageEdgeExtend)
        func buffer(_ p: UnsafeMutableBufferPointer<Float>) -> vImage_Buffer {
            vImage_Buffer(data: p.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width * 4)
        }
        from.withUnsafeMutableBufferPointer { a in
            across.withUnsafeMutableBufferPointer { b in
                out.withUnsafeMutableBufferPointer { c in
                    var source = buffer(a), middle = buffer(b), end = buffer(c)
                    vImageConvolve_PlanarF(&source, &middle, nil, 0, 0, kernel, 1, size, 0, flags)
                    vImageConvolve_PlanarF(&middle, &end, nil, 0, 0, kernel, size, 1, 0, flags)
                }
            }
        }
        return out
    }

    /// The paper's own grain as heights: the tile the sheet is drawn with, so a fibre that is lit is
    /// one that is seen.
    private struct Grain {
        private let heights: [Float]
        private static var side: Int { PaperTexture.side }

        init(_ sheet: PaperTexture.Sheet) {
            let pixels = PaperTexture.pixels(sheet)
            var values = (0 ..< Self.side * Self.side).map { Float(Int(pixels[$0 * 4]) + Int(pixels[$0 * 4 + 1]) + Int(pixels[$0 * 4 + 2])) / 3 }
            let mean = vDSP.mean(values)
            vDSP.add(-mean, values, result: &values)
            let deviation = max(vDSP.rootMeanSquare(values), 1e-6)
            // An eighth of a height for one standard deviation.
            vDSP.multiply(0.125 / deviation, values, result: &values)
            heights = values
        }

        func slope(_ x: Int, _ y: Int) -> SIMD2<Float> {
            SIMD2(at(x + 1, y) - at(x - 1, y), at(x, y + 1) - at(x, y - 1))
        }

        private func at(_ x: Int, _ y: Int) -> Float { heights[(y & (Self.side - 1)) * Self.side + (x & (Self.side - 1))] }
    }

    // MARK: Pixels

    package static func write(_ bytes: UnsafeMutableBufferPointer<UInt8>, _ index: Int, color: SIMD3<Float>, alpha: Float) {
        let c = (color * 255 + 0.5).clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 255))
        bytes[index * 4] = UInt8(c.z)
        bytes[index * 4 + 1] = UInt8(c.y)
        bytes[index * 4 + 2] = UInt8(c.x)
        bytes[index * 4 + 3] = UInt8(min(max(alpha * 255 + 0.5, 0), 255))
    }

    private static func write(_ bytes: inout [UInt8], _ index: Int, color: SIMD3<Float>, alpha: Float) {
        bytes.withUnsafeMutableBufferPointer { write($0, index, color: color, alpha: alpha) }
    }

    package static func image(_ bytes: [UInt8], _ width: Int, _ height: Int, in folder: String = NSTemporaryDirectory()) -> (image: CGImage, isOnDisk: Bool)? {
        let file = onDisk(bytes, in: folder)
        guard let provider = file ?? CGDataProvider(data: Data(bytes) as CFData), let image = CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            // BGRA, premultiplied: what Core Animation takes without a copy.
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ) else { return nil }
        return (image, file != nil)
    }

    /// The same bytes in a nameless file, read through memory: iOS may let these pages go and read
    /// them back, so the pictures of both papers wait for their tab without counting as Plain's
    /// memory (5 MB at 3x). The file loses its name before anything is written, so none is left behind
    /// however Plain ends. Nil where it cannot be written (a full disk): then they stay in memory.
    package static func onDisk(_ bytes: [UInt8], in folder: String = NSTemporaryDirectory()) -> CGDataProvider? {
        guard !bytes.isEmpty else { return nil }
        var name = Array((folder + "/relief.XXXXXX").utf8CString)
        let file = mkstemp(&name)
        guard file >= 0 else { return nil }
        defer { close(file) }
        guard unlink(name) == 0 else { return nil }
        #if os(iOS)
        // Class C, until the first unlock after a restart: a page read back while the phone is locked
        // must never fail, that would end Plain. Set here, not left to the app's default, and read back.
        let untilFirstUnlock: Int32 = 3
        guard onSimulator || (fcntl(file, F_SETPROTECTIONCLASS, untilFirstUnlock) == 0 && fcntl(file, F_GETPROTECTIONCLASS) == untilFirstUnlock)
        else { return nil }
        #endif
        let count = bytes.count
        let whole = bytes.withUnsafeBytes { all in
            var at = 0
            while at < count {
                let wrote = Darwin.write(file, all.baseAddress! + at, count - at)
                if wrote < 0, errno == EINTR { continue }
                guard wrote > 0 else { return false }
                at += wrote
            }
            return true
        }
        // Every byte is written, zeros too, and on the disk before anything reads it back: a full disk is
        // found here, never at a later read.
        guard whole, fsync(file) == 0, let start = mmap(nil, count, PROT_READ, MAP_PRIVATE, file, 0), start != MAP_FAILED else { return nil }
        guard let provider = CGDataProvider(dataInfo: nil, data: start, size: count, releaseData: { _, start, size in
            munmap(UnsafeMutableRawPointer(mutating: start), size)
        }) else {
            munmap(start, count)
            return nil
        }
        return provider
    }

    #if targetEnvironment(simulator)
    private static let onSimulator = true
    #else
    private static let onSimulator = false
    #endif
}
