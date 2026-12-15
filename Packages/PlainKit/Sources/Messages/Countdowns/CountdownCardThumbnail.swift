import BrowserCore
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The countdown card's photo: a square thumbnail of a profile photo, no larger than the ring
/// draws it at 3x (`FixedChoices.messagesCountdownCardPhotoPixels`), so the widget decodes a few
/// kilobytes, never the photo itself. Made by the record writer, off the main thread.
public enum CountdownCardThumbnail {
    /// Writes the thumbnail of the image at `source` to `destination` (complete until first
    /// unlock, as the records); false when the source cannot be read or decoded.
    @discardableResult
    public static func write(from source: URL, to destination: URL) -> Bool {
        guard let data = make(from: source) else { return false }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            #if os(iOS)
            try data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: destination, options: [.atomic])
            #endif
            return true
        } catch {
            return false
        }
    }

    /// The thumbnail's JPEG bytes: the source's center square, scaled to fit the side.
    public static func make(from source: URL, side: Int = FixedChoices.messagesCountdownCardPhotoPixels) -> Data? {
        guard let image = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        // Decoded straight at about the size needed (twice the side keeps the crop sharp), never
        // the full photo.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: side * 2,
        ]
        guard let decoded = CGImageSourceCreateThumbnailAtIndex(image, 0, options as CFDictionary) else { return nil }
        let short = min(decoded.width, decoded.height)
        guard short > 0,
              let square = decoded.cropping(to: CGRect(x: (decoded.width - short) / 2, y: (decoded.height - short) / 2, width: short, height: short))
        else { return nil }
        let out = min(side, short)
        guard let context = CGContext(
            data: nil, width: out, height: out, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(square, in: CGRect(x: 0, y: 0, width: out, height: out))
        guard let scaled = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, scaled, [kCGImageDestinationLossyCompressionQuality: FixedChoices.messagesCountdownCardPhotoQuality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
