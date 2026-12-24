import CoreGraphics
import Foundation
import Testing
@testable import DesignSystem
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

    @Test(arguments: [StartReliefArt.Look.day, .night, .pine])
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

    /// The pictures live in a file without a name: the same bytes, and nothing left in the folder. Where
    /// it cannot be made they stay in memory.
    @Test func thePicturesWaitOutsideMemoryByteForByte() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "relief-\(UUID().uuidString)").path()
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let bytes = (0 ..< 100_003).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) }
        do {
            let provider = try #require(StartReliefArt.onDisk(bytes, in: folder))
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder).isEmpty)
            #expect([UInt8](try #require(provider.data) as Data) == bytes)
        }
        let gone = folder + "/gone"
        #expect(StartReliefArt.onDisk(bytes, in: gone) == nil)
        let small = [UInt8](repeating: 7, count: 4 * 4 * 4)
        for place in [folder, gone] {
            let made = try #require(StartReliefArt.image(small, 4, 4, in: place))
            #expect(made.isOnDisk == (place == folder))
            #expect([UInt8](try #require(made.image.dataProvider?.data) as Data) == small)
        }
    }

    /// Colors never exceed their opacity: Core Animation takes them as premultiplied.
    @Test func thePicturesArePremultiplied() throws {
        for look in [StartReliefArt.Look.day, .night, .pine] {
            let made = try square(look)
            for image in [made.shade, made.sheen] {
                let data = image.dataProvider!.data! as Data
                let bad = stride(from: 0, to: data.count, by: 4).count { data[$0 + 3] < max(data[$0], data[$0 + 1], data[$0 + 2]) }
                #expect(bad == 0)
            }
        }
    }

    /// Private's paper is dark: its relief must read as deep as on the cream paper (owner,
    /// 2026-12-23). How far the lit and the shaded edge stand off the paper beside them, as seen
    /// (CIE L*), with the picture laid over the paper.
    @Test func theReliefReadsAsDeepOnPineAsOnCream() throws {
        func light(_ rgb: SIMD3<Float>) -> Float {
            func linear(_ c: Float) -> Float { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
            let y = 0.2126 * linear(rgb.x) + 0.7152 * linear(rgb.y) + 0.0722 * linear(rgb.z)
            return y > 0.008856 ? 116 * cbrt(y) - 16 : 903.3 * y
        }
        /// The step from the darkest wall to the lightest, averaged along each wall.
        func depth(_ look: StartReliefArt.Look) throws -> Float {
            let made = try square(look)
            func seen(_ x: CGFloat, _ y: CGFloat) -> Float {
                var color = look.paper
                for image in [made.shade, made.sheen] {
                    let p = pixel(image, x, y).map { Float($0) / 255 }
                    // Premultiplied, in the order of the picture's bytes: blue first.
                    color = SIMD3(p[2], p[1], p[0]) + color * (1 - p[3])
                }
                return light(color)
            }
            let m = StartReliefArt.margin * 3
            /// The strongest place across a wall, averaged along it.
            func wall(_ rows: ClosedRange<Int>, _ strongest: ([Float]) -> Float) -> Float {
                let xs = stride(from: m + 60, through: m + 120, by: 3)
                let across = rows.map { row in xs.map { seen($0, CGFloat(row)) }.reduce(0, +) / Float(Array(xs).count) }
                return strongest(across)
            }
            let top = wall(Int(m) - 8 ... Int(m) + 8) { $0.max()! }, bottom = wall(Int(m) + 112 ... Int(m) + 128) { $0.min()! }
            print("relief depth \(look.sheet): lit \(top), shaded \(bottom), paper \(light(look.paper))")
            return top - bottom
        }
        let cream = try depth(.day), night = try depth(.night), pine = try depth(.pine)
        #expect(pine >= cream, "Pine \(pine), cream \(cream), night \(night)")
    }
}
