import Foundation
@testable import Messages
import MessagesCore
import Testing

/// A request not accepted yet, on a real server with a real bucket (the dev server:
/// `PLAIN_MESSAGES_TEST_URL`, `PLAIN_DEV_AUTH_SECRET`, `PLAIN_MESSAGES_TEST_BUCKET=1`; skipped
/// without them): the link's card goes as the request's message with its picture, the text
/// and the photo sent after it wait, never failed, and all go in order at the accept.
@Suite(.serialized)
struct LivePendingRequestTests {
    @Test(.enabled(if: LiveMediaTests.enabled))
    func whatWaitsForTheAcceptGoesAtTheAccept() async throws {
        let url = try #require(LiveMediaTests.url), secret = try #require(LiveMediaTests.secret)
        let run = String(UInt64(Date().timeIntervalSince1970 * 1000) % 100_000_000, radix: 36)
        let ana = await TestDevice.make(transport: URLSessionTransport(), baseURL: url, secret: secret)
        let ben = await TestDevice.make(transport: URLSessionTransport(), baseURL: url, secret: secret)
        defer {
            Task {
                try? await ana.engine.signOut()
                try? await ben.engine.signOut()
            }
        }
        try await ana.signUp(name: "mp_ana_\(run)", handle: "mpana\(run)")
        try await ben.signUp(name: "mp_ben_\(run)", handle: "mpben\(run)")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        try await eventually("both streams", seconds: 20) {
            let a = await ana.probe.connection, b = await ben.probe.connection
            return a == .connected && b == .connected
        }
        let media = MediaTests(), picks = MediaTests.Picks()
        let found = try await ana.engine.lookUp(handle: "mpben\(run)")
        let conversation = try await ana.engine.openConversation(withAccount: found.id)
        @Sendable func delivery(_ id: String) async -> MessageItem.Delivery? { await media.item(id, on: ana, in: conversation)?.delivery }

        // The request's message: a link's card, with its picture (owner, 2026-12-07).
        let jpeg = try Data(contentsOf: picks.photo(600, 400))
        let card = MessageCard(url: URL(string: "https://example.com/trail")!, title: "The trail", imageAspect: 1.5)
        let link = Identifiers.makeClientID(nowMs: await ana.engine.nowMs).uuidString
        #expect(await ana.engine.send(OutgoingMessage(text: "this one", card: card, cardImage: jpeg), id: link, sentAt: Date(), conversationID: conversation))
        try await eventually("Ben's request carries the link", seconds: 30) {
            let asked = await ben.probe.requests.contains { $0.id == conversation && $0.direction == .incoming }
            let texts = await ben.texts(in: conversation)
            return asked && texts == ["card:https://example.com/trail:this one"]
        }
        @Sendable func shown(_ device: TestDevice) async -> MessageCard? {
            if case .card(let card, _)? = await media.item(link, on: device, in: conversation)?.content { card } else { nil }
        }
        try await eventually("Ben's card has its picture", seconds: 30) { await shown(ben)?.imageFile != nil }
        let theirs = try #require(await shown(ben)), mine = try #require(await shown(ana))
        #expect(theirs.title == "The trail" && theirs.imageAspect == 1.5)
        #expect(mine.imageAspect == 1.5 && mine.imageFile != nil)
        try await eventually("the link is sent", seconds: 20) { await [.sent, .delivered, .read].contains(delivery(link)) }

        // A second message and a photo wait: held, never failed.
        let text = await ana.send("Are you there?", in: conversation)
        let photo = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], text: "look", from: ana, in: conversation)
        try await eventually("both wait for the accept", seconds: 30) {
            let store = await ana.engine.store
            let held = (try? await store?.read { db in
                try db.int("SELECT count(*) FROM outbox WHERE kind = 0 AND ((state = 0 AND last_error = 'request_pending') OR (state = 6 AND last_error = ?))", [MessagesEngine.uploadHeld])
            }) ?? nil
            return held == 2
        }
        #expect(await delivery(text) == .waitingForAccept)
        #expect(await delivery(photo) == .waitingForAccept)
        #expect(await ana.probe.conversations.first { $0.id == conversation }?.isWaitingForAccept == true)
        #expect(await ben.texts(in: conversation).count == 1)

        // Ben accepts: they go by themselves, in order, the photo with its bytes.
        try await ben.engine.accept(requestID: conversation)
        try await eventually("released after the accept", seconds: 90) {
            await ben.texts(in: conversation) == ["card:https://example.com/trail:this one", "Are you there?", "media:1:look"]
        }
        try await eventually("Ben's photo opens", seconds: 60) {
            MediaTests.media(await media.item(photo, on: ben, in: conversation)).allSatisfy { $0.state == .ready }
        }
        try await eventually("sent", seconds: 20) { await [.sent, .delivered, .read].contains(delivery(photo)) }
        try await eventually("no longer waits", seconds: 20) {
            await ana.probe.conversations.first { $0.id == conversation }?.isWaitingForAccept == false
        }
        await ana.engine.setActive(false)
        await ben.engine.setActive(false)
    }
}
