import AVFoundation
import BrowserCore
import CoreGraphics
import Foundation
import ImageIO
import PlainSQLite
@testable import Messages
import MessagesCore
import Synchronization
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

    /// An extension that fills the limit alone leaves no room for a name: the whole name is cut.
    @Test(arguments: ["x", "😀"], [254, 255, 300])
    func aNameThatIsAllExtensionIsCut(letter: String, length: Int) {
        let raw = "name." + String(repeating: letter, count: length)
        let name = MediaPreparer.fileName(raw)
        #expect(name.unicodeScalars.count == MessagesRules.maxFileNameScalars)
        #expect(raw.hasPrefix(name))
        #expect(FileRef.isFileName(name))
    }

    @Test func aLongNameKeepsItsExtension() {
        #expect(MediaPreparer.fileName(String(repeating: "a", count: 300) + ".pdf") == String(repeating: "a", count: 251) + ".pdf")
        // The longest extension with room for one letter before it.
        let ext = "." + String(repeating: "x", count: 253)
        #expect(MediaPreparer.fileName("name" + ext) == "n" + ext)
        #expect(MediaPreparer.fileName(String(repeating: "a", count: 300)) == String(repeating: "a", count: 255))
        #expect(MediaPreparer.fileName("Report.pdf") == "Report.pdf")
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

    /// An upright video from the photo library, the whole way: made smaller, sealed, sent, opened
    /// and playable on both phones. The sender's bubble plays from the start, and after its smaller
    /// file took the picked one's place the message names the new file (the viewer asks again).
    /// `PLAIN_FILM` sends a real one instead.
    @Test(.timeLimit(.minutes(5))) func anUprightVideoPlaysOnBothPhones() async throws {
        let pair = try await Pair.make()
        let picks = Picks()
        try await introduce(pair)
        let film = ProcessInfo.processInfo.environment["PLAIN_FILM"].map { URL(fileURLWithPath: $0) }
        let made: URL = if let film { film } else { try await LiveMediaTests.movie(in: picks.folder, width: 1080, height: 1920, seconds: 2) }
        let id = await send([OutgoingAttachment(kind: .video, file: made)], from: pair.ana, in: pair.conversation)
        let first = try #require(Self.media(await item(id, on: pair.ana, in: pair.conversation)).first?.file)
        try await eventually("Ben's video is here", seconds: 240) {
            let v = Self.media(await self.item(id, on: pair.ben, in: pair.conversation)).first
            if v?.state == .remote { await pair.ben.engine.loadAttachment(messageID: id, index: 0, conversationID: pair.conversation) }
            return v?.state == .ready
        }
        let mine = try #require(Self.media(await item(id, on: pair.ana, in: pair.conversation)).first)
        let theirs = try #require(Self.media(await item(id, on: pair.ben, in: pair.conversation)).first)
        #expect(!FileManager.default.fileExists(atPath: first.path) && mine.file != first, "the picked copy went")
        for video in [mine, theirs] {
            let file = try #require(video.file)
            #expect(file.pathExtension == "mp4")
            let asset = AVURLAsset(url: file)
            #expect(try await asset.load(.isPlayable))
            let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
            let (size, turn) = try await track.load(.naturalSize, .preferredTransform)
            let shown = size.applying(turn)
            #expect(abs(shown.height) > abs(shown.width), "still upright")
            #expect(video.height > video.width && Double(video.durationMs ?? 0) > 1_500)
            print("sent video: \(video.width)x\(video.height), \(video.byteSize) bytes, \(video.durationMs ?? 0) ms")
        }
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

    /// AVError.operationInterrupted, which has no name on the Mac.
    private static let interrupted = NSError(domain: AVFoundationErrorDomain, code: -11847)

    /// iOS took the encoder away in the middle: the video is made again by itself and goes.
    @Test func anInterruptedExportIsTriedAgain() async throws {
        let pair = try await Pair.make()
        let picks = Picks()
        try await introduce(pair)
        let tries = Mutex(0)
        await pair.ana.engine.setPrepareVideoForTest { source, staging in
            if tries.withLock({ $0 += 1; return $0 }) == 1 { throw Self.interrupted }
            return try Self.prepared(source, in: staging)
        }
        let id = await send([OutgoingAttachment(kind: .video, file: picks.file("clip.mov", bytes: 90_000))], from: pair.ana, in: pair.conversation)
        try await eventually("Ben's video is here", seconds: 30) {
            Self.media(await self.item(id, on: pair.ben, in: pair.conversation)).first?.state == .ready
        }
        #expect(tries.withLock { $0 } == 2)
        #expect(await item(id, on: pair.ana, in: pair.conversation)?.delivery != .failed)
        await pair.stop()
    }

    /// Interrupted every time: "Not Delivered", the video kept, and Retry sends it.
    @Test func anExportInterruptedForGoodCanBeRetried() async throws {
        let pair = try await Pair.make()
        let picks = Picks()
        try await introduce(pair)
        let works = Mutex(false)
        await pair.ana.engine.setPrepareVideoForTest { source, staging in
            guard works.withLock({ $0 }) else { throw Self.interrupted }
            return try Self.prepared(source, in: staging)
        }
        let id = await send([OutgoingAttachment(kind: .video, file: picks.file("clip.mov", bytes: 90_000))], from: pair.ana, in: pair.conversation)
        try await eventually("Not Delivered", seconds: 30) { await self.item(id, on: pair.ana, in: pair.conversation)?.delivery == .failed }
        works.withLock { $0 = true }
        await pair.ana.engine.retry(messageID: id, conversationID: pair.conversation)
        try await eventually("sent after Retry", seconds: 30) {
            Self.media(await self.item(id, on: pair.ben, in: pair.conversation)).first?.state == .ready
        }
        await pair.stop()
    }

    /// Plain leaves the screen and iOS takes the encoder, more often than the ladder has steps: the
    /// video waits, is made again each time Plain is back, and is never "Not Delivered" for it.
    @Test(.timeLimit(.minutes(2))) func anExportCutShortByLeavingWaitsForTheReturn() async throws {
        let pair = try await Pair.make()
        let picks = Picks()
        try await introduce(pair)
        let (events, tell) = AsyncStream.makeStream(of: Void.self)
        let (cuts, cut) = AsyncStream.makeStream(of: Void.self)
        let left = Mutex(FixedChoices.messagesTransferRetries.count + 2)
        await pair.ana.engine.setPrepareVideoForTest { source, staging in
            guard left.withLock({ $0 }) > 0 else { return try Self.prepared(source, in: staging) }
            tell.yield()
            for await _ in cuts { break }
            left.withLock { $0 -= 1 }
            // Not every error iOS gives then has a name we know.
            throw NSError(domain: AVFoundationErrorDomain, code: AVError.Code.unknown.rawValue)
        }
        let id = await send([OutgoingAttachment(kind: .video, file: picks.file("clip.mov", bytes: 90_000))], from: pair.ana, in: pair.conversation)
        var started = events.makeAsyncIterator()
        while left.withLock({ $0 }) > 0 {
            let before = left.withLock { $0 }
            _ = await started.next()
            await pair.ana.engine.setActive(false)
            cut.yield()
            try await eventually("the export stopped") { await pair.ana.engine.uploadTasks.isEmpty && left.withLock { $0 } == before - 1 }
            #expect(await item(id, on: pair.ana, in: pair.conversation)?.delivery == .sending)
            // Something else asks for transfers while Plain is away: the export still waits.
            await pair.ana.engine.startDueTransfers()
            #expect(await pair.ana.engine.uploadTasks.isEmpty)
            await pair.ana.engine.setActive(true)
        }
        try await eventually("Ben's video is here", seconds: 30) {
            Self.media(await self.item(id, on: pair.ben, in: pair.conversation)).first?.state == .ready
        }
        await pair.stop()
    }

    /// What iOS's short background time is held for ends when everything has gone.
    @Test(.timeLimit(.minutes(1))) func theSendsEndIsHeardOnceAllIsSent() async throws {
        let pair = try await Pair.make()
        let picks = Picks()
        try await introduce(pair)
        await pair.ana.engine.mediaSendsEnd()
        await pair.server.hold("/bucket/")
        let id = await send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: pair.ana, in: pair.conversation)
        try await eventually("uploading") { await pair.server.waitingCount("/bucket/") == 1 }
        await pair.ana.engine.setActive(false)
        // What it says is judged the moment the wait ends, begun while the upload stands still.
        async let atTheEnd: MessageItem.Delivery? = {
            await pair.ana.engine.mediaSendsEnd()
            return await self.item(id, on: pair.ana, in: pair.conversation)?.delivery
        }()
        await pair.server.release("/bucket/")
        #expect(await atTheEnd != .sending)
        await pair.stop()
    }

    /// Videos over the size that loads anywhere: by themselves only while their chat is open on a
    /// network that costs nothing, the newest few, and no longer than the chat is open.
    @Test(.timeLimit(.minutes(4))) func anOpenChatLoadsItsNewestLargeVideos() async throws {
        let pair = try await Pair.make()
        let picks = Picks()
        try await introduce(pair)
        var ids: [String] = []
        for _ in 0..<(FixedChoices.messagesOpenChatVideos + 1) {
            ids.append(await send([try Self.largeVideo(picks)], from: pair.ana, in: pair.conversation))
        }
        let sent = ids
        @Sendable func states() async -> [MessageAttachment.State?] {
            var out: [MessageAttachment.State?] = []
            for id in sent { out.append(Self.media(await item(id, on: pair.ben, in: pair.conversation)).first?.state) }
            return out
        }
        try await eventually("Ben has them all, none loaded", seconds: 60) { await states().allSatisfy { $0 == .remote } }
        let ben = pair.ben.engine
        // Open, but on cellular; then free, but closed: nothing.
        await ben.setVisible(true, conversationID: pair.conversation)
        #expect(await ben.openChatLoads.isEmpty)
        await ben.setVisible(false, conversationID: pair.conversation)
        await ben.setNetworkIsFree(true)
        #expect(await ben.openChatLoads.isEmpty)
        // Both: the newest start, and stop when the chat is left.
        await pair.server.hold("GET /bucket/")
        await ben.setVisible(true, conversationID: pair.conversation)
        #expect(await ben.openChatLoads.count == FixedChoices.messagesOpenChatVideos)
        try await eventually("on their way") { await pair.server.waitingCount("GET /bucket/") == FixedChoices.messagesOpenChatVideos }
        await ben.setVisible(false, conversationID: pair.conversation)
        await pair.server.release("GET /bucket/")
        try await eventually("they stopped") { await ben.loadTasks.isEmpty }
        #expect(await states().allSatisfy { $0 == .remote })
        // Open again: the newest are here, the oldest still waits for a tap.
        await ben.setVisible(true, conversationID: pair.conversation)
        try await eventually("the newest are here", seconds: 60) { await states().dropFirst().allSatisfy { $0 == .ready } }
        #expect(await states().first == .remote)
        await pair.stop()
    }

    /// A video that loads only in an open chat.
    private static func largeVideo(_ picks: Picks) throws -> OutgoingAttachment {
        let file = picks.folder.appending(path: "\(UUID().uuidString).mp4")
        #expect(FileManager.default.createFile(atPath: file.path, contents: nil))
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(FixedChoices.messagesAutoLoadVideoBytes + 1_000_000))
        try handle.close()
        return OutgoingAttachment(kind: .video, file: file, mimeType: "video/mp4", width: 1280, height: 720, durationMs: 60_000, isPrepared: true)
    }

    /// Tapped on its way, or in the moment it stops: it loads on, though the chat is left.
    @Test(.timeLimit(.minutes(3)), arguments: [false, true]) func aTapKeepsAnOpenChatsLoad(afterLeaving: Bool) async throws {
        let pair = try await Pair.make()
        let picks = Picks()
        try await introduce(pair)
        let id = await send([try Self.largeVideo(picks)], from: pair.ana, in: pair.conversation)
        @Sendable func state() async -> MessageAttachment.State? {
            Self.media(await self.item(id, on: pair.ben, in: pair.conversation)).first?.state
        }
        try await eventually("Ben has it, not loaded", seconds: 60) { await state() == .remote }
        let ben = pair.ben.engine
        await ben.setNetworkIsFree(true)
        await pair.server.hold("GET /bucket/")
        await ben.setVisible(true, conversationID: pair.conversation)
        try await eventually("on its way") { await pair.server.waitingCount("GET /bucket/") == 1 }
        if afterLeaving { await ben.setVisible(false, conversationID: pair.conversation) }
        await ben.loadAttachment(messageID: id, index: 0, conversationID: pair.conversation)
        #expect(await ben.openChatLoads.isEmpty)
        await ben.setVisible(false, conversationID: pair.conversation)
        await pair.server.release("GET /bucket/")
        try await eventually("it is here", seconds: 60) { await state() == .ready }
        await pair.stop()
    }

    /// A server that keeps failing is asked on the ladder and no more, until a tap.
    @Test(.timeLimit(.minutes(3))) func anOpenChatsLoadGivesUp() async throws {
        let pair = try await Pair.make()
        let picks = Picks()
        try await introduce(pair)
        let id = await send([try Self.largeVideo(picks)], from: pair.ana, in: pair.conversation)
        @Sendable func state() async -> MessageAttachment.State? {
            Self.media(await self.item(id, on: pair.ben, in: pair.conversation)).first?.state
        }
        try await eventually("Ben has it, not loaded", seconds: 60) { await state() == .remote }
        let ben = pair.ben.engine, tries = FixedChoices.messagesTransferRetries.count
        @Sendable func asked() async -> Int { await pair.server.requests.count { $0.contains("GET /bucket/") } }
        let before = await asked()
        await pair.server.fail("GET /bucket/", times: tries)
        await ben.setNetworkIsFree(true)
        await ben.setVisible(true, conversationID: pair.conversation)
        do {
            try await eventually("every try is spent", seconds: 60) {
                let count = await asked(), isEnded = await ben.loadTasks.isEmpty
                return count >= before + tries && isEnded
            }
        } catch {
            Issue.record("\(await asked() - before) of \(tries) tries, \(await ben.loadTasks.count) loading, \(String(describing: await state()))")
            throw error
        }
        // Another message, or the chat opened again, brings no more tries.
        await ben.syncOpenChatLoads()
        #expect(await ben.openChatLoads.isEmpty)
        #expect(await asked() == before + tries)
        #expect(await state() == .remote)
        await ben.loadAttachment(messageID: id, index: 0, conversationID: pair.conversation)
        try await eventually("a tap brings it", seconds: 60) { await state() == .ready }
        await pair.stop()
    }

    /// The × while a video is being made smaller: that work stops, and nothing is sent or left.
    @Test func cancelStopsTheExport() async throws {
        let pair = try await Pair.make()
        let picks = Picks()
        try await introduce(pair)
        let (events, tell) = AsyncStream.makeStream(of: String.self)
        await pair.ana.engine.setPrepareVideoForTest { _, _ in
            tell.yield("started")
            // A stream with nothing in it ends only when its reader is cancelled.
            let (never, open) = AsyncStream.makeStream(of: Void.self)
            for await _ in never {}
            withExtendedLifetime(open) {}
            tell.yield("stopped")
            throw CancellationError()
        }
        let id = await send([OutgoingAttachment(kind: .video, file: picks.file("clip.mov", bytes: 90_000))], from: pair.ana, in: pair.conversation)
        var heard = events.makeAsyncIterator()
        #expect(await heard.next() == "started")
        await pair.ana.engine.deleteLocally(messageID: id, conversationID: pair.conversation)
        #expect(await heard.next() == "stopped")
        #expect(await item(id, on: pair.ana, in: pair.conversation) == nil)
        #expect(await pair.server.reservedKinds.isEmpty)
        let store = try #require(await pair.ana.engine.store)
        #expect(try await store.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM attachment") } == 0)
        await pair.stop()
    }

    private static func prepared(_ source: URL, in staging: URL) throws -> MediaPreparer.Prepared {
        let out = staging.appending(path: MediaPreparer.name("mp4"))
        try FileManager.default.copyItem(at: source, to: out)
        return MediaPreparer.Prepared(file: out, mimeType: "video/mp4", width: 640, height: 360, durationMs: 2_000, thumb: nil, byteSize: MediaPreparer.size(of: out))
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

    // MARK: Review round 1 media and staging fixes (C2/A1, A2, C5/A6)

    private actor StageGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false
        private(set) var isHeld = false

        func hold() async {
            if released { return }
            isHeld = true
            await withCheckedContinuation { continuation = $0 }
        }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
            isHeld = false
        }
    }

    private actor PublishGate {
        private var armed = true
        private var released = false
        private var continuation: CheckedContinuation<Void, Never>?
        private(set) var isHeld = false

        func pass(_ stage: PublishStage) async -> Bool {
            guard stage == .beforeRead, armed else { return true }
            armed = false
            if released { return true }
            isHeld = true
            await withCheckedContinuation { continuation = $0 }
            return true
        }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
            isHeld = false
        }
    }

    private final class BlockingGate: @unchecked Sendable {
        private let semaphore = DispatchSemaphore(value: 0)

        func wait(seconds: Double = 30) {
            _ = semaphore.wait(timeout: .now() + seconds)
        }

        func signal() {
            semaphore.signal()
        }
    }

    /// C2 / A1: cancelling a media send while its admission DB write is queued behind another
    /// writer is observed inside the DB closure via the synchronized cancellation flag, so
    /// nothing is moved into `Attachments/Outgoing`, nothing is stored, and no upload starts.
    @Test(.timeLimit(.minutes(2)))
    func cancelWhileMediaAdmissionWriteIsQueuedStoresNothingAndStartsNoUpload() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-c2-queued-cancel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FakeServer()
        let picks = Picks()

        let ana = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", directory: directory, cloud: InMemorySecretStore()
        )
        let ben = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", cloud: InMemorySecretStore()
        )
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        try await eventually("both connected") {
            let a = await ana.probe.connection, b = await ben.probe.connection
            return a == .connected && b == .connected
        }
        let friend = try await ana.engine.lookUp(handle: "ben")
        let dm = try await ana.engine.openConversation(withAccount: friend.id)
        _ = await ana.send("hi", in: dm)
        try await eventually("Ben has intro message") { await ben.texts(in: dm).contains("hi") }
        try await ana.engine.closeForTest()
        try await ben.engine.closeForTest()

        let stageGate = StageGate()
        let writeSubmitted = Flag()
        await ana.engine.setStagingHook { await stageGate.hold() }
        await ana.engine.setAdmissionWriteSubmittedForTest { writeSubmitted.set() }

        let id = Identifiers.makeClientID(nowMs: await ana.engine.nowMs).uuidString
        let clientID = try #require(ID16(uuidString: id))
        let photo = OutgoingAttachment(kind: .photo, file: picks.photo())
        let attachmentsBefore = await server.count("/v1/attachments")
        let bundlesBefore = await server.count("POST /v1/bundles")
        let sendTask = Task {
            await ana.engine.sendOutcome(
                OutgoingMessage(text: "queued-cancel", attachments: [photo]),
                id: id, sentAt: Date(), conversationID: dm
            )
        }

        let store = try #require(await ana.engine.store)
        let writerEntered = Flag()
        let writerRelease = BlockingGate()
        var holdWriter: Task<Void, Never>?

        do {
            try await eventually("staging copy finished and held") { await stageGate.isHeld }
            holdWriter = Task.detached {
                _ = try? await store.write { _ in
                    writerEntered.set()
                    writerRelease.wait()
                }
            }
            try await eventually("SQLite writer queue held") { writerEntered.isSet }
            await stageGate.release()
            try await eventually("admission write queued behind held writer") { writeSubmitted.isSet }
            try await within("unsend while admission write is queued") {
                try await ana.engine.unsend(messageID: id, conversationID: dm)
            }
        } catch {
            await stageGate.release()
            writerRelease.signal()
            await holdWriter?.value
            await ana.engine.setStagingHook(nil)
            await ana.engine.setAdmissionWriteSubmittedForTest(nil)
            sendTask.cancel()
            await ana.probe.stop()
            await ben.probe.stop()
            throw error
        }

        writerRelease.signal()
        await holdWriter?.value
        let outcome = try await within("queued media send settles as cancelled") { await sendTask.value }
        await ana.engine.setStagingHook(nil)
        await ana.engine.setAdmissionWriteSubmittedForTest(nil)

        #expect(outcome == .cancelled)
        #expect(await ana.engine.pendingAdmissionCount == 0)
        #expect(await ana.engine.uploadTasks.isEmpty)
        #expect(await item(id, on: ana, in: dm) == nil)
        let messageRows = try await store.read { db in
            try db.int("SELECT count(*) FROM message WHERE client_id = ?", [clientID.bytes]) ?? -1
        }
        let attachmentRows = try await store.read { db in
            try db.int("SELECT count(*) FROM attachment") ?? -1
        }
        let outboxRows = try await store.read { db in
            try db.int("SELECT count(*) FROM outbox WHERE client_id = ?", [clientID.bytes]) ?? -1
        }
        #expect(messageRows == 0)
        #expect(attachmentRows == 0)
        #expect(outboxRows == 0)
        let outgoingDir = directory.appending(path: "Attachments/Outgoing")
        let outgoingFiles = (try? FileManager.default.contentsOfDirectory(atPath: outgoingDir.path)) ?? []
        #expect(outgoingFiles.isEmpty)
        let scratchDir = directory.appending(path: "scratch")
        for stagingName in (try? FileManager.default.contentsOfDirectory(atPath: scratchDir.path)) ?? [] where stagingName.hasPrefix("staging-") {
            let stagedFiles = (try? FileManager.default.contentsOfDirectory(atPath: scratchDir.appending(path: stagingName).path)) ?? []
            #expect(stagedFiles.isEmpty)
        }
        #expect(await server.count("/v1/attachments") == attachmentsBefore)
        #expect(await server.count("POST /v1/bundles") == bundlesBefore)

        try await ana.engine.closeForTest()
        await ana.probe.stop()
        await ben.probe.stop()
    }

    /// C2 / A1: right after the admission DB write commits and before `publishAll()` suspends,
    /// `pendingAdmissions` is cleared atomically so Undo Send during a held post-commit publish
    /// runs the normal committed-message undo path and no upload starts when publish resumes.
    @Test(.timeLimit(.minutes(2)))
    func cancelDuringHeldPostCommitPublishUsesNormalUndoPathAndStartsNoUpload() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-c2-publish-cancel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FakeServer()
        let picks = Picks()

        let ana = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", directory: directory, cloud: InMemorySecretStore()
        )
        let ben = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", cloud: InMemorySecretStore()
        )
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        try await eventually("both connected") {
            let a = await ana.probe.connection, b = await ben.probe.connection
            return a == .connected && b == .connected
        }
        let friend = try await ana.engine.lookUp(handle: "ben")
        let dm = try await ana.engine.openConversation(withAccount: friend.id)
        _ = await ana.send("hi", in: dm)
        try await eventually("Ben has intro message") { await ben.texts(in: dm).contains("hi") }
        try await ana.engine.closeForTest()
        try await ben.engine.closeForTest()
        try await eventually("publish pump idle") { await ana.engine.publishPump == nil }

        let publishGate = PublishGate()
        await ana.engine.setPublishHook { await publishGate.pass($0) }

        let id = Identifiers.makeClientID(nowMs: await ana.engine.nowMs).uuidString
        let clientID = try #require(ID16(uuidString: id))
        let photo = OutgoingAttachment(kind: .photo, file: picks.photo())
        let attachmentsBefore = await server.count("/v1/attachments")
        let bundlesBefore = await server.count("POST /v1/bundles")
        let store = try #require(await ana.engine.store)

        let sendTask = Task {
            await ana.engine.sendOutcome(
                OutgoingMessage(text: "publish-cancel", attachments: [photo]),
                id: id, sentAt: Date(), conversationID: dm
            )
        }
        var unsendTask: Task<Void, any Error>?

        do {
            try await eventually("post-commit publishAll held") { await publishGate.isHeld }
            #expect(await ana.engine.pendingAdmissionCount == 0, "pendingAdmissions must clear atomically before post-commit publishAll")
            let committedBeforeUndo = try await store.read { db in
                try db.int("SELECT count(*) FROM message WHERE client_id = ?", [clientID.bytes]) ?? 0
            }
            #expect(committedBeforeUndo == 1)

            // Undo Send during the held publish must take the normal durable-message DB path.
            unsendTask = Task {
                try await ana.engine.unsend(messageID: id, conversationID: dm)
            }
            try await eventually("normal undo path deleted committed message, attachment and outbox rows") {
                let counts = try? await store.read { db -> (Int64, Int64, Int64) in
                    let m = try db.int("SELECT count(*) FROM message WHERE client_id = ?", [clientID.bytes]) ?? -1
                    let o = try db.int("SELECT count(*) FROM outbox WHERE client_id = ?", [clientID.bytes]) ?? -1
                    let a = try db.int("SELECT count(*) FROM attachment") ?? -1
                    return (m, o, a)
                }
                return counts.map { $0.0 == 0 && $0.1 == 0 && $0.2 == 0 } ?? false
            }
        } catch {
            await publishGate.release()
            await ana.engine.setPublishHook(nil)
            unsendTask?.cancel()
            sendTask.cancel()
            await ana.probe.stop()
            await ben.probe.stop()
            throw error
        }

        await publishGate.release()
        if let unsendTask {
            try await within("unsend finishes after publish released") { try await unsendTask.value }
        }
        _ = try await within("send finishes after publish released") { await sendTask.value }
        await ana.engine.setPublishHook(nil)
        try await eventually("transfer pass checked store after kickTransfers") {
            let recovered = await ana.engine.transfersRecovered
            let pumpIdle = await ana.engine.publishPump == nil
            return recovered && pumpIdle
        }
        await store.barrier()

        #expect(await ana.engine.uploadTasks.isEmpty)
        #expect(await ana.engine.pendingAdmissionCount == 0)
        #expect(await item(id, on: ana, in: dm) == nil)
        #expect(await server.count("/v1/attachments") == attachmentsBefore)
        #expect(await server.count("POST /v1/bundles") == bundlesBefore)
        let outgoingFiles = (try? FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "Attachments/Outgoing").path)) ?? []
        #expect(outgoingFiles.isEmpty)

        try await ana.engine.closeForTest()
        await ana.probe.stop()
        await ben.probe.stop()
    }

    /// A2: cancelling a staged media send (Undo Send, local Delete, or engine-side cancellation)
    /// returns an explicit `.cancelled` outcome to `MessagesService` and removes the optimistic
    /// bubble so it never lingers across thread reloads.
    @MainActor @Test(.timeLimit(.minutes(2)))
    func cancellingStagedMediaSendRemovesOptimisticBubbleAfterReload() async throws {
        let pair = try await Pair.make()
        let picks = Picks()
        try await introduce(pair)
        let store = try #require(await pair.ana.engine.store)
        let service = MessagesService(backend: pair.ana.engine)
        try await eventually("service ready") { await MainActor.run { service.account.isReady } }
        let thread = service.thread(for: pair.conversation)
        try await eventually("thread loaded") { await MainActor.run { thread.isLoaded } }

        let attachmentsBefore = await pair.server.count("/v1/attachments")

        // 1. Undo Send via MessagesService while staging is held.
        do {
            let gate = StageGate()
            await pair.ana.engine.setStagingHook { await gate.hold() }
            let id = service.send(
                OutgoingMessage(text: "staged-unsend", attachments: [OutgoingAttachment(kind: .photo, file: picks.photo())]),
                in: pair.conversation
            )
            do {
                try await eventually("staging held for service unsend") { await gate.isHeld }
                let bubble = try #require(thread.message(id))
                try await within("service unsend during staging") {
                    try await service.unsend(bubble)
                }
            } catch {
                await gate.release()
                await pair.ana.engine.setStagingHook(nil)
                await pair.stop()
                throw error
            }
            await gate.release()
            await pair.ana.engine.setStagingHook(nil)
            try await eventually("staged unsend admission cleared") { await pair.ana.engine.pendingAdmissionCount == 0 }
            try await within("reload after service unsend") { _ = await thread.refresh() }
            #expect(thread.message(id) == nil)
            let clientID = try #require(ID16(uuidString: id))
            let rows = try await store.read { db in try db.int("SELECT count(*) FROM message WHERE client_id = ?", [clientID.bytes]) ?? -1 }
            #expect(rows == 0)
        }

        // 2. Local Delete via MessagesService while staging is held.
        do {
            let gate = StageGate()
            await pair.ana.engine.setStagingHook { await gate.hold() }
            let id = service.send(
                OutgoingMessage(text: "staged-delete", attachments: [OutgoingAttachment(kind: .photo, file: picks.photo())]),
                in: pair.conversation
            )
            do {
                try await eventually("staging held for service deleteLocally") { await gate.isHeld }
                let bubble = try #require(thread.message(id))
                service.deleteLocally(bubble)
                try await eventually("optimistic bubble dropped on local delete") {
                    await MainActor.run { thread.message(id) == nil }
                }
                try await eventually("local delete reached pending admission") {
                    await pair.ana.engine.cancelledPendingAdmissionCount == 1
                }
            } catch {
                await gate.release()
                await pair.ana.engine.setStagingHook(nil)
                await pair.stop()
                throw error
            }
            await gate.release()
            await pair.ana.engine.setStagingHook(nil)
            try await eventually("staged local delete admission cleared") { await pair.ana.engine.pendingAdmissionCount == 0 }
            try await within("reload after service deleteLocally") { _ = await thread.refresh() }
            #expect(thread.message(id) == nil)
            let clientID = try #require(ID16(uuidString: id))
            let rows = try await store.read { db in try db.int("SELECT count(*) FROM message WHERE client_id = ?", [clientID.bytes]) ?? -1 }
            #expect(rows == 0)
        }

        // 3. Direct engine cancel during staging: `MessagesService.save` receives `.cancelled` and drops the optimistic bubble.
        do {
            let gate = StageGate()
            await pair.ana.engine.setStagingHook { await gate.hold() }
            let id = service.send(
                OutgoingMessage(text: "staged-engine-cancel", attachments: [OutgoingAttachment(kind: .photo, file: picks.photo())]),
                in: pair.conversation
            )
            do {
                try await eventually("staging held for engine cancel") { await gate.isHeld }
                #expect(thread.message(id) != nil)
                try await within("engine unsend during staging") {
                    try await pair.ana.engine.unsend(messageID: id, conversationID: pair.conversation)
                }
            } catch {
                await gate.release()
                await pair.ana.engine.setStagingHook(nil)
                await pair.stop()
                throw error
            }
            await gate.release()
            await pair.ana.engine.setStagingHook(nil)
            try await eventually("save drops optimistic bubble on cancelled outcome") {
                await MainActor.run { thread.message(id) == nil }
            }
            try await within("reload after engine cancel") { _ = await thread.refresh() }
            #expect(thread.message(id) == nil)
            let clientID = try #require(ID16(uuidString: id))
            let rows = try await store.read { db in try db.int("SELECT count(*) FROM message WHERE client_id = ?", [clientID.bytes]) ?? -1 }
            #expect(rows == 0)
        }

        #expect(await pair.server.count("/v1/attachments") == attachmentsBefore)
        await pair.stop()
    }

    /// C5 / A6 (hole 6, design §5): replacing session A with B while A's detached download
    /// decryption is paused after hashing its encrypted source and before creating its
    /// destination never writes any file of A's into B's `Attachments` directory.
    @Test(.timeLimit(.minutes(2)))
    func replacingSessionDuringDecryptionWritesNothingIntoSuccessorsAttachments() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-c5-decrypt-replace-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FakeServer()
        let picks = Picks()

        let sender = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", cloud: InMemorySecretStore()
        )
        let phone = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", directory: directory, cloud: InMemorySecretStore()
        )
        try await sender.signUp(name: "cora", handle: "cora")
        try await phone.signUp(name: "ana", handle: "ana")
        await sender.engine.setActive(true)
        await phone.engine.setActive(true)
        try await eventually("both connected") {
            let s = await sender.probe.connection, p = await phone.probe.connection
            return s == .connected && p == .connected
        }

        let ana = try await sender.engine.lookUp(handle: "ana")
        let dm = try await sender.engine.openConversation(withAccount: ana.id)
        _ = await sender.send("hi", in: dm)
        try await eventually("Ana received intro") { await phone.texts(in: dm).contains("hi") }

        let decryptEntered = Flag()
        let decryptFinished = Flag()
        let decryptRelease = BlockingGate()
        await phone.engine.setDecryptBeforeCreateHook {
            decryptEntered.set()
            decryptRelease.wait()
        }
        await phone.engine.setDecryptAfterFinishForTest {
            decryptFinished.set()
        }

        _ = await send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: sender, in: dm)

        let attachmentsB: URL
        do {
            try await eventually("A's decryption paused before creating destination") { decryptEntered.isSet }

            // Replace A with B on the same folder while A's detached `openFile` holds the open
            // encrypted source and is poised right before creating its destination file.
            try await within("sign out A during decryption") {
                try await phone.engine.signOut()
                await phone.engine.leavingTask?.value
            }
            try await eventually("A signed out") { await phone.probe.account == .signedOut }

            await phone.engine.setDecryptBeforeCreateHook(nil)
            await phone.engine.setDecryptAfterFinishForTest(nil)

            try await within("sign up B in the same directory") {
                try await phone.signUp(name: "ben", handle: "ben")
            }
            attachmentsB = try #require(await phone.engine.attachmentsFolder())
            #expect(FileManager.default.fileExists(atPath: attachmentsB.path))
        } catch {
            decryptRelease.signal()
            await phone.engine.setDecryptBeforeCreateHook(nil)
            await phone.engine.setDecryptAfterFinishForTest(nil)
            await sender.engine.setActive(false)
            await phone.engine.setActive(false)
            await sender.probe.stop()
            await phone.probe.stop()
            throw error
        }

        // Release A's detached decryption now that B owns `Attachments/`.
        decryptRelease.signal()
        try await eventually("A's detached decryption finished") { decryptFinished.isSet }

        let topEntries = try FileManager.default.contentsOfDirectory(atPath: attachmentsB.path)
            .filter { $0 != "Outgoing" }
        let outgoingEntries = try FileManager.default.contentsOfDirectory(atPath: attachmentsB.appending(path: "Outgoing").path)
        #expect(topEntries.isEmpty, "A's decrypted file must never appear in B's Attachments: \(topEntries)")
        #expect(outgoingEntries.isEmpty, "B's Attachments/Outgoing must remain empty: \(outgoingEntries)")
        let storeB = try #require(await phone.engine.store)
        let attachmentRowsB = try await storeB.read { db in try db.int("SELECT count(*) FROM attachment") ?? -1 }
        #expect(attachmentRowsB == 0)

        try await phone.engine.closeForTest()
        await sender.engine.setActive(false)
        await sender.probe.stop()
        await phone.probe.stop()
    }

    // MARK: Review round 2 media, service, and transfer refusal fixes (C1/A1, C3/A3, C6)

    /// Helper: creates an owner + friend DM and joins a second phone for `"ana"` by scan so the
    /// joined phone holds a `.joined` local account key and join checkpoint, then quiets all loops.
    private func setupJoinedMediaPhone(
        directory: URL, on targetServer: FakeServer
    ) async throws -> (owner: TestDevice, ben: TestDevice, joined: TestDevice, account: ID16, dm: String, device: ID16, key: Bytes32) {
        let owner = await TestDevice.make(transport: targetServer, baseURL: Pair.base, secret: "x", cloud: InMemorySecretStore())
        let ben = await TestDevice.make(transport: targetServer, baseURL: Pair.base, secret: "x", cloud: InMemorySecretStore())
        try await owner.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await owner.engine.setActive(true)
        await ben.engine.setActive(true)
        try await eventually("owner and ben connected") {
            let a = await owner.probe.connection, b = await ben.probe.connection
            let syncs = await owner.engine.accountDataSyncs == 0
            let unreadDone = await owner.engine.photoCheckAt != nil
            return a == .connected && b == .connected && syncs && unreadDone
        }
        let benFriend = try await owner.engine.lookUp(handle: "ben")
        let dm = try await owner.engine.openConversation(withAccount: benFriend.id)
        _ = await owner.send("intro", in: dm)
        try await eventually("ben has intro") { await ben.texts(in: dm).contains("intro") }
        await owner.engine.reportJoinCapable()
        try await owner.engine.closeForTest()

        let joined = await TestDevice.make(
            transport: targetServer, baseURL: Pair.base, secret: "x", directory: directory,
            cloud: InMemorySecretStore(), keyWait: 0.1
        )
        try await joined.engine.signInForDevelopment(name: "ana")
        try await eventually("joined asks for key") { await joined.probe.setupStep == .keyMissing }
        await joined.engine.startJoinCode(isPad: false)
        try await eventually("join code shown") {
            if case .code = await joined.probe.joinCode { true } else { false }
        }
        guard case .code(let text, _, _) = await joined.probe.joinCode else {
            throw TimedOut(what: "join code shown")
        }
        let request = try await within("inspect join") { try await owner.engine.inspectJoin(text: text) }
        #expect(try await within("allow join") { try await owner.engine.allowJoin(request) } == .done)
        try await eventually("joined ready") { await joined.probe.account.isReady }

        await joined.engine.setActive(true)
        try await eventually("joined connected") { await joined.probe.connection == .connected }
        _ = await ben.send("sync-dm", in: dm)
        try await eventually("joined has dm") { await joined.texts(in: dm).contains("sync-dm") }

        let account = try #require(ID16(uuidString: await joined.accountID))
        let joinedDevice = try #require(await joined.engine.own?.device)
        let joinedKey = try #require(try joined.secrets.localAccountKey(account)?.key.publicKey)
        #expect(try joined.secrets.localAccountKey(account)?.provenance == .joined)
        let joinedSession = await joined.engine.session
        #expect(joinedSession?.joinCheckpointKey == joinedKey.hex)
        return (owner, ben, joined, account, dm, joinedDevice, joinedKey)
    }

    /// C1 / A1: pausing inside the admission DB transaction AFTER `claimCommit()` transitions the
    /// ownership object to `.committing` forces Undo Send onto the normal serialized durable-message
    /// path, never returning `.cancelled` for a committed row and leaving nothing sendable on disk.
    @Test(.timeLimit(.minutes(2)))
    func cancelAfterMediaAdmissionClaimUsesDurableUndoPath() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-c1-after-claim-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FakeServer()
        let picks = Picks()

        let ana = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", directory: directory, cloud: InMemorySecretStore()
        )
        let ben = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", cloud: InMemorySecretStore()
        )
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        try await eventually("both connected") {
            let a = await ana.probe.connection, b = await ben.probe.connection
            return a == .connected && b == .connected
        }
        let friend = try await ana.engine.lookUp(handle: "ben")
        let dm = try await ana.engine.openConversation(withAccount: friend.id)
        _ = await ana.send("hi", in: dm)
        try await eventually("Ben has intro") { await ben.texts(in: dm).contains("hi") }
        try await ana.engine.closeForTest()
        try await ben.engine.closeForTest()
        try await eventually("publish pump idle") { await ana.engine.publishPump == nil }

        let afterClaimEntered = Flag()
        let afterClaimRelease = BlockingGate()
        let durableUndoEntered = Flag()
        await ana.engine.setAdmissionWriteAfterClaimForTest {
            afterClaimEntered.set()
            afterClaimRelease.wait()
        }
        await ana.engine.setDurableCancelSubmittedForTest {
            durableUndoEntered.set()
        }

        let id = Identifiers.makeClientID(nowMs: await ana.engine.nowMs).uuidString
        let clientID = try #require(ID16(uuidString: id))
        let photo = OutgoingAttachment(kind: .photo, file: picks.photo())
        let attachmentsBefore = await server.count("/v1/attachments")
        let bundlesBefore = await server.count("POST /v1/bundles")
        let store = try #require(await ana.engine.store)

        let sendTask = Task {
            await ana.engine.sendOutcome(
                OutgoingMessage(text: "after-claim", attachments: [photo]),
                id: id, sentAt: Date(), conversationID: dm
            )
        }
        let unsendFinished = Flag()
        var unsendTask: Task<Bool, any Error>?

        do {
            try await eventually("admission transaction paused after claimCommit") { afterClaimEntered.isSet }
            unsendTask = Task {
                let ok = try await ana.engine.unsendOutcome(messageID: id, conversationID: dm)
                unsendFinished.set()
                return ok
            }
            // Undo must NOT complete via in-memory cancel once commit is claimed; wait for the
            // explicit hook proving it entered SQLite's serialized durable committed-message path.
            try await eventually("Undo entered durable path after claimCommit") { durableUndoEntered.isSet }
            #expect(!unsendFinished.isSet, "Undo after claimCommit must take the serialized durable path")
        } catch {
            afterClaimRelease.signal()
            await ana.engine.setAdmissionWriteAfterClaimForTest(nil)
            await ana.engine.setDurableCancelSubmittedForTest(nil)
            unsendTask?.cancel()
            sendTask.cancel()
            await ana.probe.stop()
            await ben.probe.stop()
            throw error
        }

        afterClaimRelease.signal()
        let pendingUnsend = try #require(unsendTask)
        let undone = try await within("durable undo completes after commit") { try await pendingUnsend.value }
        let outcome = try await within("send settles after commit") { await sendTask.value }
        await ana.engine.setAdmissionWriteAfterClaimForTest(nil)
        await ana.engine.setDurableCancelSubmittedForTest(nil)

        #expect(undone == true)
        #expect(outcome == .stored, "committed admission must never return .cancelled")
        await store.barrier()
        try await eventually("publish pump idle after durable undo") { await ana.engine.publishPump == nil }

        #expect(await ana.engine.pendingAdmissionCount == 0)
        #expect(await ana.engine.uploadTasks.isEmpty)
        #expect(await ana.engine.transferShown.isEmpty)
        #expect(await item(id, on: ana, in: dm) == nil)
        #expect(await server.count("/v1/attachments") == attachmentsBefore)
        #expect(await server.count("POST /v1/bundles") == bundlesBefore)
        let outgoingFiles = (try? FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "Attachments/Outgoing").path)) ?? []
        #expect(outgoingFiles.isEmpty)

        try await ana.engine.closeForTest()
        await ana.probe.stop()
        await ben.probe.stop()

        let reopened = try MessagesStore.open(directory: directory)
        defer { reopened.close() }
        let rows = try await reopened.read { db -> (Int64, Int64, Int64) in
            let m = try db.int("SELECT count(*) FROM message WHERE client_id = ?", [clientID.bytes]) ?? -1
            let o = try db.int("SELECT count(*) FROM outbox WHERE client_id = ?", [clientID.bytes]) ?? -1
            let a = try db.int("SELECT count(*) FROM attachment") ?? -1
            return (m, o, a)
        }
        #expect(rows.0 == 0 && rows.1 == 0 && rows.2 == 0)
    }

    /// C1 / A1: cancelling inside the transaction BEFORE `claimCommit()` rolls back the transaction
    /// with no compensating write; reopening the store and booting a fresh engine leaves zero rows
    /// and cannot send anything.
    @Test(.timeLimit(.minutes(2)))
    func cancelBeforeMediaAdmissionClaimRollsBackAndCannotSendAfterReopen() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-c1-before-claim-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FakeServer()
        let picks = Picks()
        let anaSecrets = InMemorySecretStore()
        let anaCloud = InMemorySecretStore()

        let ana = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: anaSecrets, directory: directory, cloud: anaCloud
        )
        let ben = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", cloud: InMemorySecretStore()
        )
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        try await eventually("both connected") {
            let a = await ana.probe.connection, b = await ben.probe.connection
            return a == .connected && b == .connected
        }
        let friend = try await ana.engine.lookUp(handle: "ben")
        let dm = try await ana.engine.openConversation(withAccount: friend.id)
        _ = await ana.send("hi", in: dm)
        try await eventually("Ben has intro") { await ben.texts(in: dm).contains("hi") }
        try await ana.engine.closeForTest()
        try await ben.engine.closeForTest()

        let beforeClaimEntered = Flag()
        let beforeClaimRelease = BlockingGate()
        await ana.engine.setAdmissionWriteBeforeClaimForTest {
            beforeClaimEntered.set()
            beforeClaimRelease.wait()
        }

        let id = Identifiers.makeClientID(nowMs: await ana.engine.nowMs).uuidString
        let clientID = try #require(ID16(uuidString: id))
        let photo = OutgoingAttachment(kind: .photo, file: picks.photo())
        let attachmentsBefore = await server.count("/v1/attachments")
        let bundlesBefore = await server.count("POST /v1/bundles")

        let sendTask = Task {
            await ana.engine.sendOutcome(
                OutgoingMessage(text: "before-claim", attachments: [photo]),
                id: id, sentAt: Date(), conversationID: dm
            )
        }

        do {
            try await eventually("admission transaction paused right before claimCommit") { beforeClaimEntered.isSet }
            let cancelled = try await within("cancel before claimCommit wins immediately") {
                try await ana.engine.unsendOutcome(messageID: id, conversationID: dm)
            }
            #expect(cancelled == true)
        } catch {
            beforeClaimRelease.signal()
            await ana.engine.setAdmissionWriteBeforeClaimForTest(nil)
            sendTask.cancel()
            await ana.probe.stop()
            await ben.probe.stop()
            throw error
        }

        beforeClaimRelease.signal()
        let outcome = try await within("rolled back admission returns .cancelled") { await sendTask.value }
        await ana.engine.setAdmissionWriteBeforeClaimForTest(nil)
        #expect(outcome == .cancelled)
        #expect(await ana.engine.pendingAdmissionCount == 0)

        try await ana.engine.closeForTest()
        await ana.probe.stop()

        // Reopen the SQLite store directly: nothing was ever committed.
        do {
            let direct = try MessagesStore.open(directory: directory)
            defer { direct.close() }
            let rows = try await direct.read { db -> (Int64, Int64, Int64) in
                let m = try db.int("SELECT count(*) FROM message WHERE client_id = ?", [clientID.bytes]) ?? -1
                let o = try db.int("SELECT count(*) FROM outbox WHERE client_id = ?", [clientID.bytes]) ?? -1
                let a = try db.int("SELECT count(*) FROM attachment") ?? -1
                return (m, o, a)
            }
            #expect(rows.0 == 0 && rows.1 == 0 && rows.2 == 0)
        }

        // Reopen a fresh engine on the same folder and activate it: nothing can send.
        let reopened = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: anaSecrets, directory: directory, cloud: anaCloud
        )
        await reopened.engine.setActive(true)
        try await eventually("reopened engine connected and recovered transfers") {
            let connected = await reopened.probe.connection == .connected
            let recovered = await reopened.engine.transfersRecovered
            return connected && recovered
        }
        #expect(await item(id, on: reopened, in: dm) == nil)
        #expect(await server.count("/v1/attachments") == attachmentsBefore)
        #expect(await server.count("POST /v1/bundles") == bundlesBefore)
        let outgoingFiles = (try? FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "Attachments/Outgoing").path)) ?? []
        #expect(outgoingFiles.isEmpty)

        try await reopened.engine.closeForTest()
        await reopened.probe.stop()
        await ben.probe.stop()
    }

    /// C3 / A3 (hole 1): on a scan-joined phone, when attachment reserve, finalize, or download is
    /// individually the first and only request to receive `401 session_invalid` (`device_removed`),
    /// the joined key is revoked, the join checkpoint is dropped, transfers stop without permanent
    /// failure, and a same-account sign-in does not reuse the joined key. Signed bucket URL 401
    /// responses are kept separate and never end the session or revoke the joined key.
    @Test(.timeLimit(.minutes(2)))
    func joinedPhoneRevokesKeyOnAttachmentReserveFinalizeAndDownloadDeviceRemoved() async throws {
        let picks = Picks()

        // 1. Reserve (`POST /v1/attachments`) is the first request to receive `device_removed`.
        do {
            let directory = FileManager.default.temporaryDirectory.appending(path: "plain-c3-reserve-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let phaseServer = FakeServer()
            let (owner, ben, joined, account, dm, joinedDevice, joinedKey) = try await setupJoinedMediaPhone(directory: directory, on: phaseServer)
            try await joined.engine.closeForTest()
            try await ben.engine.closeForTest()

            await phaseServer.hold("POST /v1/attachments")
            let sentID = await send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: joined, in: dm)
            let sentClient = try #require(ID16(uuidString: sentID))
            let requestsAtHold: Int
            let enrollsBefore: Int
            do {
                try await eventually("reserve request held") { await phaseServer.waitingCount("POST /v1/attachments") == 1 }
                requestsAtHold = await phaseServer.requests.count
                enrollsBefore = await phaseServer.exact("POST /v1/devices")
                await phaseServer.endSessions(of: [joinedDevice], except: nil, reason: "device_removed")
            } catch {
                await phaseServer.release("POST /v1/attachments")
                await owner.probe.stop(); await ben.probe.stop(); await joined.probe.stop()
                throw error
            }
            await phaseServer.release("POST /v1/attachments")

            try await eventually("reserve 401 ends joined session and stops upload") {
                let ended = await joined.probe.account == .signInAgain
                let idle = await joined.engine.uploadTasks.isEmpty
                return ended && idle
            }
            #expect(await phaseServer.requests.count == requestsAtHold, "reserve must be the sole request after device_removed")
            #expect(await joined.engine.endNotice == .removed)
            #expect(await joined.probe.sessionEnd == .removed)
            #expect(try joined.secrets.read(.localAccountKey(account)) == nil)
            let reserveSession = await joined.engine.session
            #expect(reserveSession?.joinCheckpointVersion == nil)
            #expect(reserveSession?.joinCheckpointHash == nil)
            #expect(reserveSession?.joinCheckpointKey == nil)
            #expect(reserveSession?.joinRevoked == joinedKey.hex)
            #expect(await joined.engine.holdsJoinedKey() == false)
            let outboxStore = try #require(await joined.engine.store)
            let outboxState = try await outboxStore.read { db in
                try db.int("SELECT state FROM outbox WHERE client_id = ?", [sentClient.bytes])
            }
            #expect(outboxState == 6, "session retirement must stop upload without marking permanent failure")

            try await within("same-account sign-in after reserve device_removed") {
                try await joined.engine.signInForDevelopment(name: "ana")
            }
            try await eventually("asks for key instead of reusing joined key") {
                await joined.probe.setupStep == .keyMissing
            }
            #expect(await phaseServer.exact("POST /v1/devices") == enrollsBefore)
            #expect(await !joined.engine.accountState.isReady)

            try await joined.engine.closeForTest()
            await owner.probe.stop(); await ben.probe.stop(); await joined.probe.stop()
        }

        // 2. Finalize (`POST /v1/attachments/{id}/finalize`) is the first request to receive `device_removed`.
        do {
            let directory = FileManager.default.temporaryDirectory.appending(path: "plain-c3-finalize-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let phaseServer = FakeServer()
            let (owner, ben, joined, account, dm, joinedDevice, joinedKey) = try await setupJoinedMediaPhone(directory: directory, on: phaseServer)
            try await joined.engine.closeForTest()
            try await ben.engine.closeForTest()

            await phaseServer.hold("/finalize")
            let sentID = await send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: joined, in: dm)
            let sentClient = try #require(ID16(uuidString: sentID))
            let requestsAtHold: Int
            let enrollsBefore: Int
            do {
                try await eventually("finalize request held") { await phaseServer.waitingCount("/finalize") == 1 }
                requestsAtHold = await phaseServer.requests.count
                enrollsBefore = await phaseServer.exact("POST /v1/devices")
                await phaseServer.endSessions(of: [joinedDevice], except: nil, reason: "device_removed")
            } catch {
                await phaseServer.release("/finalize")
                await owner.probe.stop(); await ben.probe.stop(); await joined.probe.stop()
                throw error
            }
            await phaseServer.release("/finalize")

            try await eventually("finalize 401 ends joined session and stops upload") {
                let ended = await joined.probe.account == .signInAgain
                let idle = await joined.engine.uploadTasks.isEmpty
                return ended && idle
            }
            #expect(await phaseServer.requests.count == requestsAtHold, "finalize must be the sole request after device_removed")
            #expect(await joined.engine.endNotice == .removed)
            #expect(await joined.probe.sessionEnd == .removed)
            #expect(try joined.secrets.read(.localAccountKey(account)) == nil)
            let finalizeSession = await joined.engine.session
            #expect(finalizeSession?.joinCheckpointVersion == nil)
            #expect(finalizeSession?.joinCheckpointHash == nil)
            #expect(finalizeSession?.joinCheckpointKey == nil)
            #expect(finalizeSession?.joinRevoked == joinedKey.hex)
            #expect(await joined.engine.holdsJoinedKey() == false)
            let outboxStore = try #require(await joined.engine.store)
            let outboxState = try await outboxStore.read { db in
                try db.int("SELECT state FROM outbox WHERE client_id = ?", [sentClient.bytes])
            }
            #expect(outboxState == 6, "session retirement must stop upload without marking permanent failure")

            try await within("same-account sign-in after finalize device_removed") {
                try await joined.engine.signInForDevelopment(name: "ana")
            }
            try await eventually("asks for key instead of reusing joined key") {
                await joined.probe.setupStep == .keyMissing
            }
            #expect(await phaseServer.exact("POST /v1/devices") == enrollsBefore)
            #expect(await !joined.engine.accountState.isReady)

            try await joined.engine.closeForTest()
            await owner.probe.stop(); await ben.probe.stop(); await joined.probe.stop()
        }

        // 3. Download (`GET /v1/attachments/{id}`) is the first request to receive `device_removed`.
        do {
            let directory = FileManager.default.temporaryDirectory.appending(path: "plain-c3-download-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let phaseServer = FakeServer()
            let (owner, ben, joined, account, dm, joinedDevice, joinedKey) = try await setupJoinedMediaPhone(directory: directory, on: phaseServer)
            let docID = await send(
                [OutgoingAttachment(kind: .file, file: picks.file("report.pdf", bytes: 4096), name: "report.pdf")],
                from: ben, in: dm
            )
            try await eventually("joined received remote file") {
                Self.file(await self.item(docID, on: joined, in: dm))?.state == .remote
            }
            try await joined.engine.closeForTest()
            try await ben.engine.closeForTest()

            await phaseServer.hold("GET /v1/attachments/")
            await joined.engine.loadAttachment(messageID: docID, index: 0, conversationID: dm)
            let requestsAtHold: Int
            let enrollsBefore: Int
            do {
                try await eventually("download API request held") { await phaseServer.waitingCount("GET /v1/attachments/") == 1 }
                requestsAtHold = await phaseServer.requests.count
                enrollsBefore = await phaseServer.exact("POST /v1/devices")
                await phaseServer.endSessions(of: [joinedDevice], except: nil, reason: "device_removed")
            } catch {
                await phaseServer.release("GET /v1/attachments/")
                await owner.probe.stop(); await ben.probe.stop(); await joined.probe.stop()
                throw error
            }
            await phaseServer.release("GET /v1/attachments/")

            try await eventually("download 401 ends joined session and stops load") {
                let ended = await joined.probe.account == .signInAgain
                let idle = await joined.engine.loadTasks.isEmpty
                return ended && idle
            }
            #expect(await phaseServer.requests.count == requestsAtHold, "download must be the sole request after device_removed")
            #expect(await joined.engine.endNotice == .removed)
            #expect(await joined.probe.sessionEnd == .removed)
            #expect(try joined.secrets.read(.localAccountKey(account)) == nil)
            let downloadSession = await joined.engine.session
            #expect(downloadSession?.joinCheckpointVersion == nil)
            #expect(downloadSession?.joinCheckpointHash == nil)
            #expect(downloadSession?.joinCheckpointKey == nil)
            #expect(downloadSession?.joinRevoked == joinedKey.hex)
            #expect(await joined.engine.holdsJoinedKey() == false)
            let docClient = try #require(ID16(uuidString: docID))
            let downloadStore = try #require(await joined.engine.store)
            let attachmentState = try await downloadStore.read { db in
                try db.int("SELECT a.state FROM attachment a JOIN message m ON m.id = a.message_id WHERE m.client_id = ?", [docClient.bytes])
            }
            #expect(attachmentState != StoredAttachmentState.failed.rawValue, "session retirement must not mark attachment permanently failed")

            try await within("same-account sign-in after download device_removed") {
                try await joined.engine.signInForDevelopment(name: "ana")
            }
            try await eventually("asks for key instead of reusing joined key") {
                await joined.probe.setupStep == .keyMissing
            }
            #expect(await phaseServer.exact("POST /v1/devices") == enrollsBefore)
            #expect(await !joined.engine.accountState.isReady)

            try await joined.engine.closeForTest()
            await owner.probe.stop(); await ben.probe.stop(); await joined.probe.stop()
        }

        // 4. Signed object-storage URL 401 responses (bucket PUT & GET) are NEVER session refusals.
        do {
            let directory = FileManager.default.temporaryDirectory.appending(path: "plain-c3-bucket401-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let phaseServer = FakeServer()
            let (owner, ben, joined, account, dm, _, joinedKey) = try await setupJoinedMediaPhone(directory: directory, on: phaseServer)
            let docID = await send(
                [OutgoingAttachment(kind: .file, file: picks.file("bucket.pdf", bytes: 4096), name: "bucket.pdf")],
                from: ben, in: dm
            )
            try await eventually("joined received remote file for bucket check") {
                Self.file(await self.item(docID, on: joined, in: dm))?.state == .remote
            }
            try await joined.engine.closeForTest()
            try await ben.engine.closeForTest()

            // Bucket PUT 401: upload fails locally, session and joined key stay intact.
            await phaseServer.refuse("PUT /bucket/", times: 1, status: 401, code: "session_invalid")
            let upID = await send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: joined, in: dm)
            try await eventually("bucket PUT 401 fails upload locally") {
                await self.item(upID, on: joined, in: dm)?.delivery == .failed
            }
            #expect(await joined.engine.accountState.isReady)
            #expect(await joined.probe.account.isReady)
            #expect(await joined.engine.endNotice == nil)
            #expect(try joined.secrets.localAccountKey(account)?.provenance == .joined)
            let putSession = await joined.engine.session
            #expect(putSession?.joinCheckpointKey == joinedKey.hex)
            #expect(putSession?.joinRevoked == nil)

            // Bucket GET 401: download fails locally, session and joined key stay intact.
            await phaseServer.refuse("GET /bucket/", times: 1, status: 401, code: "session_invalid")
            await joined.engine.loadAttachment(messageID: docID, index: 0, conversationID: dm)
            try await eventually("bucket GET 401 marks attachment unavailable locally") {
                Self.file(await self.item(docID, on: joined, in: dm))?.state == .unavailable
            }
            #expect(await joined.engine.accountState.isReady)
            #expect(await joined.probe.account.isReady)
            #expect(await joined.engine.endNotice == nil)
            #expect(try joined.secrets.localAccountKey(account)?.provenance == .joined)
            let getSession = await joined.engine.session
            #expect(getSession?.joinCheckpointKey == joinedKey.hex)
            #expect(getSession?.joinRevoked == nil)

            try await joined.engine.closeForTest()
            await owner.probe.stop(); await ben.probe.stop(); await joined.probe.stop()
        }
    }

    /// C6: deleting an optimistic send while its initial conversation or draft read is held cancels
    /// the synchronously registered admission so nothing is sent, and `MessagesService` removes the
    /// bubble only after backend confirmation. When a send fails without confirmed deletion, the
    /// bubble remains and `markUnsaved` transitions it to `.failed` so Retry works.
    @MainActor @Test(.timeLimit(.minutes(2)))
    func deleteWhileInitialConversationOrDraftReadIsHeldCancelsAndOnlyRemovesBubbleAfterBackendConfirms() async throws {
        let pair = try await Pair.make()
        let picks = Picks()
        try await introduce(pair)
        let store = try #require(await pair.ana.engine.store)
        let service = MessagesService(backend: pair.ana.engine)
        try await eventually("service ready") { await MainActor.run { service.account.isReady } }
        let thread = service.thread(for: pair.conversation)
        try await eventually("thread loaded") { await MainActor.run { thread.isLoaded } }

        let attachmentsBefore = await pair.server.count("/v1/attachments")
        let bundlesBefore = await pair.server.count("POST /v1/bundles")

        // 1. Delete while the initial conversation read (`sendOutcome`) is held.
        do {
            let convGate = StageGate()
            await pair.ana.engine.setSendReadHookForTest { stage in
                if stage == .conversation { await convGate.hold() }
            }
            let id = service.send(
                OutgoingMessage(text: "held-conv-read", attachments: [OutgoingAttachment(kind: .photo, file: picks.photo())]),
                in: pair.conversation
            )
            do {
                try await eventually("initial conversation read held") { await convGate.isHeld }
                #expect(await pair.ana.engine.pendingAdmissionCount == 1, "admission must register synchronously before initial conversation read")
                let bubble = try #require(thread.message(id))
                service.deleteLocally(bubble)
                // Must NOT drop the bubble synchronously before backend confirmation (C6).
                #expect(thread.message(id) != nil, "bubble must stay until backend confirms deletion/cancellation")
                try await eventually("backend confirms cancellation and drops bubble") {
                    let cancelled = await pair.ana.engine.cancelledPendingAdmissionCount == 1
                    let gone = await MainActor.run { thread.message(id) == nil }
                    return cancelled && gone
                }
            } catch {
                await convGate.release()
                await pair.ana.engine.setSendReadHookForTest(nil)
                await pair.stop()
                throw error
            }
            await convGate.release()
            await pair.ana.engine.setSendReadHookForTest(nil)
            try await eventually("conversation-read admission cleared") { await pair.ana.engine.pendingAdmissionCount == 0 }
            try await within("refresh after conversation-read cancel") { _ = await thread.refresh() }
            #expect(thread.message(id) == nil)
            let clientID = try #require(ID16(uuidString: id))
            let rows = try await store.read { db -> (Int64, Int64, Int64) in
                let m = try db.int("SELECT count(*) FROM message WHERE client_id = ?", [clientID.bytes]) ?? -1
                let o = try db.int("SELECT count(*) FROM outbox WHERE client_id = ?", [clientID.bytes]) ?? -1
                let a = try db.int("SELECT count(*) FROM attachment") ?? -1
                return (m, o, a)
            }
            #expect(rows.0 == 0 && rows.1 == 0 && rows.2 == 0)
        }

        // 2. Delete while the initial draft read (`storeMedia`) is held.
        do {
            let draftGate = StageGate()
            await pair.ana.engine.setSendReadHookForTest { stage in
                if stage == .draft { await draftGate.hold() }
            }
            let id = service.send(
                OutgoingMessage(text: "held-draft-read", attachments: [OutgoingAttachment(kind: .photo, file: picks.photo())]),
                in: pair.conversation
            )
            do {
                try await eventually("initial draft read held") { await draftGate.isHeld }
                #expect(await pair.ana.engine.pendingAdmissionCount == 1)
                let bubble = try #require(thread.message(id))
                service.deleteLocally(bubble)
                #expect(thread.message(id) != nil, "bubble must stay until backend confirms deletion/cancellation")
                try await eventually("backend confirms cancellation during draft read and drops bubble") {
                    let cancelled = await pair.ana.engine.cancelledPendingAdmissionCount == 1
                    let gone = await MainActor.run { thread.message(id) == nil }
                    return cancelled && gone
                }
            } catch {
                await draftGate.release()
                await pair.ana.engine.setSendReadHookForTest(nil)
                await pair.stop()
                throw error
            }
            await draftGate.release()
            await pair.ana.engine.setSendReadHookForTest(nil)
            try await eventually("draft-read admission cleared") { await pair.ana.engine.pendingAdmissionCount == 0 }
            try await within("refresh after draft-read cancel") { _ = await thread.refresh() }
            #expect(thread.message(id) == nil)
            let clientID = try #require(ID16(uuidString: id))
            let rows = try await store.read { db -> (Int64, Int64, Int64) in
                let m = try db.int("SELECT count(*) FROM message WHERE client_id = ?", [clientID.bytes]) ?? -1
                let o = try db.int("SELECT count(*) FROM outbox WHERE client_id = ?", [clientID.bytes]) ?? -1
                let a = try db.int("SELECT count(*) FROM attachment") ?? -1
                return (m, o, a)
            }
            #expect(rows.0 == 0 && rows.1 == 0 && rows.2 == 0)
        }

        #expect(await pair.server.count("/v1/attachments") == attachmentsBefore)
        #expect(await pair.server.count("POST /v1/bundles") == bundlesBefore)

        // 3. When a send fails after commit claim (so durable delete finds no row and returns false),
        // the bubble is NOT removed and `markUnsaved` marks it `.failed` so Retry delivers it.
        do {
            let afterClaimEntered = Flag()
            let afterClaimRelease = BlockingGate()
            let durableDeleteEntered = Flag()
            let baseDir = (await pair.ana.engine.store?.directory) ?? pair.ana.engine.scratchFolder
            let scratchRoot = baseDir.appending(path: "scratch")
            await pair.ana.engine.setAdmissionWriteAfterClaimForTest {
                afterClaimEntered.set()
                afterClaimRelease.wait()
                // Remove staged files right before `moveItem` so the admission transaction fails
                // and rolls back after `claimCommit()`.
                if let dirs = try? FileManager.default.contentsOfDirectory(atPath: scratchRoot.path) {
                    for name in dirs where name.hasPrefix("staging-") {
                        let folder = scratchRoot.appending(path: name)
                        for file in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
                            try? FileManager.default.removeItem(at: folder.appending(path: file))
                        }
                    }
                }
            }
            await pair.ana.engine.setDurableCancelSubmittedForTest {
                durableDeleteEntered.set()
            }
            let id = service.send(
                OutgoingMessage(text: "retry-after-fail", attachments: [OutgoingAttachment(kind: .photo, file: picks.photo())]),
                in: pair.conversation
            )
            do {
                try await eventually("admission paused after claim for failure test") { afterClaimEntered.isSet }
                let bubble = try #require(thread.message(id))
                service.deleteLocally(bubble)
                // Wait for the explicit hook proving Delete rejected in-memory cancel and entered
                // the serialized durable delete path behind the held admission transaction.
                try await eventually("Delete entered durable path after claimCommit") { durableDeleteEntered.isSet }
                #expect(thread.message(id) != nil, "bubble must stay until backend confirms deletion")
            } catch {
                afterClaimRelease.signal()
                await pair.ana.engine.setAdmissionWriteAfterClaimForTest(nil)
                await pair.ana.engine.setDurableCancelSubmittedForTest(nil)
                await pair.stop()
                throw error
            }
            afterClaimRelease.signal()
            await pair.ana.engine.setAdmissionWriteAfterClaimForTest(nil)
            await pair.ana.engine.setDurableCancelSubmittedForTest(nil)

            // Durable delete sees no committed row (returns false), so bubble stays and `markUnsaved`
            // marks it `.failed`; Retry then delivers it cleanly.
            try await eventually("failed send bubble marked .failed via markUnsaved") {
                await MainActor.run { thread.message(id)?.delivery == .failed }
            }
            let failedBubble = try #require(thread.message(id))
            service.retry(failedBubble)
            try await eventually("retried photo arrives on Ben") {
                Self.media(await self.item(id, on: pair.ben, in: pair.conversation)).first?.state == .ready
            }
        }

        await pair.stop()
    }

    /// A6: `boot()` waits for boot COMPLETION (distinct from the `booted` started flag) before
    /// the store path runs, while `sendOutcome` registers its pending admission synchronously
    /// before awaiting that boot barrier so Delete/Undo cancels cleanly during boot.
    @Test(.timeLimit(.minutes(2)))
    func sendWaitsForInProgressBootCompletionAndRegistersAdmissionBeforeBootBarrier() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-a6-boot-barrier-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FakeServer()
        let anaSecrets = InMemorySecretStore()
        let anaCloud = InMemorySecretStore()

        let ana = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: anaSecrets, directory: directory, cloud: anaCloud
        )
        let ben = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", cloud: InMemorySecretStore()
        )
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        try await eventually("both connected") {
            let a = await ana.probe.connection, b = await ben.probe.connection
            return a == .connected && b == .connected
        }
        let friend = try await ana.engine.lookUp(handle: "ben")
        let dm = try await ana.engine.openConversation(withAccount: friend.id)
        _ = await ana.send("hi", in: dm)
        try await eventually("Ben has intro") { await ben.texts(in: dm).contains("hi") }
        let persistedSecrets = ana.secrets
        try await ana.engine.closeForTest()
        try await ben.engine.closeForTest()
        await ana.probe.stop()
        await ben.probe.stop()

        let cold = MessagesEngine(MessagesEngineConfiguration(
            server: .dev, baseURL: Pair.base, directory: directory,
            clientHeader: "ios/1/\(MessagesRules.protocolVersion)",
            secrets: persistedSecrets, transport: server, devAuthSecret: "x"
        ))
        let bootGate = StageGate()
        await cold.setBootBeforeStoreOpenHookForTest { await bootGate.hold() }

        let bootTask = Task { await cold.boot() }
        let nowMs = await cold.nowMs
        let keepID = Identifiers.makeClientID(nowMs: nowMs).uuidString
        let cancelID = Identifiers.makeClientID(nowMs: nowMs + 1).uuidString
        let keepClient = try #require(ID16(uuidString: keepID))
        let cancelClient = try #require(ID16(uuidString: cancelID))

        var keepSendTask: Task<SendStoreOutcome, Never>?
        var cancelSendTask: Task<SendStoreOutcome, Never>?

        do {
            try await eventually("boot paused after booted flag and before store open") { await bootGate.isHeld }
            #expect(await cold.booted == true)
            #expect(await cold.store == nil)

            keepSendTask = Task {
                await cold.sendOutcome(OutgoingMessage(text: "after-boot"), id: keepID, sentAt: Date(), conversationID: dm)
            }
            cancelSendTask = Task {
                await cold.sendOutcome(OutgoingMessage(text: "cancel-during-boot"), id: cancelID, sentAt: Date(), conversationID: dm)
            }
            try await eventually("both sends registered admissions synchronously before boot barrier") {
                await cold.pendingAdmissionCount == 2
            }
            #expect(await cold.store == nil, "sends must still wait on boot completion before opening the store")

            let cancelled = try await within("delete cancels send awaiting boot completion") {
                await cold.deleteLocallyOutcome(messageID: cancelID, conversationID: dm)
            }
            #expect(cancelled == true)
            #expect(await cold.cancelledPendingAdmissionCount == 1)
        } catch {
            await bootGate.release()
            await cold.setBootBeforeStoreOpenHookForTest(nil)
            keepSendTask?.cancel()
            cancelSendTask?.cancel()
            await bootTask.value
            try? await cold.closeForTest()
            throw error
        }

        await bootGate.release()
        await cold.setBootBeforeStoreOpenHookForTest(nil)
        try await within("boot completes") { await bootTask.value }
        let pendingKeep = try #require(keepSendTask)
        let pendingCancel = try #require(cancelSendTask)
        let keepOutcome = try await within("kept send completes after boot") {
            await pendingKeep.value
        }
        let cancelOutcome = try await within("cancelled send exits after boot") {
            await pendingCancel.value
        }

        #expect(keepOutcome == .stored)
        #expect(cancelOutcome == .cancelled)
        #expect(await cold.pendingAdmissionCount == 0)

        let store = try #require(await cold.store)
        let counts = try await store.read { db -> (Int64, Int64, Int64, Int64) in
            let km = try db.int("SELECT count(*) FROM message WHERE client_id = ?", [keepClient.bytes]) ?? -1
            let ko = try db.int("SELECT count(*) FROM outbox WHERE client_id = ?", [keepClient.bytes]) ?? -1
            let cm = try db.int("SELECT count(*) FROM message WHERE client_id = ?", [cancelClient.bytes]) ?? -1
            let co = try db.int("SELECT count(*) FROM outbox WHERE client_id = ?", [cancelClient.bytes]) ?? -1
            return (km, ko, cm, co)
        }
        #expect(counts.0 == 1 && counts.1 == 1)
        #expect(counts.2 == 0 && counts.3 == 0)

        try await cold.closeForTest()
    }

    // MARK: Pinned regression tests for review rounds 1-3 remaining subcases (R1-C5/A6, R2-C1/A1, R2-A-minor/R3-C7)

    /// R1-C5 / R1-A6 (detached media preparation): replacing session A with B while A's detached
    /// `MediaPreparer.preparePhoto` is paused after decoding pixels and before creating its output
    /// file writes ONLY into A's per-session staging folder — never into B's `Attachments/Outgoing/`
    /// (checked both right after `CGImageDestinationFinalize`, before post-prepare cleanup runs, and
    /// after A's upload task finishes).
    @Test(.timeLimit(.minutes(2)))
    func replacingSessionDuringPreparationWritesNothingIntoSuccessorsAttachments() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-c5-prepare-replace-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FakeServer()
        let picks = Picks()

        let ben = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", cloud: InMemorySecretStore()
        )
        let phone = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", directory: directory, cloud: InMemorySecretStore()
        )
        try await ben.signUp(name: "ben", handle: "ben")
        try await phone.signUp(name: "ana", handle: "ana")
        await ben.engine.setActive(true)
        await phone.engine.setActive(true)
        try await eventually("both connected") {
            let b = await ben.probe.connection, p = await phone.probe.connection
            return b == .connected && p == .connected
        }

        let friend = try await phone.engine.lookUp(handle: "ben")
        let dm = try await phone.engine.openConversation(withAccount: friend.id)
        _ = await phone.send("hi", in: dm)
        try await eventually("Ben received intro") { await ben.texts(in: dm).contains("hi") }

        let prepareEntered = Flag()
        let prepareBeforeRelease = BlockingGate()
        let prepareFinished = Flag()
        let successorAttachments = Mutex<URL?>(nil)
        let observedDuringPrepare = Mutex<[String]>([])
        await phone.engine.setPrepareBeforeCreateHook {
            prepareEntered.set()
            prepareBeforeRelease.wait()
        }
        await phone.engine.setPrepareAfterCreateHook {
            // Inspect the successor's `Attachments` and `Attachments/Outgoing` right after
            // `CGImageDestinationFinalize` (BEFORE post-prepare `!s.live` cleanup runs), so a
            // regression that writes into `Attachments/Outgoing` and then cleans up still fails.
            guard let dir = successorAttachments.withLock({ $0 }) else { return }
            let top = (try? FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0 != "Outgoing" }) ?? []
            let out = (try? FileManager.default.contentsOfDirectory(atPath: dir.appending(path: "Outgoing").path)) ?? []
            observedDuringPrepare.withLock { $0.append(contentsOf: top + out) }
        }
        await phone.engine.setPrepareAfterFinishForTest {
            prepareFinished.set()
        }

        _ = await send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: phone, in: dm)

        let attachmentsB: URL
        do {
            try await eventually("A's detached preparation paused before creating output") { prepareEntered.isSet }

            // Replace A with C on the same folder while A's detached prepare holds the decoded
            // image in memory right before creating its destination file.
            try await within("sign out A during preparation") {
                try await phone.engine.signOut()
                await phone.engine.leavingTask?.value
            }
            try await eventually("A signed out") { await phone.probe.account == .signedOut }

            await phone.engine.setPrepareBeforeCreateHook(nil)
            await phone.engine.setPrepareAfterCreateHook(nil)
            await phone.engine.setPrepareAfterFinishForTest(nil)

            try await within("sign up C in the same directory") {
                try await phone.signUp(name: "cora", handle: "cora")
            }
            attachmentsB = try #require(await phone.engine.attachmentsFolder())
            #expect(FileManager.default.fileExists(atPath: attachmentsB.appending(path: "Outgoing").path))
            successorAttachments.withLock { $0 = attachmentsB }
        } catch {
            prepareBeforeRelease.signal()
            await phone.engine.setPrepareBeforeCreateHook(nil)
            await phone.engine.setPrepareAfterCreateHook(nil)
            await phone.engine.setPrepareAfterFinishForTest(nil)
            await ben.engine.setActive(false)
            await phone.engine.setActive(false)
            await ben.probe.stop()
            await phone.probe.stop()
            throw error
        }

        // Release A's detached preparation now that C owns `Attachments/Outgoing`.
        prepareBeforeRelease.signal()
        try await eventually("A's detached preparation finished") { prepareFinished.isSet }

        let midEntries = observedDuringPrepare.withLock { $0 }
        #expect(
            midEntries.isEmpty,
            "A's prepared file must never be written into C's Attachments/Outgoing even before cleanup: \(midEntries)"
        )

        let topEntries = try FileManager.default.contentsOfDirectory(atPath: attachmentsB.path)
            .filter { $0 != "Outgoing" }
        let outgoingEntries = try FileManager.default.contentsOfDirectory(
            atPath: attachmentsB.appending(path: "Outgoing").path
        )
        #expect(topEntries.isEmpty, "C's Attachments must remain empty: \(topEntries)")
        #expect(outgoingEntries.isEmpty, "C's Attachments/Outgoing must remain empty: \(outgoingEntries)")
        let storeC = try #require(await phone.engine.store)
        let attachmentRowsC = try await storeC.read { db in try db.int("SELECT count(*) FROM attachment") ?? -1 }
        #expect(attachmentRowsC == 0)

        try await phone.engine.closeForTest()
        await ben.engine.setActive(false)
        await ben.probe.stop()
        await phone.probe.stop()
    }

    /// R2-C1 / R2-A1 (durable cancel write-failure subcase): once the admission transaction passes
    /// `claimCommit()`, a durable Undo Send or Delete Locally that fails on SQLite must report the
    /// failure (Undo throws; Delete returns `false`) rather than claiming in-memory cancellation,
    /// leaving the committed message durable until a subsequent retry succeeds.
    @Test(.timeLimit(.minutes(2)))
    func failedDurableCancelAfterMediaAdmissionClaimReportsFailure() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-c1-durable-cancel-fail-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = FakeServer()
        let picks = Picks()

        let ana = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", directory: directory, cloud: InMemorySecretStore()
        )
        let ben = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", cloud: InMemorySecretStore()
        )
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        try await eventually("both connected") {
            let a = await ana.probe.connection, b = await ben.probe.connection
            return a == .connected && b == .connected
        }
        let friend = try await ana.engine.lookUp(handle: "ben")
        let dm = try await ana.engine.openConversation(withAccount: friend.id)
        _ = await ana.send("hi", in: dm)
        try await eventually("Ben has intro") { await ben.texts(in: dm).contains("hi") }
        try await ana.engine.closeForTest()
        try await ben.engine.closeForTest()
        try await eventually("publish pump idle") { await ana.engine.publishPump == nil }

        let store = try #require(await ana.engine.store)

        // Inject a SQLite failure on `DELETE FROM message` (hit by both durable Undo and durable
        // Local Delete) while leaving admission's `INSERT`/`UPDATE` untouched.
        try await store.write { db in
            try db.execute(sql: """
                CREATE TRIGGER test_fail_message_delete BEFORE DELETE ON message
                BEGIN SELECT RAISE(ABORT, 'injected_cancel_write_failure'); END
                """)
        }

        // 1. Durable Undo Send failing in SQLite after `claimCommit()` must throw.
        do {
            let afterClaimEntered = Flag()
            let afterClaimRelease = BlockingGate()
            let durableUndoEntered = Flag()
            await ana.engine.setAdmissionWriteAfterClaimForTest {
                afterClaimEntered.set()
                afterClaimRelease.wait()
            }
            await ana.engine.setDurableCancelSubmittedForTest {
                durableUndoEntered.set()
            }

            let id = Identifiers.makeClientID(nowMs: await ana.engine.nowMs).uuidString
            let clientID = try #require(ID16(uuidString: id))
            let photo = OutgoingAttachment(kind: .photo, file: picks.photo())
            let sendTask = Task {
                await ana.engine.sendOutcome(
                    OutgoingMessage(text: "undo-db-fail", attachments: [photo]),
                    id: id, sentAt: Date(), conversationID: dm
                )
            }
            var unsendTask: Task<Bool, any Error>?

            do {
                try await eventually("admission paused after claimCommit for failing Undo") { afterClaimEntered.isSet }
                unsendTask = Task { try await ana.engine.unsendOutcome(messageID: id, conversationID: dm) }
                try await eventually("Undo entered durable path") { durableUndoEntered.isSet }
            } catch {
                afterClaimRelease.signal()
                await ana.engine.setAdmissionWriteAfterClaimForTest(nil)
                await ana.engine.setDurableCancelSubmittedForTest(nil)
                unsendTask?.cancel()
                sendTask.cancel()
                await ana.probe.stop()
                await ben.probe.stop()
                throw error
            }

            afterClaimRelease.signal()
            let outcome = try await within("admission commits despite downstream Undo failure") { await sendTask.value }
            #expect(outcome == .stored)
            let pendingUnsend = try #require(unsendTask)
            var undoThrew = false
            do {
                _ = try await within("failing durable Undo throws") { try await pendingUnsend.value }
            } catch {
                undoThrew = true
            }
            await ana.engine.setAdmissionWriteAfterClaimForTest(nil)
            await ana.engine.setDurableCancelSubmittedForTest(nil)
            #expect(undoThrew, "durable Undo failing in SQLite after claimCommit must throw, never claim success")
            #expect(await ana.engine.pendingAdmissionCount == 0)

            let surviving = try await store.read { db in
                try db.int("SELECT count(*) FROM message WHERE client_id = ?", [clientID.bytes]) ?? -1
            }
            #expect(surviving == 1, "committed row must remain durable after failed Undo")

            // Dropping the fault trigger lets a retry of Undo succeed cleanly.
            try await store.write { db in try db.execute(sql: "DROP TRIGGER test_fail_message_delete") }
            let retriedUndo = try await within("retried durable Undo succeeds once writes recover") {
                try await ana.engine.unsendOutcome(messageID: id, conversationID: dm)
            }
            #expect(retriedUndo == true)
            let afterRetry = try await store.read { db in
                try db.int("SELECT count(*) FROM message WHERE client_id = ?", [clientID.bytes]) ?? -1
            }
            #expect(afterRetry == 0)
        }

        // 2. Durable Local Delete failing in SQLite after `claimCommit()` must return `false`.
        try await store.write { db in
            try db.execute(sql: """
                CREATE TRIGGER test_fail_message_delete BEFORE DELETE ON message
                BEGIN SELECT RAISE(ABORT, 'injected_delete_write_failure'); END
                """)
        }
        do {
            let afterClaimEntered = Flag()
            let afterClaimRelease = BlockingGate()
            let durableDeleteEntered = Flag()
            await ana.engine.setAdmissionWriteAfterClaimForTest {
                afterClaimEntered.set()
                afterClaimRelease.wait()
            }
            await ana.engine.setDurableCancelSubmittedForTest {
                durableDeleteEntered.set()
            }

            let id = Identifiers.makeClientID(nowMs: await ana.engine.nowMs + 1).uuidString
            let clientID = try #require(ID16(uuidString: id))
            let photo = OutgoingAttachment(kind: .photo, file: picks.photo())
            let sendTask = Task {
                await ana.engine.sendOutcome(
                    OutgoingMessage(text: "delete-db-fail", attachments: [photo]),
                    id: id, sentAt: Date(), conversationID: dm
                )
            }
            var deleteTask: Task<Bool, Never>?

            do {
                try await eventually("admission paused after claimCommit for failing Delete") { afterClaimEntered.isSet }
                deleteTask = Task { await ana.engine.deleteLocallyOutcome(messageID: id, conversationID: dm) }
                try await eventually("Delete entered durable path") { durableDeleteEntered.isSet }
            } catch {
                afterClaimRelease.signal()
                await ana.engine.setAdmissionWriteAfterClaimForTest(nil)
                await ana.engine.setDurableCancelSubmittedForTest(nil)
                deleteTask?.cancel()
                sendTask.cancel()
                await ana.probe.stop()
                await ben.probe.stop()
                throw error
            }

            afterClaimRelease.signal()
            let outcome = try await within("admission commits despite downstream Delete failure") { await sendTask.value }
            #expect(outcome == .stored)
            let pendingDelete = try #require(deleteTask)
            let deleted = try await within("failing durable Delete returns false") { await pendingDelete.value }
            await ana.engine.setAdmissionWriteAfterClaimForTest(nil)
            await ana.engine.setDurableCancelSubmittedForTest(nil)
            #expect(deleted == false, "durable Delete failing in SQLite after claimCommit must return false")
            #expect(await ana.engine.pendingAdmissionCount == 0)

            let surviving = try await store.read { db in
                try db.int("SELECT count(*) FROM message WHERE client_id = ?", [clientID.bytes]) ?? -1
            }
            #expect(surviving == 1, "committed row must remain durable after failed Delete")

            // Dropping the fault trigger lets a retry of Delete succeed cleanly.
            try await store.write { db in try db.execute(sql: "DROP TRIGGER test_fail_message_delete") }
            let retriedDelete = try await within("retried durable Delete succeeds once writes recover") {
                await ana.engine.deleteLocallyOutcome(messageID: id, conversationID: dm)
            }
            #expect(retriedDelete == true)
            let afterRetry = try await store.read { db in
                try db.int("SELECT count(*) FROM message WHERE client_id = ?", [clientID.bytes]) ?? -1
            }
            #expect(afterRetry == 0)
        }

        try await ana.engine.closeForTest()
        await ana.probe.stop()
        await ben.probe.stop()
    }

    /// R2-A-minor & R3-C7 / R3-A-minor1 / R4-A3: verifies the single-table `PendingAdmissions`
    /// value-handle mutual-exclusion state machine, pins `storeOutcome` reusing `existingAdmission`'s
    /// parsed `ID16` values without reparsing UUID strings, and asserts via the engine's UUID-parse
    /// counter seam that `sendOutcome` (both ordinary text send and unknown-conversation retry after
    /// `drainQueue()`) parses client ID and conversation ID exactly once each.
    @Test(.timeLimit(.minutes(2)))
    func pendingAdmissionsMutualExclusionAndStoreOutcomeReusesParsedIDs() async throws {
        // 1. Direct state-machine invariants on `PendingAdmissions`.
        let table = PendingAdmissions()
        let conv = ID16.random()
        let otherConv = ID16.random()

        // Cancel before `claimCommit()` blocks commit and reports cancelled.
        let c1 = ID16.random()
        let h1 = table.register(client: c1, conversation: conv)
        #expect(table.count == 1)
        #expect(!h1.isCancelled && !h1.hasClaimedCommit)
        #expect(table.cancel(client: c1, conversation: otherConv) == false)
        #expect(table.cancel(client: c1, conversation: conv) == true)
        #expect(h1.isCancelled)
        #expect(table.cancelledCount == 1)
        #expect(h1.claimCommit() == false)
        #expect(!h1.hasClaimedCommit)
        h1.unregister()
        #expect(table.count == 0)

        // Cancel after `claimCommit()` returns false (durable path) and sets `finishCommit() == true`.
        let c2 = ID16.random()
        let h2 = table.register(client: c2, conversation: conv)
        #expect(h2.claimCommit() == true)
        #expect(h2.hasClaimedCommit)
        #expect(table.cancel(client: c2, conversation: conv) == false)
        #expect(!h2.isCancelled)
        #expect(h2.finishCommit() == true)
        #expect(h2.finishCommit() == false)
        #expect(table.cancel(client: c2, conversation: conv) == false)
        h2.unregister()
        #expect(table.count == 0)

        // `retireAll()` cancels pending handles and empties the table.
        let h3 = table.register(client: ID16.random(), conversation: conv)
        table.retireAll()
        #expect(table.count == 0)
        #expect(h3.isCancelled)
        #expect(h3.claimCommit() == false)

        // 2. `storeOutcome` reuses `existingAdmission.client` and `existingAdmission.conversation`
        // rather than reparsing `id` / `conversationID` strings.
        let pair = try await Pair.make()
        try await introduce(pair)
        try await pair.ana.engine.closeForTest()
        try await pair.ben.engine.closeForTest()

        let conversationID = try #require(ID16(uuidString: pair.conversation))
        let clientID = Identifiers.makeClientID(nowMs: await pair.ana.engine.nowMs)
        let admissionTable = PendingAdmissions()
        let handle = admissionTable.register(client: clientID, conversation: conversationID)

        let storeClientBefore = await pair.ana.engine.sendClientIDParsesForTest
        let storeConvBefore = await pair.ana.engine.sendConversationIDParsesForTest
        let reusedOutcome = try await within("storeOutcome reuses parsed IDs from admission handle") {
            await pair.ana.engine.storeOutcome(
                OutgoingMessage(text: "reused-parsed-ids"),
                id: "not-a-uuid",
                conversationID: "not-a-uuid",
                admission: handle
            )
        }
        #expect(reusedOutcome == .stored)
        #expect(admissionTable.count == 0)
        #expect(await pair.ana.engine.sendClientIDParsesForTest == storeClientBefore)
        #expect(await pair.ana.engine.sendConversationIDParsesForTest == storeConvBefore)

        // Without an admission handle, invalid UUID strings must fail after parsing client ID once.
        let unparsedOutcome = try await within("storeOutcome without handle rejects invalid UUIDs") {
            await pair.ana.engine.storeOutcome(
                OutgoingMessage(text: "should-fail"),
                id: "not-a-uuid",
                conversationID: "not-a-uuid",
                admission: nil
            )
        }
        #expect(unparsedOutcome == .failed)
        #expect(await pair.ana.engine.sendClientIDParsesForTest == storeClientBefore + 1)

        let store = try #require(await pair.ana.engine.store)
        let storedText = try await store.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT body FROM message WHERE client_id = ?",
                arguments: [clientID.bytes]
            )
        }
        #expect(storedText == "reused-parsed-ids")

        // 3. Ordinary text send through `sendOutcome` parses client ID and conversation ID once each.
        let ordinaryClientID = Identifiers.makeClientID(nowMs: await pair.ana.engine.nowMs + 1)
        let anaClientBefore = await pair.ana.engine.sendClientIDParsesForTest
        let anaConvBefore = await pair.ana.engine.sendConversationIDParsesForTest
        let ordinaryOutcome = try await within("ordinary text send through sendOutcome") {
            await pair.ana.engine.sendOutcome(
                OutgoingMessage(text: "ordinary-text-send"),
                id: ordinaryClientID.uuidString,
                sentAt: Date(),
                conversationID: pair.conversation
            )
        }
        #expect(ordinaryOutcome == .stored)
        #expect(await pair.ana.engine.sendClientIDParsesForTest - anaClientBefore == 1)
        #expect(await pair.ana.engine.sendConversationIDParsesForTest - anaConvBefore == 1)
        let ordinaryBody = try await store.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT body FROM message WHERE client_id = ?",
                arguments: [ordinaryClientID.bytes]
            )
        }
        #expect(ordinaryBody == "ordinary-text-send")

        // 4. Unknown-conversation retry through `sendOutcome` (initial miss -> `drainQueue()` ->
        // second `storeParsedOutcome`) still parses client ID and conversation ID exactly once each.
        let cora = await TestDevice.make(
            transport: pair.server, baseURL: Pair.base, secret: "x", cloud: InMemorySecretStore()
        )
        try await cora.signUp(name: "cora", handle: "cora")
        try await cora.engine.closeForTest()
        let benAccountID = await pair.ben.accountID
        let unknownDM = try await within("cora opens DM while ben is closed") {
            try await cora.engine.openConversation(withAccount: benAccountID)
        }
        let unknownDMID = try #require(ID16(uuidString: unknownDM))
        let benStore = try #require(await pair.ben.engine.store)
        let knownBeforeRetry = try await benStore.read { db in try db.conversationRowID(unknownDMID) != nil }
        #expect(!knownBeforeRetry, "ben must not know the conversation before sendOutcome's drain retry")

        let retryClientID = Identifiers.makeClientID(nowMs: await pair.ben.engine.nowMs + 2)
        let benClientBefore = await pair.ben.engine.sendClientIDParsesForTest
        let benConvBefore = await pair.ben.engine.sendConversationIDParsesForTest
        let queueBefore = await pair.server.exact("GET /v1/queue")
        let retryOutcome = try await within("unknown-conversation retry through sendOutcome") {
            await pair.ben.engine.sendOutcome(
                OutgoingMessage(text: "unknown-conv-retry"),
                id: retryClientID.uuidString,
                sentAt: Date(),
                conversationID: unknownDM
            )
        }
        #expect(retryOutcome == .stored)
        #expect(await pair.server.exact("GET /v1/queue") > queueBefore, "unknown-conversation retry must run drainQueue()")
        #expect(await pair.ben.engine.sendClientIDParsesForTest - benClientBefore == 1)
        #expect(await pair.ben.engine.sendConversationIDParsesForTest - benConvBefore == 1)
        let retryBody = try await benStore.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT body FROM message WHERE client_id = ?",
                arguments: [retryClientID.bytes]
            )
        }
        #expect(retryBody == "unknown-conv-retry")

        await cora.probe.stop()
        await pair.stop()
    }
}
