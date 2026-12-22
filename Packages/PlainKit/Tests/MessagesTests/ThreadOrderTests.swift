import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// A thread's order is the same on every phone in it (docs/state-rules.md, "Messages: thread
/// order"): the server's sequence decides. A request's own message has its place from the start;
/// words held for the accept take theirs when they go, so a reply sent before that comes first,
/// on both phones (LiveThreadOrderTests shows the same on the real server).
@Suite(.serialized) struct ThreadOrderTests {
    private func stop(_ pair: Pair) async { await pair.stop() }

    /// At least `count` of the device's messages wait for the accept (the server answered
    /// `request_pending`; one sent after it may still be queued behind it).
    private func held(_ d: TestDevice, count: Int) async throws {
        try await eventually("held for the accept") {
            let store = await d.engine.store
            let n: Int64? = (try? await store?.read { db -> Int64? in
                try db.int("SELECT count(*) FROM outbox WHERE kind = 0 AND state = 0 AND last_error = 'request_pending'")
            }) ?? nil
            return (n ?? 0) >= Int64(count)
        }
    }

    /// Every message of the conversation on these phones has the server's place: none still
    /// sorts as one on its way (a phone can have the other's message before its own answer).
    private func placed(_ conversation: String, on devices: TestDevice...) async -> Bool {
        for d in devices {
            let store = await d.engine.store
            let waiting = (try? await store?.read { db -> Int64? in
                try db.int(
                    "SELECT count(*) FROM message m JOIN conversation c ON c.id = m.conversation_id WHERE lower(c.server_id) = lower(?) AND m.sort_key >= ?",
                    [conversation, Int64(1) << 62]
                )
            }) ?? nil
            guard waiting == 0 else { return false }
        }
        return true
    }

    /// The order both phones show, by words.
    private func same(_ pair: Pair) async -> ([String], [String]) {
        (await pair.ana.texts(in: pair.conversation), await pair.ben.texts(in: pair.conversation))
    }

    /// The requester's first message, then the other side accepts and replies at once: both
    /// phones show the first message first.
    @Test func aRequestsFirstMessageStaysBeforeTheReplyThatAcceptsIt() async throws {
        let pair = try await Pair.make(requests: true)
        _ = await pair.ana.send("first", in: pair.conversation)
        try await eventually("the request arrives") { await pair.ben.texts(in: pair.conversation) == ["first"] }
        try await pair.ben.acceptRequest(pair.conversation)
        _ = await pair.ben.send("reply", in: pair.conversation)
        try await eventually("both have both, placed") {
            let (a, b) = await same(pair)
            let placed = await placed(pair.conversation, on: pair.ana, pair.ben)
            return a.count == 2 && b.count == 2 && placed
        }
        let (a, b) = await same(pair)
        #expect(b == ["first", "reply"])
        #expect(a == b, "the requester's phone: \(a)")
        await stop(pair)
    }

    /// Added as a friend (the request's one message is the add's own, empty `met`), the first
    /// words wait for the accept; the other side accepts and replies at once. Which goes first
    /// is the server's to say (the release races the reply); both phones show the same.
    @Test func wordsWrittenBeforeAnAddIsAcceptedTakeOnePlaceOnBothPhones() async throws {
        let pair = try await Pair.make(requests: true)
        // A fresh third person, added the Add Friends way.
        let cat = await TestDevice.make(transport: pair.server, baseURL: Pair.base, secret: "x")
        try await cat.signUp(name: "cat", handle: "cat")
        await cat.engine.setActive(true)
        try await eventually("cat online") { await cat.probe.connection == .connected }
        let chat = try await pair.ana.engine.add(try await pair.ana.engine.check(handle: "cat", k: nil, scanned: false), n: nil).lowercased()
        try await eventually("the request arrives") { await cat.probe.requests.contains { $0.id == chat } }
        _ = await pair.ana.send("first", in: chat)
        try await held(pair.ana, count: 1)
        try await cat.acceptRequest(chat)
        _ = await cat.send("reply", in: chat)
        try await eventually("both have both, placed", seconds: 30) {
            let a = await pair.ana.said(in: chat), c = await cat.said(in: chat)
            let placed = await placed(chat, on: pair.ana, cat)
            return a.count == 2 && c.count == 2 && placed
        }
        let a = await pair.ana.said(in: chat), c = await cat.said(in: chat)
        #expect(a == c, "requester \(a), accepter \(c)")
        #expect(Set(a) == ["first", "reply"], "requester \(a)")
        await cat.engine.setActive(false)
        await cat.probe.stop()
        await stop(pair)
    }

    /// The same while the requester's phone is away: it learns of the accept and the reply together.
    @Test func aRequestsFirstMessageStaysFirstWhenTheRequesterWasAway() async throws {
        let pair = try await Pair.make(requests: true)
        _ = await pair.ana.send("first", in: pair.conversation)
        try await eventually("the request arrives") { await pair.ben.texts(in: pair.conversation) == ["first"] }
        await pair.ana.engine.setActive(false)
        try await pair.ben.acceptRequest(pair.conversation)
        _ = await pair.ben.send("reply", in: pair.conversation)
        try await eventually("ben has both") { await pair.ben.texts(in: pair.conversation).count == 2 }
        await pair.ana.engine.setActive(true)
        try await eventually("ana has both, placed") {
            let count = await pair.ana.texts(in: pair.conversation).count
            let placed = await placed(pair.conversation, on: pair.ana, pair.ben)
            return count == 2 && placed
        }
        let (a, b) = await same(pair)
        #expect(b == ["first", "reply"])
        #expect(a == b, "the requester's phone: \(a)")
        await stop(pair)
    }

    /// More written while the request waits: they go at the accept, and both phones agree on
    /// where they stand against the reply.
    @Test func messagesHeldForTheAcceptTakeOnePlaceOnBothPhones() async throws {
        let pair = try await Pair.make(requests: true)
        _ = await pair.ana.send("first", in: pair.conversation)
        try await eventually("the request arrives") { await pair.ben.texts(in: pair.conversation) == ["first"] }
        _ = await pair.ana.send("second", in: pair.conversation)
        _ = await pair.ana.send("third", in: pair.conversation)
        try await held(pair.ana, count: 1)
        try await pair.ben.acceptRequest(pair.conversation)
        _ = await pair.ben.send("reply", in: pair.conversation)
        try await eventually("both have all four, placed", seconds: 30) {
            let (a, b) = await same(pair)
            let placed = await placed(pair.conversation, on: pair.ana, pair.ben)
            return a.count == 4 && b.count == 4 && placed
        }
        let (a, b) = await same(pair)
        #expect(a == b, "ana \(a), ben \(b)")
        #expect(a.first == "first")
        await stop(pair)
    }

    /// Sent offline, delivered after newer messages came in: one place, the same on both phones.
    @Test func aMessageSentOfflineTakesOnePlaceOnBothPhones() async throws {
        let pair = try await Pair.make()
        _ = await pair.ana.send("hello", in: pair.conversation)
        try await eventually("ben has it") { await pair.ben.texts(in: pair.conversation) == ["hello"] }
        // Ana's sends fail as with no network until she is back.
        await pair.server.holdBundles(of: "ana", true)
        await pair.ana.engine.setActive(false)
        _ = await pair.ana.send("offline", in: pair.conversation)
        _ = await pair.ben.send("meanwhile", in: pair.conversation)
        try await eventually("ben's is on the server, Ana's is not") {
            let texts = await pair.ben.texts(in: pair.conversation)
            let placed = await placed(pair.conversation, on: pair.ben)
            return texts == ["hello", "meanwhile"] && placed
        }
        await pair.server.holdBundles(of: "ana", false)
        await pair.ana.engine.setActive(true)
        try await eventually("both have all three", seconds: 30) {
            let (a, b) = await same(pair)
            return a.count == 3 && b.count == 3
        }
        try await eventually("the same order, placed") {
            let (a, b) = await same(pair)
            let placed = await placed(pair.conversation, on: pair.ana, pair.ben)
            return a == b && placed
        }
        // The server took Ben's first: Ana's goes after it on both phones.
        #expect(await same(pair).0 == ["hello", "meanwhile", "offline"])
        await stop(pair)
    }
}
