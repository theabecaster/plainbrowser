import CoreGraphics
import Foundation
import ImageIO
@testable import Messages
@testable import MessagesCore
import Testing
import UniformTypeIdentifiers

/// Photos and files in notifications (owner, 2026-12-07): the body's words, which photo the row
/// shows, and the extension's fetch of it (sealed, checked, opened, downscaled, on time).
/// A minute each: a hang fails its test instead of holding the whole run (the gates open when the
/// time limit cancels the test, `untilCancelled`).
@Suite(.timeLimit(.minutes(1))) struct NotificationPictureTests {
    typealias World = NotificationsTests.World

    static func ref(id: ID16 = .random(), type: String = "image/jpeg", size: Int = 1000, sha256: Data = Crypto.random32(), key: Data = Crypto.random32())
        -> [String: Any]
    {
        var o: [String: Any] = [
            "id": id.uuidString, "key": Base64URL.encode(key), "sha256": Base64URL.encode(sha256), "size": size, "type": type, "w": 2048,
            "h": 1536, "expires_at": 1,
        ]
        if type == "video/mp4" { o["duration_ms"] = 3000 }
        return o
    }

    static func mediaBody(_ items: [[String: Any]] = [ref()], text: String? = nil) -> Data {
        BodyEncoder.media(items, text: text)
    }

    func plan(_ w: World, _ body: Data) async throws -> NotificationPlan {
        let json = try #require(String(data: body, encoding: .utf8))
        guard case .show(let plan) = await w.decide(w.push(try w.seal(json, from: w.ana, in: w.dm), k: "m", conversation: w.dm)) else {
            throw CancellationError()
        }
        return plan
    }

    @Test func bodiesNameWhatCameAndThePhotoIsThePicture() async throws {
        let w = try World()
        let id = ID16.random()
        let one = try await plan(w, BodyEncoder.media([Self.ref(id: id)], text: nil))
        #expect(one.body == "Photo" && one.picture?.id == id && one.picture?.size == 1000)
        let three = try await plan(w, BodyEncoder.media([Self.ref(), Self.ref(), Self.ref()], text: nil))
        #expect(three.body == "3 Photos" && three.picture != nil)
        // A caption is the body, as for a card; the picture still shows the photo.
        let captioned = try await plan(w, BodyEncoder.media([Self.ref()], text: "the view\nfrom the top"))
        #expect(captioned.body == "the view" && captioned.picture != nil)
        // A video's frame would need the whole file: text only.
        let video = try await plan(w, BodyEncoder.media([Self.ref(type: "video/mp4", size: 5000)], text: nil))
        #expect(video.body == "Video" && video.picture == nil)
        // A photo past the extension's size is text only.
        let big = try await plan(w, BodyEncoder.media([Self.ref(size: NotificationChoices.pictureMaxBytes + 1)], text: nil))
        #expect(big.body == "Photo" && big.picture == nil)
        // A file: its name, with no emoji of Plain's (§8).
        var file = Self.ref(type: "application/pdf")
        file["name"] = "Packing list.pdf"
        file["w"] = nil
        file["h"] = nil
        let doc = try await plan(w, BodyEncoder.file(file, text: nil))
        #expect(doc.body == "Packing list.pdf" && doc.picture == nil)
    }

    /// A one-shot gate whose waiters ignore task cancellation.
    final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var entered = false
        private var released = false
        private var onEnter: [CheckedContinuation<Void, Never>] = []
        private var waiting: [CheckedContinuation<Void, Never>] = []

        var isReleased: Bool { lock.withLock { released } }
        var isWaiting: Bool { lock.withLock { !waiting.isEmpty } }

        func waitUntilEntered() async {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let ready = lock.withLock { () -> Bool in
                    if entered { return true }
                    onEnter.append(c)
                    return false
                }
                if ready { c.resume() }
            }
        }

        func wait() async {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let (enterWaiters, alreadyReleased) = lock.withLock { () -> ([CheckedContinuation<Void, Never>], Bool) in
                    let pending = entered ? [] : onEnter
                    entered = true
                    onEnter.removeAll()
                    if released { return (pending, true) }
                    waiting.append(c)
                    return (pending, false)
                }
                for w in enterWaiters { w.resume() }
                if alreadyReleased { c.resume() }
            }
        }

        func release() {
            let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                guard !released else { return [] }
                released = true
                let list = waiting
                waiting.removeAll()
                return list
            }
            for c in pending { c.resume() }
        }

        /// The test was cancelled (its time limit): every wait on this gate ends, the test's own
        /// `waitUntilEntered` too, so a hang fails the test instead of holding the run.
        func giveUp() {
            let entering = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                entered = true
                let list = onEnter
                onEnter.removeAll()
                return list
            }
            for c in entering { c.resume() }
            release()
        }
    }

    /// Runs the test's own waits so that a cancel (the suite's time limit) opens `gates`: the
    /// stub's stalled fetch still ignores cancellation, as the code under test sees it.
    static func untilCancelled<T: Sendable>(opening gates: [Gate], _ body: () async throws -> T) async rethrows -> T {
        try await withTaskCancellationHandler(operation: body) {
            for gate in gates { gate.giveUp() }
        }
    }

    private final class Recorded: @unchecked Sendable {
        private let lock = NSLock()
        private var seconds: TimeInterval?
        var value: TimeInterval? { lock.withLock { seconds } }
        func set(_ seconds: TimeInterval) { lock.withLock { self.seconds = seconds } }
    }

    /// The bucket and the API as the extension meets them.
    final class Stub: MessagesTransport, @unchecked Sendable {
        let object: Data
        let hang: Bool
        let stall: Gate?
        private let lock = NSLock()
        private var asked: [String] = []
        var requests: [String] { lock.withLock { asked } }

        init(object: Data, hang: Bool = false, stall: Gate? = nil) {
            self.object = object
            self.hang = hang
            self.stall = stall
        }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            guard let url = request.url else { throw URLError(.badURL) }
            let isFirst = lock.withLock { () -> Bool in
                asked.append(url.absoluteString + " " + (request.value(forHTTPHeaderField: "Authorization") ?? "-"))
                return asked.count == 1
            }
            if let stall, isFirst {
                await stall.wait()
            } else if hang {
                try await Task.sleep(for: .seconds(30))
            }
            let answer = url.host == "bucket.example"
                ? object
                : Data(#"{"url":"https://bucket.example/o?sig=1","url_expires_at":2,"expires_at":3}"#.utf8)
            return (answer, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
            throw URLError(.unsupportedURL)
        }
    }

    static func jpeg(_ w: Int, _ h: Int) -> Data {
        let context = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.setFillColor(CGColor(red: 0.9, green: 0.5, blue: 0.3, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let out = NSMutableData()
        let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return out as Data
    }

    func picture(for sealed: Data, key: Data) throws -> NotificationPicture {
        let body = BodyEncoder.media([Self.ref(size: sealed.count, sha256: Crypto.sha256(sealed).raw, key: key)], text: nil)
        return try #require(NotificationPicture(try Body.parse(body)))
    }

    @Test func theExtensionFetchesOpensAndDownscalesThePhoto() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-picture-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let key = Crypto.random32()
        let sealed = try AttachmentCipher.seal(Self.jpeg(2048, 1536), key: key)
        let stub = Stub(object: sealed)
        let api = URL(string: "https://api.example")!
        let token = Data([1, 2, 3])
        let file = try #require(
            await NotificationPictureLoad.load(try picture(for: sealed, key: key), api: api, token: token, client: "ios/1/1", transport: stub, folder: folder)
        )
        let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
        let p = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        #expect((p[kCGImagePropertyPixelWidth] as? Int) == NotificationChoices.picturePixels && (p[kCGImagePropertyPixelHeight] as? Int) == 768)
        #expect(stub.requests.first?.hasPrefix("https://api.example/v1/attachments/") == true && stub.requests.first?.hasSuffix("Bearer AQID") == true)
        // The bucket gets no token; only the picture is left behind, for iOS to take.
        #expect(stub.requests.last == "https://bucket.example/o?sig=1 -")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [file.lastPathComponent])

        // Other bytes of the same length: refused whole, nothing kept.
        let tampered = Stub(object: Data(repeating: 7, count: sealed.count))
        try FileManager.default.removeItem(at: file)
        #expect(await NotificationPictureLoad.load(try picture(for: sealed, key: key), api: api, token: token, client: "c", transport: tampered, folder: folder) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func aSlowFetchLeavesTheRowAsTextOnTime() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-picture-slow-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let key = Crypto.random32()
        let sealed = try AttachmentCipher.seal(Self.jpeg(64, 64), key: key)
        let photo = try picture(for: sealed, key: key)
        let stall = Gate()
        let deadline = Gate()
        let requested = Recorded()
        defer {
            deadline.release()
            stall.release()
        }

        let stub = Stub(object: sealed, stall: stall)
        let loading = Task {
            await NotificationPictureLoad.load(
                photo, api: URL(string: "https://api.example")!, token: Data([1]), client: "c",
                transport: stub, folder: folder, timeout: 0.3,
                sleep: { seconds in
                    requested.set(seconds)
                    await deadline.wait()
                }
            )
        }

        let url = await Self.untilCancelled(opening: [stall, deadline]) {
            await stall.waitUntilEntered()
            await deadline.waitUntilEntered()
            deadline.release()
            return await loading.value
        }
        #expect(url == nil)
        #expect(requested.value == 0.3)
        #expect(!stall.isReleased && stall.isWaiting)

        stall.release()
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func aPlanIsJudgedAgainAfterThePicturesWait() async throws {
        let w = try World()
        let p = try await plan(w, BodyEncoder.media([Self.ref()], text: nil))
        let processor = NotificationProcessor(secrets: w.secrets.view(as: .appExtension), files: w.files, fetch: { _ in nil })
        let opened = MessagesSessionFile.read(w.files.session)
        #expect(processor.stillShows(p, session: opened))
        // Signed out and in again meanwhile (a new session generation): judged as a new session.
        try MessagesSessionFile(signedIn: true, generation: 9, accountID: w.me.id, deviceID: w.me.device).write(to: w.files.session)
        #expect(!processor.stillShows(p, session: opened))
        try #require(opened).write(to: w.files.session)
        #expect(processor.stillShows(p, session: opened))
        // The chat went while the picture came: nothing of it shows.
        try w.drop(w.dm)
        #expect(!processor.stillShows(p, session: opened))
        // Signed out meanwhile.
        let again = try World()
        let q = try await plan(again, BodyEncoder.media([Self.ref()], text: nil))
        let before = MessagesSessionFile.read(again.files.session)
        try MessagesSessionFile(signedIn: false, generation: 4, accountID: nil, deviceID: nil).write(to: again.files.session)
        #expect(!NotificationProcessor(secrets: again.secrets.view(as: .appExtension), files: again.files, fetch: { _ in nil }).stillShows(q, session: before))
    }

    @Test func onlyPicturesOfASizePlainSendsAreRead() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-picture-size-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fine = folder.appending(path: "fine"), huge = folder.appending(path: "huge")
        try Self.jpeg(4096, 64).write(to: fine)
        try Self.jpeg(NotificationChoices.pictureSourceMaxPixels + 1, 8).write(to: huge)
        #expect(NotificationPictureLoad.downscaled(fine, to: folder.appending(path: "fine.jpg")) != nil)
        #expect(NotificationPictureLoad.downscaled(huge, to: folder.appending(path: "huge.jpg")) == nil)
        // Not a picture at all.
        let text = folder.appending(path: "text")
        try Data("<svg/>".utf8).write(to: text)
        #expect(NotificationPictureLoad.downscaled(text, to: folder.appending(path: "text.jpg")) == nil)
    }

    @Test func aKilledExtensionsFilesGoAtTheNextPush() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-pictures-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let old = folder.appending(path: "plain-picture-a.opened"), fresh = folder.appending(path: "plain-picture-b.sealed")
        try Data([1]).write(to: old)
        try Data([2]).write(to: fresh)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-600)], ofItemAtPath: old.path)
        NotificationPictureLoad.sweep(folder)
        #expect(!FileManager.default.fileExists(atPath: old.path) && FileManager.default.fileExists(atPath: fresh.path))
    }
}
