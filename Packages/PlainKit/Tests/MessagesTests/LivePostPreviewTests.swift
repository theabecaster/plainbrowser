#if DEBUG
import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Records every host a device's engine asks.
final class RecordingTransport: MessagesTransport, @unchecked Sendable {
    private let inner = URLSessionTransport()
    private let lock = NSLock()
    private var asked: Set<String> = []

    var hosts: Set<String> { lock.withLock { asked } }
    private func note(_ request: URLRequest) { lock.withLock { _ = asked.insert(request.url?.host() ?? "") } }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        note(request)
        return try await inner.data(for: request)
    }

    func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
        note(request)
        return try await inner.stream(for: request)
    }

    func data(for request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        note(request)
        return try await inner.data(for: request, limit: limit)
    }

    func upload(_ request: URLRequest, fromFile file: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> HTTPURLResponse {
        note(request)
        return try await inner.upload(request, fromFile: file, progress: progress)
    }

    func download(
        _ request: URLRequest, limit: Int, to destination: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> HTTPURLResponse {
        note(request)
        return try await inner.download(request, limit: limit, to: destination, progress: progress)
    }
}

/// Isolated `SavedPages` URL protocol state for `LivePostPreviewTests` so it never shares
/// mutable routes or request logs with `CardBuilderPlatformTests`.
private final class LiveSavedPages: SavedPages {
    private static let isolatedStore = Store()
    override class var store: Store { isolatedStore }
}

/// A shared reel's card on a real server with a real bucket (the dev server; skipped without
/// `PLAIN_MESSAGES_TEST_URL`, `PLAIN_DEV_AUTH_SECRET`, `PLAIN_MESSAGES_TEST_BUCKET=1`): the
/// sender builds the card (here from Instagram's saved page, so the run does not depend on
/// Instagram), the receiver gets it whole (author, caption, shape, picture) and asks nothing of
/// anyone but Plain's server (docs/research/post-previews.md, privacy).
@Suite(.serialized)
struct LivePostPreviewTests {
    @Test(.enabled(if: LiveMediaTests.enabled), .timeLimit(.minutes(5)))
    func theReceiverGetsTheWholeCardAndNeverAsksThePlatform() async throws {
        let url = try #require(LiveMediaTests.url), secret = try #require(LiveMediaTests.secret)
        let run = String(UInt64(Date().timeIntervalSince1970 * 1000) % 100_000_000, radix: 36)
        let bensNetwork = RecordingTransport()
        // Each phone keeps its files on disk: a card's picture is a file there.
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-pv-\(run)")
        let ana = await TestDevice.make(transport: URLSessionTransport(), baseURL: url, secret: secret, directory: folder.appending(path: "ana"))
        let ben = await TestDevice.make(transport: bensNetwork, baseURL: url, secret: secret, directory: folder.appending(path: "ben"))
        defer {
            try? FileManager.default.removeItem(at: folder)
            Task {
                try? await ana.engine.signOut()
                try? await ben.engine.signOut()
            }
        }
        try await ana.signUp(name: "pv_ana_\(run)", handle: "pvana\(run)")
        try await ben.signUp(name: "pv_ben_\(run)", handle: "pvben\(run)")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        try await eventually("both streams", seconds: 20) {
            let a = await ana.probe.connection, b = await ben.probe.connection
            return a == .connected && b == .connected
        }
        let found = try await ana.engine.lookUp(handle: "pvben\(run)")
        let conversation = try await ana.engine.openConversation(withAccount: found.id)
        _ = await ana.send("Hi Ben", in: conversation)
        try await ben.acceptRequest(conversation)
        try await eventually("friends", seconds: 30) { await ana.probe.conversations.first { $0.id == conversation }?.isWaitingForAccept == false }

        // Ana's phone builds the card of an Instagram share link.
        LiveSavedPages.serve([
            "https://www.instagram.com/share/reel/BAJfQmVdTz": .init(body: try CardBuilderPlatformTests.fixture("instagram-reel.html")),
            CardBuilderPlatformTests.reelPicture: .init(body: try CardBuilderPlatformTests.picture(width: 720, height: 1280)),
        ])
        let build = await CardBuilder(protocols: [LiveSavedPages.self]).build(URL(string: "https://www.instagram.com/share/reel/BAJfQmVdTz")!)
        let picture = try #require(build.card.imageData)
        let askedByAna = LiveSavedPages.requested.count
        #expect(askedByAna == 2)

        let id = Identifiers.makeClientID(nowMs: await ana.engine.nowMs).uuidString
        #expect(await ana.engine.send(
            OutgoingMessage(text: "", card: MessageCard(build.card), cardImage: picture), id: id, sentAt: Date(), conversationID: conversation
        ))
        @Sendable func shown(_ device: TestDevice) async -> MessageCard? {
            let item = await device.engine.messages(conversationID: conversation, limit: 50).items.first { $0.id == id }
            if case .card(let card, _)? = item?.content { return card }
            return nil
        }
        try await eventually("Ben's card", seconds: 60) { await shown(ben) != nil }
        // The picture went up from Ana's phone (a card whose picture did not keeps no room for it).
        let mine = try #require(await shown(ana))
        #expect(mine.imageAspect != nil && mine.imageFile != nil, "Ana's upload: aspect \(String(describing: mine.imageAspect)), file \(mine.imageFile != nil)")
        try await eventually("the card's picture on Ben's phone", seconds: 90) { await shown(ben)?.imageFile != nil }
        let theirs = try #require(await shown(ben))
        #expect(theirs.url.absoluteString == "https://www.instagram.com/reel/DDmBy_zRria/")
        #expect(theirs.authorName == "SunshineNate" && theirs.handle == "sunshinenateastro" && theirs.isVideo)
        #expect(theirs.caption == "Jupiter & Moon Friday the 13th #jupiter #moon #telescope #astronomy")
        #expect(abs((theirs.imageAspect ?? 0) - 9.0 / 16.0) < 0.01 && theirs.imageThumb != nil)
        let file = try #require(theirs.imageFile)
        #expect((try Data(contentsOf: file)).count > 1000)

        // Ben's phone asked Plain's server and its bucket only: never Instagram, never its CDN.
        let hosts = bensNetwork.hosts
        #expect(hosts.contains(url.host() ?? ""))
        #expect(!hosts.contains { $0.contains("instagram") || $0.contains("fbcdn") || $0.contains("facebook") })
        // And nothing was fetched from the page's side after Ana's build.
        #expect(LiveSavedPages.requested.count == askedByAna)
        print("LivePostPreviewTests: the receiver's hosts: \(hosts.sorted())")
    }
}
#endif
