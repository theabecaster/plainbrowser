import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// What can't go into a DM request until the other side accepts (api §8, §9: one message, no
/// photos, files or card pictures): it waits, calmly, and goes by itself at the accept. Never
/// "Not sent" (owner 2026-12-07: "cant send messages they aren't going through to Gabriela").
@Suite(.serialized) struct PendingRequestSendTests {
    private let media = MediaTests()

    /// A request to Ben with its one message sent.
    private func request() async throws -> Pair {
        let pair = try await Pair.make(requests: true)
        _ = await pair.ana.send("hi", in: pair.conversation)
        try await eventually("Ben's request") { await pair.ben.texts(in: pair.conversation) == ["hi"] }
        return pair
    }

    private func delivery(_ id: String, _ pair: Pair) async -> MessageItem.Delivery? {
        await media.item(id, on: pair.ana, in: pair.conversation)?.delivery
    }

    private func outbox(_ d: TestDevice) async -> [String] {
        let store = await d.engine.store
        return (try? await store?.read { db in
            try Row.fetchAll(db, sql: "SELECT state, last_error FROM outbox WHERE kind = 0 ORDER BY id").map {
                "\($0["state"] as Int64)/\(($0["last_error"] as String?) ?? "-")"
            }
        }) ?? []
    }

    /// A photo and a file sent into a request wait for the accept, with the text sent after them
    /// behind them, and all go in order when Ben accepts. Nothing ever shows as failed.
    @Test func photosAndFilesWaitForTheAcceptAndGoInOrder() async throws {
        let pair = try await request()
        let picks = MediaTests.Picks()
        let photo = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], text: "look", from: pair.ana, in: pair.conversation)
        try await eventually("the photo is held") { await outbox(pair.ana) == ["6/\(MessagesEngine.uploadHeld)"] }
        #expect(await delivery(photo, pair) == .waitingForAccept)
        let file = await media.send(
            [OutgoingAttachment(kind: .file, file: picks.file("a.pdf", bytes: 3000), name: "a.pdf")], from: pair.ana, in: pair.conversation
        )
        let after = await pair.ana.send("after", in: pair.conversation)
        try await eventually("the file is held") { await outbox(pair.ana).prefix(2) == ["6/\(MessagesEngine.uploadHeld)", "6/\(MessagesEngine.uploadHeld)"] }
        // Held means held: nothing asks again by itself, and nothing fails while it waits.
        let asked = await pair.server.count("POST /v1/attachments")
        try await Task.sleep(for: .milliseconds(300))
        #expect(await pair.server.count("POST /v1/attachments") == asked)
        for id in [photo, file, after] { #expect(await delivery(id, pair) == .waitingForAccept) }
        #expect(await pair.ana.probe.conversations.first { $0.id == pair.conversation }?.isWaitingForAccept == true)
        #expect(await pair.ben.texts(in: pair.conversation) == ["hi"])

        try await pair.ben.acceptRequest(pair.conversation)
        try await eventually("all three reach Ben, in order", seconds: 30) {
            await pair.ben.texts(in: pair.conversation) == ["hi", "media:1:look", "file:a.pdf:", "after"]
        }
        try await eventually("sent") { await [.sent, .delivered, .read].contains(delivery(after, pair)) }
        try await eventually("no longer waits") {
            await pair.ana.probe.conversations.first { $0.id == pair.conversation }?.isWaitingForAccept == false
        }
        await pair.stop()
    }

    /// Ben accepts, but the `request_accepted` row never reaches Ana: her held photo goes at her
    /// next connect. One still pending at a connect stays held, and is not sealed again.
    @Test func aHeldPhotoGoesAtTheNextConnectWhenTheAcceptWasMissed() async throws {
        let pair = try await request()
        let picks = MediaTests.Picks()
        let photo = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: pair.ana, in: pair.conversation)
        try await eventually("held") { await outbox(pair.ana) == ["6/\(MessagesEngine.uploadHeld)"] }
        // Still a request at a connect: asked (the conversation's state), not uploaded.
        let asked = await pair.server.count("POST /v1/attachments")
        let connects = await pair.server.streamConnects
        await pair.server.dropStreams()
        try await eventually("connected again") {
            let again = await pair.server.streamConnects > connects, connection = await pair.ana.probe.connection
            return again && connection == .connected
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await pair.server.count("POST /v1/attachments") == asked)
        #expect(await delivery(photo, pair) == .waitingForAccept)

        await pair.server.loseRequestAccepted(true)
        try await pair.ben.acceptRequest(pair.conversation)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await delivery(photo, pair) == .waitingForAccept)
        await pair.server.dropStreams()
        try await eventually("released at the connect", seconds: 30) { await pair.ben.texts(in: pair.conversation) == ["hi", "media:1:"] }
        try await eventually("no longer waits") {
            await pair.ana.probe.conversations.first { $0.id == pair.conversation }?.isWaitingForAccept == false
        }
        await pair.stop()
    }

    /// A photo an earlier build failed for a request not accepted yet ("Not sent") waits for the
    /// accept after the update, without a tap.
    @Test func aPhotoAnEarlierBuildFailedWaitsInstead() async throws {
        let pair = try await request()
        let picks = MediaTests.Picks()
        let photo = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: pair.ana, in: pair.conversation)
        try await eventually("held") { await outbox(pair.ana) == ["6/\(MessagesEngine.uploadHeld)"] }
        // As the earlier build left it.
        let store = try #require(await pair.ana.engine.store)
        try await store.write { db in
            try db.execute(sql: "UPDATE outbox SET state = 3, last_error = 'request_pending' WHERE kind = 0")
            try db.execute(sql: "UPDATE message SET state = 2 WHERE state = 0")
        }
        await pair.server.dropStreams()
        try await eventually("held, not failed") { await outbox(pair.ana) == ["6/\(MessagesEngine.uploadHeld)"] }
        #expect(await delivery(photo, pair) == .waitingForAccept)
        try await pair.ben.acceptRequest(pair.conversation)
        try await eventually("it reaches Ben", seconds: 30) { await pair.ben.texts(in: pair.conversation) == ["hi", "media:1:"] }
        await pair.stop()
    }

    /// A link's card sent as the request's message goes without its picture (a request takes no
    /// attachment): Ben sees the request with the link's title, and Ana's own bubble shows the
    /// card the same way, with no room kept for a picture that is not coming.
    @Test func aLinkCardGoesAsTheRequestsMessageWithoutItsPicture() async throws {
        let pair = try await Pair.make(requests: true)
        let picks = MediaTests.Picks()
        let jpeg = try Data(contentsOf: picks.photo(600, 400))
        let card = MessageCard(url: URL(string: "https://example.com/trail")!, title: "The trail", caption: "A long walk", imageAspect: 1.5)
        let id = Identifiers.makeClientID(nowMs: await pair.ana.engine.nowMs).uuidString
        #expect(await pair.ana.engine.send(OutgoingMessage(text: "this one", card: card, cardImage: jpeg), id: id, sentAt: Date(), conversationID: pair.conversation))
        try await eventually("Ben's request carries the link") { await pair.ben.texts(in: pair.conversation) == ["card:https://example.com/trail:this one"] }
        try await eventually("the request's preview") { await pair.ben.probe.requests.first { $0.id == pair.conversation }?.direction == .incoming }
        try await eventually("sent") { await [.sent, .delivered, .read].contains(delivery(id, pair)) }
        func shown(_ device: TestDevice) async -> MessageCard? {
            if case .card(let card, _)? = await media.item(id, on: device, in: pair.conversation)?.content { card } else { nil }
        }
        let theirs = try #require(await shown(pair.ben)), mine = try #require(await shown(pair.ana))
        #expect(theirs.title == "The trail" && theirs.caption == "A long walk" && theirs.imageAspect == nil && theirs.imageFile == nil)
        #expect(mine.title == "The trail" && mine.imageAspect == nil && mine.imageThumb == nil && mine.imageFile == nil)
        // The server never got a picture for the request.
        #expect(await pair.server.reservedKinds.isEmpty)
        await pair.stop()
    }
}
