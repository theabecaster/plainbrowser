#if canImport(UIKit)
import CoreGraphics
@testable import FeatureUI
import Testing

/// Move and Scale (profile photo): as iOS crops a contact's photo, the photo always covers the
/// circle, at the smallest zoom and wherever it is dragged, and Choose keeps a square inside the
/// photo. Never a crop with empty space in it.
@MainActor
@Suite struct PhotoCropTests {
    private static func image(_ width: Int, _ height: Int) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        return context.makeImage()!
    }

    @Test func theSmallestZoomCoversTheCircle() {
        for (w, h) in [(960, 640), (640, 960), (500, 500), (4032, 3024), (300, 2000)] {
            let image = Self.image(w, h)
            for diameter in [CGFloat(300), 370, 400] {
                let size = PhotoCropView.shownSize(image, diameter: diameter, scale: PhotoCropView.clamp(0.2))
                #expect(min(size.width, size.height) >= diameter - 0.001, "\(w)x\(h) at \(diameter)")
            }
        }
    }

    @Test func noDragUncoversTheCircleAndTheCropStaysInThePhoto() {
        let image = Self.image(960, 640)
        let diameter: CGFloat = 370
        for scale in [CGFloat(1), 1.7, 3] {
            let size = PhotoCropView.shownSize(image, diameter: diameter, scale: PhotoCropView.clamp(scale))
            for drag in [CGSize(width: 5000, height: 5000), CGSize(width: -5000, height: -5000), CGSize(width: 40, height: -900)] {
                let offset = PhotoCropView.clamp(drag, size: size, diameter: diameter)
                // The image's edges stay outside the circle's square on every side.
                #expect(abs(offset.width) <= (size.width - diameter) / 2 + 0.001)
                #expect(abs(offset.height) <= (size.height - diameter) / 2 + 0.001)
                let crop = PhotoCropView.crop(image, size: size, offset: offset, diameter: diameter)
                #expect(crop.minX >= -0.5 && crop.minY >= -0.5)
                #expect(crop.maxX <= CGFloat(image.width) + 0.5 && crop.maxY <= CGFloat(image.height) + 0.5)
                #expect(abs(crop.width - crop.height) < 0.5, "a square")
            }
        }
    }
}
#endif
