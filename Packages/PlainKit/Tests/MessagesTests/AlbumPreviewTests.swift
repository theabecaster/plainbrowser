import BrowserCore
import CoreGraphics
import Foundation
import ImageIO
@testable import Messages
import MessagesCore
import Testing
import UniformTypeIdentifiers

/// The largest album (`messagesMaxMediaItems`) of photos so detailed that their previews do not fit
/// one body together (protocol §9: 15,000 bytes).
@Suite(.serialized) struct AlbumPreviewTests {
    private let media = MediaTests()

    /// Every part of it another colour, so its preview is as large as a photo's gets.
    static func detailed(_ seed: UInt64, in folder: URL) -> URL {
        let w = 1280, h = 960, block = 20
        let context = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        var state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
        func next() -> Double {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return Double(state >> 40) / Double(1 << 24)
        }
        for y in stride(from: 0, to: h, by: block) {
            for x in stride(from: 0, to: w, by: block) {
                context.setFillColor(CGColor(red: next(), green: next(), blue: next(), alpha: 1))
                context.fill(CGRect(x: x, y: y, width: block, height: block))
            }
        }
        let url = folder.appending(path: "\(UUID().uuidString).jpg")
        let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return url
    }

    private func album(_ count: Int, text: String) async throws -> (previews: [Data?], text: String?) {
        let pair = try await Pair.make()
        let picks = MediaTests.Picks()
        try await media.introduce(pair)
        let photos = (0..<count).map { OutgoingAttachment(kind: .photo, file: Self.detailed(UInt64($0) + 1, in: picks.folder)) }
        let id = await media.send(photos, text: text, from: pair.ana, in: pair.conversation)
        try await eventually("sent or refused", seconds: 60) {
            await media.item(id, on: pair.ana, in: pair.conversation)?.delivery != .sending
        }
        #expect(await media.item(id, on: pair.ana, in: pair.conversation)?.delivery != .failed)
        try await eventually("Ben has every photo") {
            let items = MediaTests.media(await media.item(id, on: pair.ben, in: pair.conversation))
            return items.count == count && items.allSatisfy { $0.state == .ready }
        }
        let theirs = await media.item(id, on: pair.ben, in: pair.conversation)
        await pair.stop()
        return (MediaTests.media(theirs).map(\.thumb), theirs?.text)
    }

    @Test(.timeLimit(.minutes(3))) func theLargestAlbumOfDetailedPhotosGoes() async throws {
        let got = try await album(FixedChoices.messagesMaxMediaItems, text: "the trip")
        #expect(got.text == "the trip")
        // Smaller, and still one for each photo.
        #expect(got.previews.allSatisfy { $0 != nil }, "\(got.previews.map { $0?.count ?? 0 })")
    }

    /// The caption leaves the previews next to nothing.
    @Test(.timeLimit(.minutes(3))) func theLongestCaptionGoesWithTheLargestAlbum() async throws {
        let caption = String(repeating: "長", count: MessagesRules.maxTextScalars)
        let got = try await album(FixedChoices.messagesMaxMediaItems, text: caption)
        #expect(got.text == caption)
    }

    /// Refused by an older build, or given a longer caption while it waited: Retry sends it.
    @Test func aBodyStoredTooLargeIsSealedSmaller() throws {
        let picks = MediaTests.Picks()
        let preview = try #require(try MediaPreparer.preparePhoto(Self.detailed(1, in: picks.folder), into: picks.folder).thumb)
        let ref: [String: Any] = [
            "id": ID16.random().uuidString, "key": Base64URL.encode(Crypto.random32()), "sha256": Base64URL.encode(Crypto.random32()),
            "size": 900_000, "type": "image/jpeg", "expires_at": 1_800_000_000_000, "w": 2048, "h": 1536, "thumb": preview.base64EncodedString(),
        ]
        func content(_ count: Int) -> OutboxContent {
            OutboxContent(
                body: BodyEncoder.json(["t": "media", "items": Array(repeating: ref, count: count), "text": "the trip"]),
                envelopeClass: EnvelopeClass.message.rawValue, audience: .everyone
            )
        }
        let hash = Bytes32(Crypto.random32())!
        let large = content(10)
        #expect(large.body.count > MessagesRules.maxBodyBytes)
        let sealed = MessagesEngine.sealedContent(large, kind: .message, at: hash)
        #expect(sealed.body.count <= MessagesRules.maxBodyBytes)
        guard case .media(let items, let text) = try Body.parse(sealed.body) else {
            Issue.record("not an album")
            return
        }
        #expect(items.count == 10 && text == "the trip" && items.allSatisfy { $0.thumb != nil })
        #expect(MessagesEngine.sealedContent(content(4), kind: .message, at: hash) == content(4))
    }

    @Test(.timeLimit(.minutes(3))) func aFewPhotosKeepTheirPreviews() async throws {
        let picks = MediaTests.Picks()
        let made = try (0..<4).map { try MediaPreparer.preparePhoto(Self.detailed(UInt64($0) + 1, in: picks.folder), into: picks.folder).thumb }
        print("detailed previews, bytes:", made.map { $0?.count ?? 0 })
        let got = try await album(4, text: "")
        #expect(got.previews == made)
    }
}
