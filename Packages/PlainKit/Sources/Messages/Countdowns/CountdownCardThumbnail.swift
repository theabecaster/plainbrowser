import BrowserCore
import Foundation
import ImageIO
import PlainShared
import UniformTypeIdentifiers

/// The countdown card's photo: a square thumbnail of a profile photo, no larger than the ring
/// draws it at 3x (`FixedChoices.messagesCountdownCardPhotoPixels`), so the widget decodes a few
/// kilobytes, never the photo itself. Made by the record writer, off the main thread.
public enum CountdownCardThumbnail {
    /// Writes the thumbnail of the image at `source` to `destination` (complete until first
    /// unlock, as the records); false when the source cannot be read or decoded.
    @discardableResult
    public static func write(from source: URL, to destination: URL) -> Bool {
        guard let bytes = try? Data(contentsOf: source) else { return false }
        return write(bytes, to: destination)
    }

    /// Writes the thumbnail of the image `bytes` to `destination`.
    @discardableResult
    public static func write(_ bytes: Data, to destination: URL) -> Bool {
        guard let data = make(from: bytes) else { return false }
        return (try? publish(data, to: destination)) != nil
    }

    /// Puts made thumbnail bytes at `destination` (`photos/<account>/<id>.jpg`): atomic through a
    /// temp file of our own, and neither it nor the thumbnails' folder in a backup.
    static func publish(_ data: Data, to destination: URL) throws {
        try CountdownCardFiles.writeAtomically(data, to: destination)
        CountdownCardFiles.excludeFromBackup(destination.deletingLastPathComponent().deletingLastPathComponent())
    }

    /// The thumbnail's JPEG bytes: the source's center square, scaled to fit the side.
    public static func make(from bytes: Data, side: Int = FixedChoices.messagesCountdownCardPhotoPixels) -> Data? {
        guard let image = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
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
