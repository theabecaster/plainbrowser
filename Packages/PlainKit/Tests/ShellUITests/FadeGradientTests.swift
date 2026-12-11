import CoreGraphics
import Foundation
import Testing

/// Measurement (run 15, 2026-12-11): a host label's fade lies where it is asked at 3x and about
/// three quarters of a point early at 2x. The fade alone, as the label's canvas draws it (an
/// 8-bit premultiplied bitmap of the target's pixels, the target's flipped mapping, a linear
/// gradient from clear to black drawn destination-in over the line): where each column's opacity
/// says the ramp lies, against the asked start and end, at each screen scale. Pure CoreGraphics.
struct FadeGradientTests {
    @Test(arguments: [1, 2, 3] as [CGFloat])
    func aFadeGradientLiesWhereItIsAsked(scale: CGFloat) throws {
        let size = CGSize(width: 226, height: 20.333)
        let fadeWidth: CGFloat = 18
        var lines: [String] = []
        var worst = 0.0
        for start: CGFloat in [40, 80.184, 83.735, 128.367] {
            // The target's mapping: points to pixels, rows from the top (a layer's backing).
            let device = CGAffineTransform(a: scale, b: 0, c: 0, d: -scale, tx: 0, ty: size.height * scale)
            let box = CGRect(origin: .zero, size: size).applying(device).integral
            let width = Int(box.width), height = Int(box.height)
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            pixels.withUnsafeMutableBytes { buffer in
                guard let context = CGContext(
                    data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) else { return }
                context.translateBy(x: -box.minX, y: -box.minY)
                context.concatenate(device)
                context.setFillColor(CGColor(gray: 0, alpha: 1))
                context.fill(CGRect(origin: .zero, size: size))
                let colors = [CGColor(gray: 0, alpha: 0), CGColor(gray: 0, alpha: 1)] as CFArray
                guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) else { return }
                context.setBlendMode(.destinationIn)
                context.drawLinearGradient(gradient, start: CGPoint(x: start, y: 0), end: CGPoint(x: start + fadeWidth, y: 0),
                                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }
            // One row's opacity, column by column, against the ramp at each column's centre.
            let row = height / 2
            var most = 0.0, sum = 0.0, count = 0
            for px in 0..<width {
                let x = (CGFloat(px) + 0.5) / scale
                let asked = Double(min(max((x - start) / fadeWidth, 0), 1))
                guard asked > 0.05, asked < 0.95 else { continue }
                let got = Double(pixels[(row * width + px) * 4 + 3]) / 255
                most = max(most, abs(got - asked))
                sum += got - asked
                count += 1
            }
            let mean = count > 0 ? sum / Double(count) : 0
            // The ramp's offset in points: a mean opacity above the asked one is a ramp that starts early.
            lines.append(String(format: "%.0fx start %.3f: mean %+.4f (%+.3f pt), most %.4f over %d columns",
                                scale, start, mean, -mean * Double(fadeWidth), most, count))
            worst = max(worst, most)
        }
        let joined = lines.joined(separator: "\n")
        Attachment.record(joined, named: "fade-gradient-\(Int(scale))x.txt")
        #expect(worst <= 0.02, "\(joined)")
    }
}
