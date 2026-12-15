import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// Photos, videos and files between two real accounts on a real server with a real bucket: the
/// dev server (`PLAIN_MESSAGES_TEST_URL`, `PLAIN_DEV_AUTH_SECRET`). The local server's in-memory
/// bucket hands out `memory://` URLs no phone can reach, so these are skipped against it
/// (`PLAIN_MESSAGES_TEST_BUCKET=1` marks a server whose bucket is real). Every attachment is
/// compared byte for byte: what the sender kept after preparing is what the receiver opened.
@Suite(.serialized)
struct LiveMediaTests {
    static let url = ProcessInfo.processInfo.environment["PLAIN_MESSAGES_TEST_URL"].flatMap(URL.init(string:))
    static let secret = ProcessInfo.processInfo.environment["PLAIN_DEV_AUTH_SECRET"]
    static let enabled = url != nil && secret != nil && ProcessInfo.processInfo.environment["PLAIN_MESSAGES_TEST_BUCKET"] == "1"

    typealias Picks = MediaTests.Picks

    func item(_ id: String, on device: TestDevice, in conversation: String) async -> MessageItem? {
        await device.engine.messages(conversationID: conversation, limit: 200).items.first { $0.id == id }
    }

    func send(_ attachments: [OutgoingAttachment], text: String = "", from device: TestDevice, in conversation: String) async -> String {
        let id = Identifiers.makeClientID(nowMs: await device.engine.nowMs).uuidString
        let ok = await device.engine.send(OutgoingMessage(text: text, attachments: attachments), id: id, sentAt: Date(), conversationID: conversation)
        #expect(ok)
        return id
    }

    /// The sender's prepared files and the receiver's opened ones, in order, once all are ready.
    func readyPair(_ id: String, _ count: Int, ana: TestDevice, ben: TestDevice, in conversation: String, seconds: Double = 90)
        async throws -> [(sent: Data, got: Data, attachment: MessageAttachment)]
    {
        try await eventually("Ben has \(count) ready", seconds: seconds) {
            let items = MediaTests.media(await self.item(id, on: ben, in: conversation))
            return items.count == count && items.allSatisfy { $0.state == .ready }
        }
        try await eventually("Ana's upload is done", seconds: seconds) {
            MediaTests.media(await self.item(id, on: ana, in: conversation)).allSatisfy { $0.state == .ready }
        }
        let mine = MediaTests.media(await item(id, on: ana, in: conversation)), theirs = MediaTests.media(await item(id, on: ben, in: conversation))
        return try zip(mine, theirs).map { a, b in
            (try Data(contentsOf: try #require(a.file)), try Data(contentsOf: try #require(b.file)), b)
        }
    }

    @Test(.enabled(if: enabled), .timeLimit(.minutes(10)))
    func photosVideoFileAndTheirActions() async throws {
        let url = try #require(Self.url), secret = try #require(Self.secret)
        let run = String(UInt64(Date().timeIntervalSince1970 * 1000) % 100_000_000, radix: 36)
        let picks = Picks()
        let ana = await TestDevice.make(transport: URLSessionTransport(), baseURL: url, secret: secret)
        let ben = await TestDevice.make(transport: URLSessionTransport(), baseURL: url, secret: secret)
        try await LiveRoundTripTests.pacing { try await ana.signUp(name: "mm_ana_\(run)", handle: "mmana\(run)") }
        try await LiveRoundTripTests.pacing { try await ben.signUp(name: "mm_ben_\(run)", handle: "mmben\(run)") }
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        try await eventually("both streams", seconds: 20) {
            let a = await ana.probe.connection, b = await ben.probe.connection
            return a == .connected && b == .connected
        }
        let found = try await ana.engine.lookUp(handle: "mmben\(run)")
        let conversation = try await ana.engine.openConversation(withAccount: found.id)
        _ = await ana.send("hi", in: conversation)
        try await ben.acceptRequest(conversation)
        try await eventually("Ben has it", seconds: 30) { await ben.said(in: conversation).contains("hi") }

        // One photo with a caption: downscaled, re-encoded without its location, sealed, up to the
        // bucket and down again to the same bytes.
        let one = await send([OutgoingAttachment(kind: .photo, file: picks.photo(3000, 2000))], text: "sunset", from: ana, in: conversation)
        let onePair = try await readyPair(one, 1, ana: ana, ben: ben, in: conversation)
        for p in onePair {
            #expect(p.sent == p.got && !p.got.isEmpty)
            #expect(p.attachment.mimeType == "image/jpeg" && max(p.attachment.width, p.attachment.height) == 2048)
        }
        #expect(await item(one, on: ben, in: conversation)?.text == "sunset")

        // The notification extension's path for the same photo: the download URL with Ben's
        // token, the bucket, the check and the opening, a downscaled picture for the row.
        let store = try #require(await ben.engine.store)
        let client = try #require(ID16(uuidString: one))
        struct Ref: Sendable { let id: String, key: Data, sha: Data, size: Int64 }
        let ref = try await store.read { db -> Ref? in
            guard let r = try Row.fetchOne(
                db, sql: "SELECT a.server_id, a.key, a.sha256, a.byte_size FROM attachment a JOIN message m ON m.id = a.message_id WHERE m.client_id = ?",
                arguments: [client.bytes]
            ), let id: String = r["server_id"], let key: Data = r["key"], let sha: Data = r["sha256"] else { return nil }
            return Ref(id: id, key: key, sha: sha, size: r["byte_size"])
        }
        let stored = try #require(ref)
        let picture = NotificationPicture(
            id: try #require(ID16(uuidString: stored.id)), key: stored.key, sha256: try #require(Bytes32(stored.sha)), size: UInt64(stored.size)
        )
        let token = try #require(try ben.secrets.read(.session))
        let shown = try #require(await NotificationPictureLoad.load(
            picture, api: url, token: token, client: "ios/1/1", transport: URLSessionTransport(), folder: picks.folder
        ))
        let shownImage = try #require(CGImageSourceCreateWithURL(shown as CFURL, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(shownImage, 0, nil) as? [CFString: Any])
        #expect((properties[kCGImagePropertyPixelWidth] as? Int) == NotificationChoices.picturePixels)

        // Ten photos in one message, in the order picked.
        let ten = await send((0..<10).map { i in OutgoingAttachment(kind: .photo, file: picks.photo(1600 + i * 40, 1200)) }, from: ana, in: conversation)
        let tenPairs = try await readyPair(ten, 10, ana: ana, ben: ben, in: conversation, seconds: 180)
        #expect(tenPairs.count == 10 && tenPairs.allSatisfy { $0.sent == $0.got && !$0.got.isEmpty })
        #expect(tenPairs.map(\.attachment.width) == (0..<10).map { 1600 + $0 * 40 })

        // A real video, made here and prepared as the app does (H.264 MP4, 720p at most).
        let movie = try await Self.movie(in: picks.folder, width: 1920, height: 1080, seconds: 2)
        let clip = await send([OutgoingAttachment(kind: .video, file: movie)], from: ana, in: conversation)
        let clipPair = try await readyPair(clip, 1, ana: ana, ben: ben, in: conversation, seconds: 180)
        let v = try #require(clipPair.first)
        #expect(v.sent == v.got && !v.got.isEmpty)
        #expect(v.attachment.kind == .video && v.attachment.mimeType == "video/mp4" && max(v.attachment.width, v.attachment.height) <= 1280)
        #expect((1500...2500).contains(Int(v.attachment.durationMs ?? 0)))

        // A file: as it is, opened on a tap, under its type's extension.
        let source = picks.file("Plan v2.pdf", bytes: 300_017)
        let doc = await send([OutgoingAttachment(kind: .file, file: source, name: "Plan v2.pdf")], text: "the plan", from: ana, in: conversation)
        try await eventually("Ben's file", seconds: 90) { MediaTests.file(await self.item(doc, on: ben, in: conversation)) != nil }
        let remote = try #require(MediaTests.file(await item(doc, on: ben, in: conversation)))
        #expect(remote.name == "Plan v2.pdf" && remote.mimeType == "application/pdf" && remote.byteSize == 300_017)
        await ben.engine.loadAttachment(messageID: doc, index: 0, conversationID: conversation)
        try await eventually("the file loads", seconds: 90) { MediaTests.file(await self.item(doc, on: ben, in: conversation))?.state == .ready }
        let opened = try #require(MediaTests.file(await item(doc, on: ben, in: conversation))?.file)
        #expect(try Data(contentsOf: opened) == Data(contentsOf: source))
        #expect(opened.pathExtension == "pdf")

        // The caption is edited; Ben sees the new one with the old in its history, photo kept.
        try await eventually("sent") { await self.item(one, on: ana, in: conversation)?.delivery ?? .sending >= .sent }
        try await ana.engine.edit(messageID: one, conversationID: conversation, text: "sunrise")
        try await eventually("Ben sees the new caption", seconds: 30) {
            let m = await self.item(one, on: ben, in: conversation)
            return m?.text == "sunrise" && m?.editHistory == ["sunset"] && MediaTests.media(m).first?.state == .ready
        }

        // Ben reacts to the photo and replies to it.
        try await ben.engine.react(emoji: "❤️", messageID: one, conversationID: conversation)
        let reply = await ben.send("wow", in: conversation, replyTo: one)
        try await eventually("Ana sees the reaction and the reply", seconds: 30) {
            let r = await self.item(reply, on: ana, in: conversation), m = await self.item(one, on: ana, in: conversation)
            return r?.reply?.messageID == one && r?.reply?.text == "sunrise" && m?.reactions.first?.emoji == "❤️"
        }

        // Undo Send of a photo: gone from both phones, files too.
        let oops = await send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: ana, in: conversation)
        let oopsPair = try await readyPair(oops, 1, ana: ana, ben: ben, in: conversation)
        #expect(oopsPair.first.map { $0.sent == $0.got } == true)
        let files = [
            MediaTests.media(await item(oops, on: ana, in: conversation)).first?.file, MediaTests.media(await item(oops, on: ben, in: conversation)).first?.file,
        ].compactMap { $0 }
        #expect(files.count == 2)
        try await ana.engine.unsend(messageID: oops, conversationID: conversation)
        try await eventually("unsent on Ben's", seconds: 30) { await self.item(oops, on: ben, in: conversation)?.content == .unsent }
        try await eventually("unsent on Ana's", seconds: 30) { await self.item(oops, on: ana, in: conversation)?.content == .unsent }
        try await eventually("the files are gone", seconds: 10) { files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) } }

        await ana.engine.setActive(false)
        await ben.engine.setActive(false)
        try await ana.engine.signOut()
        try await ben.engine.signOut()
    }

    /// A movie of `seconds` at 30 fps, frames of moving bars, written with H.264.
    static func movie(in folder: URL, width: Int, height: Int, seconds: Int) async throws -> URL {
        let url = folder.appending(path: "clip-\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<(seconds * 30) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            let pool = try #require(adaptor.pixelBufferPool)
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            let pixels = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            let context = CGContext(
                data: CVPixelBufferGetBaseAddress(pixels), width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixels), space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            )
            context?.setFillColor(CGColor(red: 0.1, green: 0.2, blue: 0.5, alpha: 1))
            context?.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context?.setFillColor(CGColor(red: 1, green: 0.8, blue: 0.2, alpha: 1))
            context?.fill(CGRect(x: (frame * 24) % width, y: 0, width: 120, height: height))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30))
        }
        input.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed)
        return url
    }
}
