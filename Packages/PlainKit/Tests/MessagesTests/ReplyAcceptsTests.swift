import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// Replying in a DM request accepts it (api §8), whatever the reply carries.
@Suite(.serialized) struct ReplyAcceptsTests {
    private let media = MediaTests()

    enum Reply: String, CaseIterable, Sendable { case text, card, photo, video, file }

    /// A request for Ben from the DM's creation (the server's rule), before Ana's message lands:
    /// Ben's phone holds "hi" before he replies, or his reply may take the first seq and Ana
    /// rightly reads it first.
    private func request() async throws -> Pair {
        let pair = try await Pair.make(requests: true)
        _ = await pair.ana.send("hi", in: pair.conversation)
        try await eventually("Ben's request") { await pair.ben.probe.requests.contains { $0.id == pair.conversation && $0.direction == .incoming } }
        try await eventually("Ana's message in Ben's request") { await pair.ben.texts(in: pair.conversation) == ["hi"] }
        return pair
    }

    private func state(_ d: TestDevice, _ conversation: String) async -> Int64? {
        let store = await d.engine.store
        return (try? await store?.read { db in try db.int("SELECT state FROM conversation WHERE server_id = ?", [conversation]) }) ?? nil
    }

    private func send(_ reply: Reply, _ pair: Pair, _ picks: MediaTests.Picks) async throws -> String {
        let ben = pair.ben, conversation = pair.conversation
        switch reply {
        case .text:
            _ = await ben.send("hello back", in: conversation)
            return "hello back"
        case .card:
            let jpeg = try Data(contentsOf: picks.photo(600, 400))
            let card = MessageCard(url: URL(string: "https://example.com/trail")!, title: "The trail", imageAspect: 1.5)
            let id = Identifiers.makeClientID(nowMs: await ben.engine.nowMs).uuidString
            #expect(await ben.engine.send(OutgoingMessage(text: "this one", card: card, cardImage: jpeg), id: id, sentAt: Date(), conversationID: conversation))
            return "card:https://example.com/trail:this one"
        case .photo:
            _ = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], text: "look", from: ben, in: conversation)
            return "media:1:look"
        case .video:
            let clip = OutgoingAttachment(
                kind: .video, file: picks.file("clip.mp4", bytes: 50_000), mimeType: "video/mp4", width: 1280, height: 720, durationMs: 2_000,
                isPrepared: true
            )
            _ = await media.send([clip], from: ben, in: conversation)
            return "media:1:"
        case .file:
            _ = await media.send([OutgoingAttachment(kind: .file, file: picks.file("a.pdf", bytes: 3000), name: "a.pdf")], from: ben, in: conversation)
            return "file:a.pdf:"
        }
    }

    @Test(arguments: Reply.allCases) func aReplyOfEveryKindAcceptsTheRequest(_ reply: Reply) async throws {
        let pair = try await request()
        let picks = MediaTests.Picks()
        #expect(await state(pair.ben, pair.conversation) == StoredConversationState.request.rawValue)
        let line = try await send(reply, pair, picks)
        // In the transaction that stores the reply.
        #expect(await state(pair.ben, pair.conversation) == StoredConversationState.active.rawValue)
        try await eventually("Ana gets the reply", seconds: 30) { await pair.ana.texts(in: pair.conversation) == ["hi", line] }
        try await eventually("no longer a request for Ben") {
            await !pair.ben.probe.requests.contains { $0.id == pair.conversation }
        }
        try await eventually("Ana no longer waits") {
            await pair.ana.probe.conversations.first { $0.id == pair.conversation }?.isWaitingForAccept == false
        }
        let store = try #require(await pair.ben.engine.store)
        try await eventually("Ben's outbox is empty") { ((try? await store.read { db in try db.int("SELECT count(*) FROM outbox WHERE kind = 0") }) ?? nil) == 0 }
        if reply == .card {
            // The request was accepted before the picture was reserved.
            #expect(await pair.server.reservedKinds.contains("card_image"))
        }
        await pair.stop()
    }

    @Test func aProfilePhotoUploadNeverAccepts() async throws {
        let pair = try await request()
        let picks = MediaTests.Picks()
        let jpeg = try Data(contentsOf: picks.photo(300, 300))
        let id = try #require(ID16(uuidString: pair.conversation))
        await #expect(throws: (any Error).self) { _ = try await pair.ben.engine.uploadSealed(jpeg, conversation: id, kind: .image) }
        #expect(await pair.server.count("/accept") == 0)
        #expect(await state(pair.ben, pair.conversation) == StoredConversationState.request.rawValue)
        await pair.stop()
    }
}
