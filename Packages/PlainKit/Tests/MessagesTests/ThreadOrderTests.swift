import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// A thread's order is the same on every phone in it (docs/state-rules.md, "Messages: thread
/// order"): the server's sequence decides, and a message written before the other side accepted
/// a request keeps its place before the reply that accepted it.
@Suite(.serialized) struct ThreadOrderTests {
    private func stop(_ pair: Pair) async { await pair.stop() }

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
        try await eventually("both have both") {
            let (a, b) = await same(pair)
            return a.count == 2 && b.count == 2
        }
        let (a, b) = await same(pair)
        #expect(b == ["first", "reply"])
        #expect(a == b, "the requester's phone: \(a)")
        await stop(pair)
    }

    /// Added as a friend (the request's one message is the add's own, empty `met`), the first
    /// words go before the other side accepts and wait for it; the other side accepts and replies
    /// at once. Both phones show the first words first.
    @Test func wordsWrittenBeforeAnAddIsAcceptedStayBeforeTheReply() async throws {
        let pair = try await Pair.make(requests: true)
        // A fresh third person, added the Add Friends way.
        let cat = await TestDevice.make(transport: pair.server, baseURL: Pair.base, secret: "x")
        try await cat.signUp(name: "cat", handle: "cat")
        await cat.engine.setActive(true)
        try await eventually("cat online") { await cat.probe.connection == .connected }
        let chat = try await pair.ana.engine.add(try await pair.ana.engine.check(handle: "cat", k: nil, scanned: false), n: nil).lowercased()
        try await eventually("the request arrives") { await cat.probe.requests.contains { $0.id == chat } }
        _ = await pair.ana.send("first", in: chat)
        try await Task.sleep(for: .milliseconds(300))
        try await cat.acceptRequest(chat)
        _ = await cat.send("reply", in: chat)
        try await eventually("both have both", seconds: 30) {
            let a = await pair.ana.said(in: chat), c = await cat.said(in: chat)
            return a.count == 2 && c.count == 2
        }
        let a = await pair.ana.said(in: chat), c = await cat.said(in: chat)
        #expect(a == c, "requester \(a), accepter \(c)")
        #expect(a == ["first", "reply"], "requester \(a)")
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
        try await eventually("ana has both") { await pair.ana.texts(in: pair.conversation).count == 2 }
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
        try await Task.sleep(for: .milliseconds(200))
        try await pair.ben.acceptRequest(pair.conversation)
        _ = await pair.ben.send("reply", in: pair.conversation)
        try await eventually("both have all four", seconds: 30) {
            let (a, b) = await same(pair)
            return a.count == 4 && b.count == 4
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
        await pair.ana.engine.setActive(false)
        _ = await pair.ana.send("offline", in: pair.conversation)
        _ = await pair.ben.send("meanwhile", in: pair.conversation)
        try await eventually("ben's is on the server") { await pair.ben.texts(in: pair.conversation).count == 2 }
        await pair.ana.engine.setActive(true)
        try await eventually("both have all three", seconds: 30) {
            let (a, b) = await same(pair)
            return a.count == 3 && b.count == 3
        }
        try await eventually("the same order") {
            let (a, b) = await same(pair)
            return a == b
        }
        await stop(pair)
    }
}
