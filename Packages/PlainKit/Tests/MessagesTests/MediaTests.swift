import BrowserCore
import CoreGraphics
import Foundation
import ImageIO
import PlainSQLite
@testable import Messages
import MessagesCore
import Testing
import UniformTypeIdentifiers

/// Photos, videos and files (protocol §9 `media` and `file`, wire §9, storage §12; owner
/// 2026-12-07), end to end through the scripted server: what goes up is sealed, what comes down
/// opens to the same bytes, failures retry, cancel stops, and old builds degrade.
@Suite(.serialized) struct MediaTests {
    /// A folder of picked files for one test, removed at the end.
    final class Picks: @unchecked Sendable {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-media-tests-\(UUID().uuidString)")
        init() { try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: folder) }

        /// A JPEG of `w` × `h` with a gradient, as the camera would leave it (with a location tag).
        func photo(_ w: Int = 1200, _ h: Int = 900, png: Bool = false) -> URL {
            let context = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            for y in stride(from: 0, to: h, by: 30) {
                context.setFillColor(CGColor(red: Double(y) / Double(h), green: 0.4, blue: 1 - Double(y) / Double(h), alpha: 1))
                context.fill(CGRect(x: 0, y: y, width: w, height: 30))
            }
            let url = folder.appending(path: "\(UUID().uuidString).\(png ? "png" : "jpg")")
            let destination = CGImageDestinationCreateWithURL(url as CFURL, (png ? UTType.png : UTType.jpeg).identifier as CFString, 1, nil)!
            let gps = [kCGImagePropertyGPSLatitude: 37.33, kCGImagePropertyGPSLongitude: -122.0] as [CFString: Any]
            CGImageDestinationAddImage(destination, context.makeImage()!, [kCGImagePropertyGPSDictionary: gps] as CFDictionary)
            CGImageDestinationFinalize(destination)
            return url
        }

        func file(_ name: String, bytes: Int) -> URL {
            let url = folder.appending(path: name)
            var data = Data(count: bytes)
            for i in 0..<bytes { data[i] = UInt8(truncatingIfNeeded: i &* 31 &+ 7) }
            try? data.write(to: url)
            return url
        }
    }

    static func media(_ item: MessageItem?) -> [MessageAttachment] {
        if case .media(let items, _)? = item?.content { items } else { [] }
    }

    static func file(_ item: MessageItem?) -> MessageAttachment? {
        if case .file(let f, _)? = item?.content { f } else { nil }
    }

    func item(_ id: String, on device: TestDevice, in conversation: String) async -> MessageItem? {
        await device.engine.messages(conversationID: conversation, limit: 200).items.first { $0.id == id }
    }

    func send(_ attachments: [OutgoingAttachment], text: String = "", from device: TestDevice, in conversation: String, replyTo: String? = nil) async -> String {
        let id = Identifiers.makeClientID(nowMs: await device.engine.nowMs).uuidString
        let ok = await device.engine.send(
            OutgoingMessage(text: text, replyTo: replyTo, attachments: attachments), id: id, sentAt: Date(), conversationID: conversation
        )
        #expect(ok)
        return id
    }

    /// Ben has the conversation (its first message reached him).
    func introduce(_ pair: Pair) async throws {
        _ = await pair.ana.send("hi", in: pair.conversation)
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation).contains("hi") }
    }

    @Test(arguments: [1, 10]) func photosGoAndComeBack(count: Int) async throws {
        let pair = try await Pair.make()
        let picks = Picks()
        try await introduce(pair)
        let photos = (0..<count).map { _ in OutgoingAttachment(kind: .photo, file: picks.photo(3000, 2000)) }
        let id = await send(photos, text: "the trip", from: pair.ana, in: pair.conversation)
        // The bubble is there at once, uploading.
        let first = await item(id, on: pair.ana, in: pair.conversation)
        #expect(Self.media(first).count == count && Self.media(first).allSatisfy { $0.state == .uploading } && first?.text == "the trip")
        try await eventually("Ben's photos are here", seconds: 30) {
            let items = Self.media(await self.item(id, on: pair.ben, in: pair.conversation))
            return items.count == count && items.allSatisfy { $0.state == .ready }
        }
        let theirs = Self.media(await item(id, on: pair.ben, in: pair.conversation))
        let mine = Self.media(await item(id, on: pair.ana, in: pair.conversation))
        #expect(mine.allSatisfy { $0.state == .ready })
        for (a, b) in zip(mine, theirs) {
            // The same downscaled JPEG on both sides, 2,048 px on the long side, no location.
            let sent = try Data(contentsOf: try #require(a.file)), got = try Data(contentsOf: try #require(b.file))
            #expect(sent == got && b.mimeType == "image/jpeg" && max(b.width, b.height) == FixedChoices.messagesPhotoMaxPixels)
            let source = try #require(CGImageSourceCreateWithData(got as CFData, nil))
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            #expect(properties?[kCGImagePropertyGPSDictionary] == nil)
            #expect(b.thumb.map { $0.count <= 2048 } == true)
            // The server held only sealed bytes.
            #expect(await !pair.server.finalObjects.contains(sent))
        }
        #expect(await pair.server.reservedKinds.allSatisfy { $0 == "image" })
        let list = await pair.ben.probe.conversations.first { $0.id == pair.conversation }
        #expect(list?.preview == "the trip")
        await pair.stop()
    }

    @Test func videoAndFile() async throws {
        let pair = try await Pair.make()
        let picks = Picks()
        try await introduce(pair)
        // A video already in its sent form (the preparer's own work is AVFoundation's).
        let video = OutgoingAttachment(
            kind: .video, file: picks.file("clip.mp4", bytes: 200_000), mimeType: "video/mp4", width: 1280, height: 720, durationMs: 12_500,
            isPrepared: true
        )
        let clip = await send([video], from: pair.ana, in: pair.conversation)
        let doc = await send(
            [OutgoingAttachment(kind: .file, file: picks.file("Q3 report.pdf", bytes: 150_000), name: "Q3 report.pdf")], text: "numbers",
            from: pair.ana, in: pair.conversation
        )
        try await eventually("Ben has both", seconds: 30) {
            let v = Self.media(await self.item(clip, on: pair.ben, in: pair.conversation)).first
            let f = Self.file(await self.item(doc, on: pair.ben, in: pair.conversation))
            return v?.state == .ready && f != nil
        }
        let v = try #require(Self.media(await item(clip, on: pair.ben, in: pair.conversation)).first)
        #expect(v.kind == .video && v.durationMs == 12_500 && v.width == 1280 && v.height == 720 && v.byteSize == 200_000)
        // A file waits for a tap, with its name, type and size.
        let f = try #require(Self.file(await item(doc, on: pair.ben, in: pair.conversation)))
        #expect(f.state == .remote && f.name == "Q3 report.pdf" && f.mimeType == "application/pdf" && f.byteSize == 150_000)
        #expect(await item(doc, on: pair.ben, in: pair.conversation)?.text == "numbers")
        // Files and videos go in the server's 100 MiB size class: it never learns which is which.
        #expect(await pair.server.reservedKinds == ["video", "video"])
        await pair.ben.engine.loadAttachment(messageID: doc, index: 0, conversationID: pair.conversation)
        try await eventually("the file loads") { Self.file(await self.item(doc, on: pair.ben, in: pair.conversation))?.state == .ready }
        let loaded = try #require(Self.file(await item(doc, on: pair.ben, in: pair.conversation))?.file)
        #expect(try Data(contentsOf: loaded) == Data(contentsOf: picks.folder.appending(path: "Q3 report.pdf")))
        // Stored under the type's extension, never the sender's name.
        #expect(loaded.pathExtension == "pdf" && !loaded.lastPathComponent.contains("Q3"))
        await pair.stop()
    }

    /// A photo message's line is made when it is read, in the reader's language, from its photos
    /// and videos: a title stored in another language (the one Plain had when the message came)
    /// never shows.
    @Test func aMediaLineIsWordedWhenRead() async throws {
        let pair = try await Pair.make()
        let picks = Picks()
        try await introduce(pair)
        // Two of each: package tests have no catalog, so a count of 1 has no one form here.
        let videos = (0..<2).map { n in
            OutgoingAttachment(
                kind: .video, file: picks.file("clip\(n).mp4", bytes: 50_000), mimeType: "video/mp4", width: 1280, height: 720,
                durationMs: 2_000, isPrepared: true
            )
        }
        let photos = (0..<2).map { _ in OutgoingAttachment(kind: .photo, file: picks.photo(300, 200)) }
        let id = await send(photos + videos, from: pair.ana, in: pair.conversation)
        try await eventually("Ben has them", seconds: 30) { Self.media(await self.item(id, on: pair.ben, in: pair.conversation)).count == 4 }
        let store = try #require(await pair.ben.engine.store)
        try await store.write { db in
            try db.execute(sql: "UPDATE message SET card_title = '2 fotos, 2 videos' WHERE kind = ?", arguments: [StoredMessageKind.media.rawValue])
        }
        await pair.ben.engine.publishAll()
        let list = await pair.ben.probe.conversations.first { $0.id == pair.conversation }
        #expect(list?.preview == "2 Photos, 2 Videos")
        await pair.stop()
    }

    @Test func uploadRetriesAndOfflineQueues() async throws {
        let pair = try await Pair.make()
        let picks = Picks()
        try await introduce(pair)
        // No network for the reservation, then a lost PUT: it keeps trying on its ladder.
        await pair.server.fail("/v1/attachments", times: 2)
        await pair.server.fail("PUT /bucket/", times: 1)
        let id = await send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: pair.ana, in: pair.conversation)
        try await eventually("Ben's photo is here", seconds: 30) {
            Self.media(await self.item(id, on: pair.ben, in: pair.conversation)).first?.state == .ready
        }
        #expect(await pair.ana.item("hi", in: pair.conversation) != nil)
        await pair.stop()
    }

    @Test func uploadGivesUpThenRetrySends() async throws {
        let pair = try await Pair.make()
        let picks = Picks()
        try await introduce(pair)
        await pair.server.fail("/v1/attachments", times: 1000)
        let id = await send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: pair.ana, in: pair.conversation)
        try await eventually("Not Delivered", seconds: 30) { await self.item(id, on: pair.ana, in: pair.conversation)?.delivery == .failed }
        await pair.server.fail("/v1/attachments", times: 0)
        await pair.ana.engine.retry(messageID: id, conversationID: pair.conversation)
        try await eventually("sent after Retry", seconds: 30) {
            Self.media(await self.item(id, on: pair.ben, in: pair.conversation)).first?.state == .ready
        }
        await pair.stop()
    }

    @Test func cancelStopsTheUpload() async throws {
        let pair = try await Pair.make()
        let picks = Picks()
        try await introduce(pair)
        await pair.server.hold("/bucket/")
        let id = await send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: pair.ana, in: pair.conversation)
        try await eventually("uploading") { await pair.server.waitingCount("/bucket/") == 1 }
        let bundles = await pair.server.count("POST /v1/bundles")
        await pair.ana.engine.deleteLocally(messageID: id, conversationID: pair.conversation)
        await pair.server.release("/bucket/")
        try await Task.sleep(for: .milliseconds(300))
        #expect(await item(id, on: pair.ana, in: pair.conversation) == nil)
        #expect(await pair.server.count("POST /v1/bundles") == bundles)
        #expect(await pair.server.count("/finalize") == 0)
        // Nothing of it is left on the device.
        let store = try #require(await pair.ana.engine.store)
        #expect(try await store.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM attachment") } == 0)
        await pair.stop()
    }

    @Test func goneAndTamperedObjects() async throws {
        let pair = try await Pair.make()
        let picks = Picks()
        try await introduce(pair)
        let gone = await send([OutgoingAttachment(kind: .file, file: picks.file("a.txt", bytes: 3000), name: "a.txt")], from: pair.ana, in: pair.conversation)
        let bad = await send([OutgoingAttachment(kind: .file, file: picks.file("b.txt", bytes: 3000), name: "b.txt")], from: pair.ana, in: pair.conversation)
        try await eventually("both arrive", seconds: 30) {
            let a = Self.file(await self.item(gone, on: pair.ben, in: pair.conversation)), b = Self.file(await self.item(bad, on: pair.ben, in: pair.conversation))
            return a != nil && b != nil
        }
        let ids = await pair.server.attachments.keys
        let byName = try await pair.ben.engine.store!.read { db in
            try Row.fetchAll(db, sql: "SELECT server_id, title FROM attachment").reduce(into: [String: String]()) { $0[$1["title"] as String] = $1["server_id"] }
        }
        let goneID = try #require(byName["a.txt"].flatMap(ID16.init(uuidString:))), badID = try #require(byName["b.txt"].flatMap(ID16.init(uuidString:)))
        #expect(ids.contains(goneID))
        await pair.server.expire(goneID)
        // The same length, other bytes: the hash refuses it whole.
        await pair.server.tamper(badID, with: Data(repeating: 1, count: AttachmentCipher.sealedLength(plaintextLength: 3000)))
        await pair.ben.engine.loadAttachment(messageID: gone, index: 0, conversationID: pair.conversation)
        await pair.ben.engine.loadAttachment(messageID: bad, index: 0, conversationID: pair.conversation)
        try await eventually("both unavailable") {
            let a = Self.file(await self.item(gone, on: pair.ben, in: pair.conversation)), b = Self.file(await self.item(bad, on: pair.ben, in: pair.conversation))
            return a?.state == .unavailable && b?.state == .unavailable
        }
        await pair.stop()
    }

    @Test func captionEditsReplyReactUnsend() async throws {
        let pair = try await Pair.make()
        let picks = Picks()
        try await introduce(pair)
        let id = await send([OutgoingAttachment(kind: .photo, file: picks.photo())], text: "sunset", from: pair.ana, in: pair.conversation)
        try await eventually("arrives", seconds: 30) { Self.media(await self.item(id, on: pair.ben, in: pair.conversation)).first?.state == .ready }
        try await eventually("sent") { await self.item(id, on: pair.ana, in: pair.conversation)?.delivery ?? .sending >= .sent }
        #expect(await item(id, on: pair.ana, in: pair.conversation)?.canEdit == true)
        try await pair.ana.engine.edit(messageID: id, conversationID: pair.conversation, text: "sunrise")
        try await eventually("Ben sees the new caption with its history") {
            let m = await self.item(id, on: pair.ben, in: pair.conversation)
            return m?.text == "sunrise" && m?.editHistory == ["sunset"] && Self.media(m).count == 1
        }
        // A reply quotes it; a reaction lands on it.
        let reply = await pair.ben.send("wow", in: pair.conversation, replyTo: id)
        try await pair.ben.engine.react(emoji: "❤️", messageID: id, conversationID: pair.conversation)
        try await eventually("Ana sees both") {
            let r = await self.item(reply, on: pair.ana, in: pair.conversation)
            let m = await self.item(id, on: pair.ana, in: pair.conversation)
            return r?.reply?.messageID == id && r?.reply?.text == "sunrise" && m?.reactions.first?.emoji == "❤️"
        }
        // A photo with no caption has nothing to edit.
        let bare = await send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: pair.ana, in: pair.conversation)
        try await eventually("sent") { await self.item(bare, on: pair.ana, in: pair.conversation)?.delivery ?? .sending >= .sent }
        #expect(await item(bare, on: pair.ana, in: pair.conversation)?.canEdit == false)
        // Unsend takes the photo off both phones, files included, at once (S12.5).
        let files = [
            Self.media(await item(id, on: pair.ana, in: pair.conversation)).first?.file,
            Self.media(await item(id, on: pair.ben, in: pair.conversation)).first?.file,
        ].compactMap { $0 }
        #expect(files.count == 2 && files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        try await pair.ana.engine.unsend(messageID: id, conversationID: pair.conversation)
        try await eventually("unsent on Ben's") { await self.item(id, on: pair.ben, in: pair.conversation)?.content == .unsent }
        for device in [pair.ana, pair.ben] {
            let store = try #require(await device.engine.store)
            let rows = try await store.read { db in
                try Int.fetchOne(db, sql: "SELECT count(*) FROM attachment a JOIN message m ON m.id = a.message_id WHERE m.client_id = ?", arguments: [ID16(uuidString: id)!.bytes])
            }
            #expect(rows == 0)
        }
        try await eventually("the files are gone") { files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) } }
        await pair.stop()
    }

    /// A removal record stays until its file is really gone (security round 3, 2026-12-07): an
    /// unlink that fails is tried again at the next sweep instead of being forgotten.
    @Test func aRemovalRecordStaysUntilItsFileIsGone() async throws {
        let pair = try await Pair.make(activate: false)
        let engine = pair.ana.engine
        let folder = try #require(await engine.attachmentsFolder())
        let locked = folder.appending(path: "Outgoing")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        let file = locked.appending(path: "left.jpg")
        try Data([1, 2, 3]).write(to: file)
        let store = try #require(await engine.store)
        try await store.write { db in try db.execute(sql: "INSERT INTO file_removal (name) VALUES ('Outgoing/left.jpg')") }
        func records() async throws -> Int { try await store.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM file_removal") ?? 0 } }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        await engine.sweepAttachmentFiles()
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(try await records() == 1)
        await engine.sweepAttachmentFiles()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try await records() == 0)
        await pair.stop()
    }

    @Test func receiverTakesALegacyUnsendInsideADay() async throws {
        // A build before 2026-12-07 offers Unsend for 24 hours; a newer recipient still takes it,
        // so the sender's phone and the friend's never disagree (protocol §9 `unsend`).
        var ledger = ConversationLedger(ownAccount: .random(), ownDevice: .random())
        let ben = ID16.random(), device = ID16.random(), m = ID16.random()
        let at: UInt64 = 1_800_000_000_000
        _ = ledger.ingest(.init(sender: ben, senderDevice: device, clientID: m, seq: 1, sentAt: at, body: .text(text: "x", mentions: [])))
        #expect(ledger.ingest(.init(
            sender: ben, senderDevice: device, clientID: .random(), seq: 2, sentAt: at + 3 * 3_600_000,
            body: .unsend(target: m, targetSeq: 1, previous: nil)
        )) == .applied)
    }

    @Test func interfaceWindowsAreTheProtocols() {
        #expect(UInt64(FixedChoices.messagesUnsendWindow * 1000) == MessagesRules.unsendWindowMs)
        #expect(UInt64(FixedChoices.messagesEditWindow * 1000) == MessagesRules.editWindowMs)
        #expect(FixedChoices.messagesMaxEdits == MessagesRules.maxEdits)
    }

    @Test func olderBuildsSeeAFileAsANewerKind() throws {
        // A `file` body is a kind a build before it does not know: class `message`, shown as
        // "This message needs a newer version of Plain." (§9), never refused or dropped.
        let body = BodyEncoder.file([
            "id": ID16.random().uuidString, "key": Base64URL.encode(Crypto.random32()), "sha256": Base64URL.encode(Crypto.random32()),
            "size": 100, "type": "application/pdf", "name": "a.pdf", "expires_at": 1,
        ], text: "see")
        guard case .file(let ref, let text) = try Body.parse(body) else {
            Issue.record("not a file")
            return
        }
        #expect(ref.name == "a.pdf" && ref.type == "application/pdf" && text == "see")
        var o = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        o["t"] = "file-v0"
        #expect(try Body.parse(try JSONSerialization.data(withJSONObject: o)) == .unknown(kind: "file-v0"))
        #expect(EnvelopeMatrix.allows(kind: nil, envelopeClass: .message, notify: .normal))
        // A `media` item is still only a picture or an MP4: a file never rides in one.
        let media = BodyEncoder.media([[
            "id": ID16.random().uuidString, "key": Base64URL.encode(Crypto.random32()), "sha256": Base64URL.encode(Crypto.random32()),
            "size": 100, "type": "application/pdf", "w": 1, "h": 1, "expires_at": 1,
        ]], text: nil)
        #expect(throws: BodyError.malformed) { try Body.parse(media) }
        // Names and types a recipient can't trust are refused.
        for (name, type) in [("../etc", "application/pdf"), (".hidden", "text/plain"), ("a.pdf", "Application/PDF"), ("a.pdf", "pdf")] {
            let bad = BodyEncoder.file([
                "id": ID16.random().uuidString, "key": Base64URL.encode(Crypto.random32()), "sha256": Base64URL.encode(Crypto.random32()),
                "size": 100, "type": type, "name": name, "expires_at": 1,
            ], text: nil)
            #expect(throws: BodyError.malformed) { try Body.parse(bad) }
        }
    }

    @Test func fileCipherStreamsAndRefusesTampering() throws {
        let picks = Picks()
        // Three full chunks and a bit: the framing's edges.
        let source = picks.file("big.bin", bytes: 65_536 * 3 + 17)
        let sealed = picks.folder.appending(path: "sealed"), opened = picks.folder.appending(path: "opened")
        let key = Crypto.random32()
        let (size, sha) = try AttachmentCipher.sealFile(from: source, to: sealed, key: key)
        #expect(size == AttachmentCipher.sealedLength(plaintextLength: 65_536 * 3 + 17))
        // The streamed object is the whole-object form's, byte for byte.
        #expect(try Data(contentsOf: sealed) == AttachmentCipher.seal(Data(contentsOf: source), key: key))
        try AttachmentCipher.openFile(from: sealed, to: opened, key: key, expectedSize: size, expectedSHA256: sha)
        #expect(try Data(contentsOf: opened) == Data(contentsOf: source))
        // Cut at a chunk boundary: refused, and nothing is left behind.
        let cut = picks.folder.appending(path: "cut")
        try Data(contentsOf: sealed).prefix(65_552 * 3).write(to: cut)
        try? FileManager.default.removeItem(at: opened)
        #expect(throws: AttachmentError.self) {
            try AttachmentCipher.openFile(from: cut, to: opened, key: key, expectedSize: 65_552 * 3, expectedSHA256: Crypto.sha256(Data(contentsOf: cut)))
        }
        #expect(!FileManager.default.fileExists(atPath: opened.path))
    }
}
