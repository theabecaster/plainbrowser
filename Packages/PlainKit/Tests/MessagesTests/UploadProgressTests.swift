import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import Synchronization
import Testing

/// The bar under a photo or a video on its way (media-send-feel, owner 2026-12-22): one number
/// from Send to the server's answer, that only grows.
@Suite(.serialized) struct UploadProgressTests {
    private static let steps: [UploadProgress.Step] = [
        .preparing(0), .preparing(0.5), .preparing(1), .sealing, .uploading(0), .uploading(0.5), .uploading(1), .done,
    ]

    @Test(arguments: [StoredAttachmentKind.photo, .video, .file]) func anItemsStepsOnlyGrow(kind: StoredAttachmentKind) {
        let way = Self.steps.map { UploadProgress.within(kind, $0) }
        #expect(way == way.sorted() && way.first == 0 && way.last == 1)
    }

    @Test func itemsFollowOneAnotherByTheirSize() {
        let way = UploadProgress(sizes: [90_000_000, 10_000_000, 1_000])
        let kinds: [StoredAttachmentKind] = [.video, .photo, .photo]
        var all: [Double] = []
        for (index, kind) in kinds.enumerated() { all += Self.steps.map { way.fraction(item: index, kind: kind, $0) } }
        for (a, b) in zip(all, all.dropFirst()) { #expect(b >= a - 1e-9) }
        #expect(abs((all.last ?? 0) - FixedChoices.messagesUploadedShare) < 1e-9, "the server's answer is the last step")
        // The large video has most of the bar, and a tiny photo still moves it.
        #expect(way.fraction(item: 0, kind: .video, .done) > 0.7)
        #expect(way.fraction(item: 2, kind: .photo, .done) - way.fraction(item: 2, kind: .photo, .preparing(0)) > 0.02)
    }

    @Test func noSizesStillMakeABar() {
        let way = UploadProgress(sizes: [0, 0])
        #expect(abs(way.fraction(item: 1, kind: .photo, .done) - FixedChoices.messagesUploadedShare) < 1e-9)
        #expect(UploadProgress(sizes: []).fraction(item: 0, kind: .photo, .done) == 0)
        #expect(UploadProgress.within(.video, .uploading(.nan)).isFinite)
    }

    /// The first upload stops at 80%, the second goes through; every tick is sent twice, the later
    /// one first, as ticks that hop between tasks can come.
    private actor Drops: MessagesTransport {
        let base: FakeServer
        private var puts = 0
        init(_ base: FakeServer) { self.base = base }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) { try await base.data(for: request) }
        func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
            try await base.stream(for: request)
        }
        func upload(_ request: URLRequest, fromFile file: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> HTTPURLResponse {
            puts += 1
            let first = puts == 1
            for step in 1...10 {
                progress(Double(step) / 10)
                progress(Double(step - 1) / 10)
                await Task.yield()
                if first, step == 8 { throw URLError(.networkConnectionLost) }
            }
            var request = request
            request.httpBody = try Data(contentsOf: file)
            return try await base.data(for: request).1
        }
        func download(
            _ request: URLRequest, limit: Int, to destination: URL, progress: @escaping @Sendable (Double) -> Void
        ) async throws -> HTTPURLResponse {
            try await base.download(request, limit: limit, to: destination, progress: progress)
        }
    }

    @Test func aDroppedUploadGoesOnFromWhereItStood() async throws {
        let server = FakeServer()
        let clock = TestClock()
        let sleep: @Sendable (TimeInterval) async -> Void = { seconds in
            clock.advance(seconds)
            // The engine's waits pass on the test clock; a real moment keeps its loops from spinning.
            try? await Task.sleep(for: .milliseconds(5))
        }
        let ana = await TestDevice.make(transport: Drops(server), baseURL: Pair.base, secret: "x", sleep: sleep, now: { clock.now })
        let ben = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", sleep: sleep, now: { clock.now })
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        let friend = try await ana.engine.lookUp(handle: "ben")
        let conversation = try await ana.engine.openConversation(withAccount: friend.id)
        _ = await ana.send("hi", in: conversation)
        try await eventually("Ben has it") { await ben.texts(in: conversation).contains("hi") }

        let shown = Mutex<[Double?]>([])
        let events = ana.engine.events()
        let watch = Task {
            for await event in events {
                if case .transfer(_, _, let fraction) = event { shown.withLock { $0.append(fraction) } }
            }
        }
        defer { watch.cancel() }
        let picks = MediaTests.Picks()
        let id = Identifiers.makeClientID(nowMs: await ana.engine.nowMs).uuidString
        let sent = await ana.engine.send(
            OutgoingMessage(text: "", attachments: [OutgoingAttachment(kind: .photo, file: picks.photo())]), id: id, sentAt: Date(),
            conversationID: conversation
        )
        #expect(sent)
        try await eventually("the photo arrives", seconds: 30) {
            let items = await ben.engine.messages(conversationID: conversation, limit: 20).items
            return MediaTests.media(items.first { $0.id == id }).first?.state == .ready
        }
        try await eventually("the bar's last step") { shown.withLock { $0.last == FixedChoices.messagesUploadedShare } }
        let way = shown.withLock { $0 }
        // It ends (nil) with the message's answer, never before.
        #expect(!way.dropLast().contains(nil), "never emptied while the message is on its way")
        let values = way.compactMap { $0 }
        for (a, b) in zip(values, values.dropFirst()) { #expect(b > a, "only forward") }
        #expect(values.first == 0 && values.count > 4)
        try await eventually("nothing is kept once it is sent") { await ana.engine.transferShown[id] == nil }
        try await eventually("the lists are told") { shown.withLock { $0.last == .some(nil) } }
        await ana.engine.setActive(false)
        await ben.engine.setActive(false)
    }

    /// Every item up, the message itself not: Plain opened again shows the bar where it stood, not
    /// an empty one (review A4).
    @Test func theBarStandsWhereItStoodAfterARelaunch() async throws {
        let server = FakeServer()
        let secrets = InMemorySecretStore()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-upload-progress-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let clock = TestClock()
        let sleep: @Sendable (TimeInterval) async -> Void = { seconds in
            clock.advance(seconds)
            try? await Task.sleep(for: .milliseconds(5))
        }
        let ana = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory, sleep: sleep, now: { clock.now }
        )
        let ben = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", sleep: sleep, now: { clock.now })
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        let friend = try await ana.engine.lookUp(handle: "ben")
        let conversation = try await ana.engine.openConversation(withAccount: friend.id)
        _ = await ana.send("hi", in: conversation)
        try await eventually("Ben has it") { await ben.texts(in: conversation).contains("hi") }

        await server.holdBundles(of: "ana", true)
        let picks = MediaTests.Picks()
        let id = Identifiers.makeClientID(nowMs: await ana.engine.nowMs).uuidString
        let sent = await ana.engine.send(
            OutgoingMessage(text: "", attachments: [OutgoingAttachment(kind: .photo, file: picks.photo())]), id: id, sentAt: Date(),
            conversationID: conversation
        )
        #expect(sent)
        try await eventually("every item is up", seconds: 30) { await ana.engine.transferShown[id] == FixedChoices.messagesUploadedShare }
        try await ana.engine.closeForTest()
        await ana.probe.stop()

        let again = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory, sleep: sleep, now: { clock.now }
        )
        let shown = Mutex<[Double?]>([])
        let events = again.engine.events()
        let watch = Task {
            for await event in events {
                if case .transfer(_, let message, let fraction) = event, message == id { shown.withLock { $0.append(fraction) } }
            }
        }
        defer { watch.cancel() }
        await again.engine.setActive(true)
        try await eventually("the bar stands again", seconds: 30) { shown.withLock { !$0.isEmpty } }
        #expect(shown.withLock { $0 } == [FixedChoices.messagesUploadedShare])
        await server.holdBundles(of: "ana", false)
        try await eventually("the photo arrives", seconds: 30) {
            let items = await ben.engine.messages(conversationID: conversation, limit: 20).items
            return MediaTests.media(items.first { $0.id == id }).first?.state == .ready
        }
        try await eventually("and it ends with the answer") { shown.withLock { $0 } == [FixedChoices.messagesUploadedShare, nil] }
        await again.engine.setActive(false)
        await again.probe.stop()
        await ben.engine.setActive(false)
    }

    /// The progress ends (nil) only once the message itself says how it ended. Before that the
    /// list would show a message on its way whose progress is gone.
    @Test func theProgressEndsOnlyAfterTheMessageSaysSo() async throws {
        let pair = try await Pair.make()
        let picks = MediaTests.Picks()
        _ = await pair.ana.send("hi", in: pair.conversation)
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation).contains("hi") }
        await pair.server.fail("/v1/attachments", times: 1000)

        let engine = pair.ana.engine, conversation = pair.conversation
        let ends = Mutex<[MessageItem.Delivery?]>([])
        let ticks = Mutex(0)
        let events = engine.events()
        let watch = Task {
            for await event in events {
                guard case .transfer(_, let message, let fraction) = event else { continue }
                if fraction == nil {
                    let item = await engine.messages(conversationID: conversation, limit: 20).items.first { $0.id == message }
                    ends.withLock { $0.append(item?.delivery) }
                } else {
                    ticks.withLock { $0 += 1 }
                }
            }
        }
        defer { watch.cancel() }
        let id = Identifiers.makeClientID(nowMs: await engine.nowMs).uuidString
        let sent = await engine.send(
            OutgoingMessage(text: "", attachments: [OutgoingAttachment(kind: .photo, file: picks.photo())]), id: id, sentAt: Date(),
            conversationID: conversation
        )
        #expect(sent)
        try await eventually("the end is told", seconds: 30) { !ends.withLock { $0.isEmpty } }
        #expect(ends.withLock { $0 } == [.failed], "told once, with the message already failed")
        #expect(ticks.withLock { $0 } > 0)
        await pair.stop()
    }
}
