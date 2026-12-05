#if DEBUG
import BrowserCore
import CoreGraphics
import Foundation
import ImageIO
@testable import Messages
import Testing
import UniformTypeIdentifiers

/// The card builder's offline parts (docs/research/messages-proofs.md): no request leaves here.
@Suite struct CardBuilderTests {
    @Test func refusedHostsAreNeverFetched() async {
        let build = await CardBuilder().build(URL(string: "http://www.instagram.com/p/CUyGAcRJBLx/")!)
        // Recognized, so the card keeps the canonical https address, but the http page is refused.
        #expect(build.card.platform == .instagram)
        let local = await CardBuilder().build(URL(string: "https://192.168.0.10/p/x")!)
        #expect(local.failure == "refusedHost")
        #expect(local.card.isFallback)
        // Its text was never read: no text time, no picture, and nothing told as ready.
        #expect(local.textMs == nil && local.pictureMs == nil && local.card.imageAspect == nil)
    }

    @Test func imagesAreThumbnailedAndReencoded() throws {
        let data = try Self.png(width: 4000, height: 2000)
        let (jpeg, aspect) = try #require(CardBuilder.thumbnail(data))
        #expect(abs(aspect - 2) < 0.01)
        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        #expect(CGImageSourceGetType(source) as String? == UTType.jpeg.identifier)
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        // Decoded at the card's size, never the picture's own.
        #expect((properties[kCGImagePropertyPixelWidth] as? Int) == LinkFetchRules.cardPixels)
        #expect(CardBuilder.thumbnail(Data("not an image".utf8)) == nil)
    }

    private static func png(width: Int, height: Int) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let out = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return out as Data
    }
}
#endif
