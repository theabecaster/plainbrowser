import CoreGraphics
import Foundation
import Testing
@testable import TabGalleryUI

/// The relief's pictures: the light from the top left on a pressed-up shape, clear everywhere else.
@Suite struct StartReliefArtTests {
    private func pixel(_ image: CGImage, _ x: CGFloat, _ y: CGFloat) -> [Int] {
        let data = image.dataProvider!.data! as Data
        let i = Int(y) * image.bytesPerRow + Int(x) * 4
        return (0..<4).map { Int(data[i + $0]) }
    }

    private func square(_ look: StartReliefArt.Look) throws -> StartReliefArt.Pictures {
        let part = StartReliefArt.Part(
            frame: CGRect(x: 20, y: 30, width: 60, height: 40),
            stamps: [.fill(CGPath(rect: CGRect(x: 0, y: 0, width: 60, height: 40), transform: nil), level: 1)], wall: .button
        )
        return try #require(StartReliefArt.pictures(part, look: look, scale: 3))
    }

    @Test(arguments: [StartReliefArt.Look.day, .night])
    func theLitEdgeIsTopLeftAndTheShadeBottomRight(_ look: StartReliefArt.Look) throws {
        let made = try square(look)
        #expect(made.frame == CGRect(x: 8, y: 18, width: 84, height: 64))
        let m = StartReliefArt.margin * 3, mid = CGPoint(x: m + 90, y: m + 60)
        // The middle of each wall, over a few pixels: the grain is in every one.
        func sum(_ image: CGImage, _ points: [CGPoint]) -> Int { points.reduce(0) { $0 + pixel(image, $1.x, $1.y)[3] } }
        let along = stride(from: CGFloat(-20), through: 20, by: 2)
        let top = along.map { CGPoint(x: mid.x + $0, y: m) }, bottom = along.map { CGPoint(x: mid.x + $0, y: m + 120) }
        let left = along.map { CGPoint(x: m, y: mid.y + $0) }, right = along.map { CGPoint(x: m + 180, y: mid.y + $0) }
        #expect(sum(made.sheen, top) > 4 * sum(made.sheen, bottom))
        #expect(sum(made.sheen, left) > 4 * sum(made.sheen, right))
        #expect(sum(made.shade, bottom) > 2 * sum(made.shade, top))
        #expect(sum(made.shade, right) > 2 * sum(made.shade, left))
    }

    @Test func paperAwayFromTheShapeIsUntouched() throws {
        let made = try square(.day)
        for image in [made.shade, made.sheen] {
            for (x, y) in [(0, 0), (image.width - 1, 0), (0, image.height - 1), (image.width - 1, image.height - 1), (2, image.height / 2)] {
                #expect(pixel(image, CGFloat(x), CGFloat(y))[3] <= 1)
            }
        }
    }

    /// Colors never exceed their opacity: Core Animation takes them as premultiplied.
    @Test func thePicturesArePremultiplied() throws {
        for look in [StartReliefArt.Look.day, .night] {
            let made = try square(look)
            for image in [made.shade, made.sheen] {
                let data = image.dataProvider!.data! as Data
                let bad = stride(from: 0, to: data.count, by: 4).count { data[$0 + 3] < max(data[$0], data[$0 + 1], data[$0 + 2]) }
                #expect(bad == 0)
            }
        }
    }
}
