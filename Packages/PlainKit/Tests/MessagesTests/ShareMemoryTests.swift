#if DEBUG
import BrowserCore
import CoreGraphics
import Foundation
import ImageIO
@testable import Messages
@testable import MessagesCore
import Testing
import UniformTypeIdentifiers

/// The Share extension's memory while it builds, uploads and seals a card with a large picture.
/// iOS ends a Share extension near 120 MB; Plain's budget is 60 MB peak
/// (docs/research/messages-placement.md §4). The extension never decodes a picture whole: ImageIO
/// thumbnails JPEG, PNG, HEIC and the like as it reads them, and a GIF or WebP, which it decodes
/// whole, is refused past `LinkFetchRules.shareExtensionWholeDecodePixels`. Peaks are sampled
/// every half millisecond on a thread of their own and printed, so a run reports them. The
/// footprint is the whole process's, so the peak tests run only alone and on request:
/// `PLAIN_SHARE_MEMORY=1 swift test --filter ShareMemoryTests`.
@Suite(.serialized) struct ShareMemoryTests {
    static let measuring = ProcessInfo.processInfo.environment["PLAIN_SHARE_MEMORY"] == "1"

    /// What the extension adds to its footprint at the worst moment of `body`, in MB.
    static func peak(_ body: () async throws -> Void) async rethrows -> Double {
        let sampler = PeakSampler()
        let base = sampler.start()
        try await body()
        return Double(sampler.stop() - base) / 1_048_576
    }

    /// A noisy picture (so it compresses as a photo does, not as a flat fill).
    static func picture(width: Int, height: Int, type: UTType, quality: Double = 0.7) throws -> Data {
        try autoreleasepool {
            let context = try #require(CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ))
            let gradient = try #require(CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: [CGColor(red: 0.9, green: 0.3, blue: 0.1, alpha: 1), CGColor(red: 0.1, green: 0.3, blue: 0.9, alpha: 1)] as CFArray,
                locations: [0, 1]
            ))
            context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
            for i in 0..<4000 {
                context.setFillColor(CGColor(red: Double(i % 7) / 7, green: 0.5, blue: Double(i % 3) / 3, alpha: 1))
                context.fill(CGRect(x: (i * 7919) % width, y: (i * 104_729) % height, width: 37, height: 23))
            }
            let image = try #require(context.makeImage())
            let out = NSMutableData()
            let destination = try #require(CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            #expect(CGImageDestinationFinalize(destination))
            return out as Data
        }
    }

    /// A GIF or WebP past the extension's cap is refused from its header alone; at the cap it
    /// decodes, and the app's larger cap still takes the bigger one. A streamed format of any
    /// size is thumbnailed.
    @Test func aWholeDecodedPictureIsCappedInTheExtension() throws {
        let side = 2100 // 4.4 MP: past 2048 x 2048
        let gif = try Self.picture(width: side, height: side, type: .gif)
        #expect(CardBuilder.thumbnail(gif, wholeDecodePixels: CardBuilder.shareExtensionWholeDecodePixels) == nil)
        #expect(CardBuilder.thumbnail(gif) != nil, "the app's cap takes it")
        let small = try Self.picture(width: 2048, height: 1024, type: .gif)
        #expect(CardBuilder.thumbnail(small, wholeDecodePixels: CardBuilder.shareExtensionWholeDecodePixels) != nil)
        let png = try Self.picture(width: side, height: side, type: .png)
        #expect(CardBuilder.thumbnail(png, wholeDecodePixels: CardBuilder.shareExtensionWholeDecodePixels) != nil)
    }

    /// The decode alone, per format, at the sizes a page's picture or a shared photo comes in.
    @Test(.enabled(if: measuring)) func theExtensionsPictureDecodesStayLight() async throws {
        let cap = CardBuilder.shareExtensionWholeDecodePixels
        let cases: [(String, Data)] = [
            ("jpeg 8000x6000", try Self.picture(width: 8000, height: 6000, type: .jpeg)),
            ("png 4000x3000", try Self.picture(width: 4000, height: 3000, type: .png)),
            ("heic 8000x6000", try Self.picture(width: 8000, height: 6000, type: .heic)),
            ("gif 2048x2048 (the cap)", try Self.picture(width: 2048, height: 2048, type: .gif)),
            ("gif 7000x7000 (refused)", try Self.picture(width: 7000, height: 7000, type: .gif)),
        ]
        for (name, data) in cases {
            try await Task.sleep(for: .milliseconds(100))
            let grown = await Self.peak { _ = autoreleasepool { CardBuilder.thumbnail(data, wholeDecodePixels: cap) } }
            print("share memory: decode \(name), \(data.count / 1024) KB: peak +\(String(format: "%.1f", grown)) MB")
            #expect(grown < 60, "\(name)")
        }
    }

    /// The whole send of a card with a large picture: the card built from it (thumbnailed to
    /// 1080 px), the picture sealed and uploaded, the bundle sealed and posted.
    @Test(.enabled(if: measuring)) func aCardWithALargePictureSendsLight() async throws {
        let w = try await ShareSendTests.world(activate: false)
        let photo = try Self.picture(width: 8000, height: 6000, type: .jpeg)
        try await Task.sleep(for: .milliseconds(100))
        var result: ShareResult?
        let grown = try await Self.peak {
            var content = HandoffRecord.Content(url: ShareSendTests.post, title: "Reel", text: "look", picture: photo)
            let built = try #require(await MessagesService.shareCard(content, builder: nil))
            content.card = built.card
            content.picture = built.image
            result = await w.share.send(content, to: [w.ben])
        }
        print("share memory: build, upload and seal a card from an 8000x6000 JPEG (\(photo.count / 1024) KB): peak +\(String(format: "%.1f", grown)) MB")
        #expect(result?.sent == [w.ben], "\(result?.failed.map(\.reason) ?? [])")
        #expect(await w.pair.server.reservedKinds == ["card_image"])
        #expect(grown < 60)
        await w.stop()
    }
}

/// The process's footprint (what jetsam counts), sampled on a thread of its own.
final class PeakSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var highest: Int64 = 0
    private var thread: Thread?

    static func footprint() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int64(info.phys_footprint) : 0
    }

    /// Starts sampling; returns the footprint now.
    func start() -> Int64 {
        let base = Self.footprint()
        lock.withLock {
            highest = base
            running = true
        }
        let thread = Thread { [self] in
            while lock.withLock({ running }) {
                let now = Self.footprint()
                lock.withLock { highest = max(highest, now) }
                usleep(500)
            }
        }
        self.thread = thread
        thread.start()
        return base
    }

    /// Stops; returns the highest footprint seen.
    func stop() -> Int64 {
        let now = Self.footprint()
        return lock.withLock {
            running = false
            highest = max(highest, now)
            return highest
        }
    }
}
#endif
