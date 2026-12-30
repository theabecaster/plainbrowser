import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// What can't go into a DM request until the other side accepts (api §8, §9: one message, its link
/// card's picture only, no photos or files): it waits, never "Not sent", and goes by itself at the
/// accept.
@Suite(.serialized) struct PendingRequestSendTests {
    private let media = MediaTests()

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
        // Nothing asks again by itself, and nothing fails while it waits.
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

    /// The `request_accepted` row never reaches Ana. A photo still pending at a connect stays held,
    /// and is not sealed again.
    @Test func aHeldPhotoGoesAtTheNextConnectWhenTheAcceptWasMissed() async throws {
        let pair = try await request()
        let picks = MediaTests.Picks()
        let photo = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: pair.ana, in: pair.conversation)
        try await eventually("held") { await outbox(pair.ana) == ["6/\(MessagesEngine.uploadHeld)"] }
        // Still a request: the conversation's state is asked, nothing is uploaded.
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

    @Test func aPhotoAnEarlierBuildFailedWaitsInstead() async throws {
        let pair = try await request()
        let picks = MediaTests.Picks()
        let photo = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: pair.ana, in: pair.conversation)
        try await eventually("held") { await outbox(pair.ana) == ["6/\(MessagesEngine.uploadHeld)"] }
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

    private func sendCard(_ pair: Pair) async throws -> String {
        let picks = MediaTests.Picks()
        let jpeg = try Data(contentsOf: picks.photo(600, 400))
        let card = MessageCard(url: URL(string: "https://example.com/trail")!, title: "The trail", caption: "A long walk", imageAspect: 1.5)
        let id = Identifiers.makeClientID(nowMs: await pair.ana.engine.nowMs).uuidString
        #expect(await pair.ana.engine.send(OutgoingMessage(text: "this one", card: card, cardImage: jpeg), id: id, sentAt: Date(), conversationID: pair.conversation))
        try await eventually("Ben's request carries the link") { await pair.ben.texts(in: pair.conversation) == ["card:https://example.com/trail:this one"] }
        try await eventually("the request's preview") { await pair.ben.probe.requests.first { $0.id == pair.conversation }?.direction == .incoming }
        try await eventually("sent") { await [.sent, .delivered, .read].contains(delivery(id, pair)) }
        return id
    }

    private func shown(_ id: String, on device: TestDevice, _ pair: Pair) async -> MessageCard? {
        if case .card(let card, _)? = await media.item(id, on: device, in: pair.conversation)?.content { card } else { nil }
    }

    /// Ben sees it before he accepts, in the conversation and on the request itself, and can report
    /// it.
    @Test func aLinkCardGoesAsTheRequestsMessageWithItsPicture() async throws {
        let pair = try await Pair.make(requests: true)
        let id = try await sendCard(pair)
        do {
            try await eventually("Ben's card has its picture") { await shown(id, on: pair.ben, pair)?.imageFile != nil }
        } catch {
            // For the failure message.
            let store = await pair.ben.engine.store
            let rows: [String] = (try? await store?.read { db in
                try Row.fetchAll(db, sql: "SELECT message_id, kind, direction, state, server_id, file_name FROM attachment").map { "\($0)" }
            }) ?? []
            let fetches = await pair.server.requests.filter { $0.contains("attachment") || $0.contains("download") }
            print("DUMP card picture: downloads=\(await pair.server.downloads.values.reduce(0, +)) ben attachments \(rows) requests \(fetches.suffix(12)) conn=\(await pair.ben.probe.connection)")
            throw error
        }
        let theirs = try #require(await shown(id, on: pair.ben, pair)), mine = try #require(await shown(id, on: pair.ana, pair))
        #expect(theirs.title == "The trail" && theirs.imageAspect == 1.5)
        #expect(mine.imageAspect == 1.5 && mine.imageFile != nil)
        try await eventually("the request shows the card with its picture") {
            let request = await pair.ben.probe.requests.first { $0.id == pair.conversation }
            return request?.card?.title == "The trail" && request?.card?.imageFile != nil && request?.text == "this one"
        }
        #expect(await pair.server.reservedKinds == ["card_image"])
        let message = try #require(await media.item(id, on: pair.ben, in: pair.conversation))
        #expect(try await pair.ben.engine.report(
            conversationID: pair.conversation, category: 1, note: "", reportedAccountIDs: [await pair.ana.accountID], chosenMessageIDs: [message.id],
            contextMessageIDs: [], seenThroughSeq: nil
        ))
        #expect(await pair.server.count("POST /v1/reports") == 1)
        await pair.stop()
    }

    /// The outbox looks while the card's picture is still going up. On the test clock its 60 s wait
    /// ends in 5 ms, so it must stand still meanwhile (`Pair.make`'s hold), or the card leaves
    /// bare.
    @Test func aCardWhoseOutboxLooksDuringItsUploadStillGoesWithItsPicture() async throws {
        let pair = try await Pair.make(requests: true)
        await pair.server.hold("PUT /bucket/")
        let picks = MediaTests.Picks()
        let jpeg = try Data(contentsOf: picks.photo(600, 400))
        let card = MessageCard(url: URL(string: "https://example.com/trail")!, title: "The trail", caption: "A long walk", imageAspect: 1.5)
        let id = Identifiers.makeClientID(nowMs: await pair.ana.engine.nowMs).uuidString
        let ana = pair.ana.engine, conversation = pair.conversation
        let send = Task { await ana.send(OutgoingMessage(text: "this one", card: card, cardImage: jpeg), id: id, sentAt: Date(), conversationID: conversation) }
        do {
            try await eventually("the picture is going up") { await pair.server.waitingCount("PUT /bucket/") == 1 }
            // Its wait for the card reaches the hold, or (with no hold) ends and sends the card
            // bare.
            await ana.wakeOutbox()
            try await eventually("the outbox waits for the card, or sent it") {
                if pair.pictureWait.holding > 0 { return true }
                return await shown(id, on: pair.ben, pair) != nil
            }
            // The clock is shared, so Ben's own waits see Ana's card wait too.
            let benKey = await pair.ben.engine.currentSessionKey, now = Int64(pair.clock.now)
            #expect(await MessagesEngine.$bound.withValue(benKey) { await TestDevice.cardWaitsForItsPicture(pair.ana.engine, now: now) })
        } catch {
            await pair.server.release("PUT /bucket/")
            throw error
        }
        await pair.server.release("PUT /bucket/")
        #expect(await send.value)
        try await eventually("Ben's card has its picture") { await shown(id, on: pair.ben, pair)?.imageFile != nil }
        await pair.stop()
    }

    /// The upload outlasts the card's wait (`FixedChoices.messagesCardUploadWait`): the card goes
    /// without its picture, and Ana's bubble must not keep one Ben never got.
    @Test func aPictureWhoseUploadOutlastsTheWaitLeavesBothSidesAlike() async throws {
        let pair = try await Pair.make(requests: true)
        await pair.server.hold("PUT /bucket/")
        let picks = MediaTests.Picks()
        let jpeg = try Data(contentsOf: picks.photo(600, 400))
        let card = MessageCard(url: URL(string: "https://example.com/trail")!, title: "The trail", caption: "A long walk", imageAspect: 1.5)
        let id = Identifiers.makeClientID(nowMs: await pair.ana.engine.nowMs).uuidString
        let ana = pair.ana.engine, conversation = pair.conversation
        let send = Task { await ana.send(OutgoingMessage(text: "this one", card: card, cardImage: jpeg), id: id, sentAt: Date(), conversationID: conversation) }
        try await eventually("the picture is going up") { await pair.server.waitingCount("PUT /bucket/") == 1 }
        pair.clock.advance(FixedChoices.messagesCardUploadWait + 1)
        await ana.wakeOutbox()
        try await eventually("Ben has the card") { await shown(id, on: pair.ben, pair) != nil }
        await pair.server.release("PUT /bucket/")
        #expect(await send.value)
        // The late case, not the failed upload's.
        try await eventually("the late picture is on the server") { await pair.server.finalObjects.count == 1 }
        try await eventually("Ana's send settled") { await [.sent, .delivered, .read].contains(delivery(id, pair)) }
        try await eventually("Ana's card drops the picture Ben never got") {
            let mine = await shown(id, on: pair.ana, pair)
            return mine != nil && mine?.imageFile == nil && mine?.imageAspect == nil
        }
        let theirs = try #require(await shown(id, on: pair.ben, pair))
        #expect(theirs.imageFile == nil && theirs.imageAspect == nil)
        #expect(await pair.server.downloads.isEmpty, "Ben fetched a picture his card does not name")
        let store = try #require(await pair.ana.engine.store)
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM attachment WHERE kind = 2 AND direction = 1") } == 0,
                "Ana kept the row of a picture her card never carried")
        await pair.stop()
    }

    /// A server that takes no picture into a request: the card still goes, and Ana's own bubble
    /// keeps no room for a picture that is not coming.
    @Test func anOldServerTakesTheCardWithoutItsPicture() async throws {
        let pair = try await Pair.make(requests: true)
        await pair.server.setRefusesRequestCardImages(true)
        let id = try await sendCard(pair)
        let theirs = try #require(await shown(id, on: pair.ben, pair)), mine = try #require(await shown(id, on: pair.ana, pair))
        #expect(theirs.title == "The trail" && theirs.caption == "A long walk" && theirs.imageAspect == nil && theirs.imageFile == nil)
        #expect(mine.title == "The trail" && mine.imageAspect == nil && mine.imageThumb == nil && mine.imageFile == nil)
        #expect(await pair.ben.probe.requests.first { $0.id == pair.conversation }?.card?.imageFile == nil)
        #expect(await pair.server.reservedKinds.isEmpty)
        await pair.stop()
    }
}
