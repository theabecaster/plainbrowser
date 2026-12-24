import BrowserCore
import CoreGraphics
import Foundation
import PerfSignposts
#if canImport(CoreImage)
import CoreImage

/// The Passport code as a QR image (docs/research/messages-share-profile.md §4, "Rendering"):
/// square ink modules on Brand paper, whole pixels per module, a quiet zone of exactly four
/// modules, no mark inside. Rendered off the main thread.
public nonisolated enum PassportQR {
    public struct Rendered: @unchecked Sendable {
        public let image: CGImage
        /// Modules along one side, read from the generator's output.
        public let modules: Int
        public let modulePixels: Int
        /// The image's side: `modulePixels × (modules + 2 × quiet zone)`.
        public var sidePixels: Int { modulePixels * (modules + 2 * FixedChoices.qrQuietZoneModules) }
    }

    /// Brand ink on Brand paper, in the light appearance always: some scanners fail on
    /// light-on-dark.
    static let ink: [CGFloat] = [0x0A / 255, 0x21 / 255, 0x33 / 255, 1]
    static let paper: [CGFloat] = [1, 0xF6 / 255, 0xE6 / 255, 1]

    /// The code's modules: true is ink. Row 0 is the top.
    public static func matrix(for string: String) -> [[Bool]]? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(string.utf8), forKey: "inputMessage")
        filter.setValue(FixedChoices.qrCorrectionLevel, forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let extent = output.extent.integral
        let width = Int(extent.width), height = Int(extent.height)
        guard width > 0, width == height else { return nil }
        var pixels = [UInt8](repeating: 255, count: width * height)
        let context = CIContext(options: [.workingColorSpace: NSNull(), .useSoftwareRenderer: true])
        context.render(
            output, toBitmap: &pixels, rowBytes: width, bounds: extent, format: .L8, colorSpace: CGColorSpace(name: CGColorSpace.linearGray)
        )
        let rows = (0..<height).map { y in (0..<width).map { x in pixels[y * width + x] < 128 } }
        // The generator adds a margin of its own; the code starts at its first ink module (a
        // finder pattern's corner) and is square.
        guard let top = rows.firstIndex(where: { $0.contains(true) }), let left = rows[top].firstIndex(of: true) else { return nil }
        let side = width - 2 * left
        guard side > 0, top == left, top + side <= height else { return nil }
        return rows[top..<(top + side)].map { Array($0[left..<(left + side)]) }
    }

    /// The image for a side of at most `sidePixels`: `floor(side / (modules + 8))` whole pixels
    /// per module. Nil when a module would be under one pixel.
    public static func render(_ string: String, sidePixels: Int) -> Rendered? {
        let interval = Signposts.signposter.beginInterval(Signposts.passportCodeRender)
        defer { Signposts.signposter.endInterval(Signposts.passportCodeRender, interval) }
        guard let matrix = matrix(for: string) else { return nil }
        let modules = matrix.count
        let quiet = FixedChoices.qrQuietZoneModules
        let modulePixels = sidePixels / (modules + 2 * quiet)
        guard modulePixels >= 1 else { return nil }
        let side = modulePixels * (modules + 2 * quiet)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.setShouldAntialias(false)
        context.interpolationQuality = .none
        context.setFillColor(CGColor(colorSpace: space, components: paper)!)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        context.setFillColor(CGColor(colorSpace: space, components: ink)!)
        for (row, line) in matrix.enumerated() {
            for (column, isInk) in line.enumerated() where isInk {
                // Core Graphics counts rows from the bottom.
                context.fill(CGRect(
                    x: (column + quiet) * modulePixels, y: side - (row + quiet + 1) * modulePixels,
                    width: modulePixels, height: modulePixels
                ))
            }
        }
        guard let image = context.makeImage() else { return nil }
        return Rendered(image: image, modules: modules, modulePixels: modulePixels)
    }
}
#endif
