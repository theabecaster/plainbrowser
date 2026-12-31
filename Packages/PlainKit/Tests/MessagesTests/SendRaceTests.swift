import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// A send on its way while the person unsends it, or while another of their devices deletes its
/// chat (docs/messages-storage.md S6.15).
@Suite(.serialized, .timeLimit(.minutes(3))) struct SendRaceTests {
    enum Refusal: String, CaseIterable {
        case membershipStale, devicesChanged, prekeyStale, notFound, rateLimited, clockAhead
    }

    enum Kind: CaseIterable { case text, file, countdown }

    // MARK: Unsent on its way, then refused

    /// Nobody has a refused message, so one unsent meanwhile goes: it is never sealed again.
    @Test(arguments: Refusal.allCases) func anUnsentMessageIsNotSentAfterARefusal(_ refusal: Refusal) async throws {
        let pair = try await ready()
        await pair.server.hold(Self.bundles, of: "ana")
        let id = await pair.ana.send("oops", in: pair.conversation)
        try await eventually("on its way") { await pair.server.waitingCount(Self.bundles) == 1 }
        try await pair.ana.engine.unsend(messageID: id, conversationID: pair.conversation)
        #expect(await pair.ana.texts(in: pair.conversation) == ["hi", "<unsent>"])
        try await arm(refusal, on: pair)
        await pair.server.release(Self.bundles)
        try await expectNeverSent(id, pair, ana: pair.ana)
        await pair.stop()
    }

    @Test(arguments: Kind.allCases) func nothingOfAnUnsentMessageStays(_ kind: Kind) async throws {
        let pair = try await ready()
        await pair.server.hold(Self.bundles, of: "ana")
        let id = await send(kind, from: pair.ana, in: pair.conversation)
        try await eventually("on its way") { await pair.server.waitingCount(Self.bundles) == 1 }
        try await pair.ana.engine.unsend(messageID: id, conversationID: pair.conversation)
        try await arm(.prekeyStale, on: pair)
        await pair.server.release(Self.bundles)
        try await expectNeverSent(id, pair, ana: pair.ana)
        #expect(await pair.server.countdownMembers.isEmpty)
        #expect(await rows("SELECT count(*) FROM attachment", pair.ana) == 0)
        #expect(await rows("SELECT count(*) FROM countdown", pair.ana) == 0)
        await pair.stop()
    }

    /// The refusal came first: the unsend lands while the message is sealed again.
    @Test func anUnsendWhileSealingAgainStopsIt() async throws {
        let pair = try await ready()
        let ben = try #require(ID16(uuidString: await pair.ben.accountID))
        let devices = "/v1/accounts/\(ben.uuidString)/devices"
        await pair.server.hold(devices)
        try await arm(.prekeyStale, on: pair)
        let id = await pair.ana.send("oops", in: pair.conversation)
        try await eventually("sealing again") { await pair.server.waitingCount(devices) > 0 }
        try await pair.ana.engine.unsend(messageID: id, conversationID: pair.conversation)
        await pair.server.release(devices)
        try await expectNeverSent(id, pair, ana: pair.ana)
        await pair.stop()
    }

    /// The refusal came first: the unsend lands while the message waits for its next try.
    @Test func anUnsendBeforeTheNextTryStopsIt() async throws {
        let p = try await twoPhones()
        await p.server.refuse(Self.bundles, times: 1, status: 429, code: "rate_limited", retryAfter: 600)
        let id = await p.ana.send("oops", in: p.chat)
        try await eventually("waiting") { await rows("SELECT count(*) FROM outbox WHERE attempts = 1", p.ana) == 1 }
        try await p.ana.engine.unsend(messageID: id, conversationID: p.chat)
        #expect(await p.ana.texts(in: p.chat) == ["hello"])
        #expect(await rows("SELECT count(*) FROM outbox", p.ana) == 0)
        _ = await p.ana.send("after", in: p.chat)
        try await eventually("Ben has the next one") { await p.ben.texts(in: p.chat) == ["hello", "after"] }
        await stop(p)
    }

    /// Held for an accept, it would go when the accept comes.
    @Test func anUnsentMessageIsNotHeldForAnAccept() async throws {
        let pair = try await Pair.make(requests: true)
        _ = await pair.ana.send("hi", in: pair.conversation)
        try await eventually("Ben's request") { await pair.ben.texts(in: pair.conversation) == ["hi"] }
        try await eventually("nothing on its way") { await rows("SELECT count(*) FROM outbox", pair.ana) == 0 }
        await pair.server.hold(Self.bundles, of: "ana")
        let id = await pair.ana.send("oops", in: pair.conversation)
        try await eventually("on its way") { await pair.server.waitingCount(Self.bundles) == 1 }
        try await pair.ana.engine.unsend(messageID: id, conversationID: pair.conversation)
        await pair.server.release(Self.bundles)
        try await eventually("gone") { await pair.ana.texts(in: pair.conversation) == ["hi"] }
        try await pair.ben.acceptRequest(pair.conversation)
        try await expectNeverSent(id, pair, ana: pair.ana)
        await pair.stop()
    }

    /// Plain quits between the unsend and the refusal.
    @Test func anUnsentMessageIsNotSentAfterARestart() async throws {
        let server = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-send-race-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let secrets = InMemorySecretStore()
        let ana = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory)
        let ben = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x")
        for (d, name) in [(ana, "ana"), (ben, "ben")] {
            try await d.signUp(name: name, handle: name)
            await d.engine.setActive(true)
        }
        let chat = try await ana.engine.openConversation(withAccount: await ben.accountID)
        _ = await ana.send("hi", in: chat)
        try await eventually("Ben has hi") { await ben.texts(in: chat) == ["hi"] }
        try await eventually("nothing on its way") { await rows("SELECT count(*) FROM outbox", ana) == 0 }
        try await receiptIsIn(for: "hi", from: ana, to: ben, in: chat)
        await server.holdBundles(of: "ana", true)
        let id = await ana.send("oops", in: chat)
        try await eventually("sealed") { await rows("SELECT count(*) FROM outbox WHERE state = 2 AND kind = 0", ana) == 1 }
        try await ana.engine.unsend(messageID: id, conversationID: chat)
        try await ana.engine.closeForTest()
        await ana.probe.stop()
        #expect(await rows("SELECT count(*) FROM outbox", ana) == 1)

        let back = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory)
        try await eventually("Ana is back") { await back.probe.account.isReady }
        #expect(await back.texts(in: chat) == ["hi", "<unsent>"])
        await server.refuse(Self.bundles, times: 1, status: 409, code: "prekey_stale")
        await server.holdBundles(of: "ana", false)
        await back.engine.setActive(true)
        _ = await back.send("after", in: chat)
        try await eventually("Ben has the next one") { await ben.texts(in: chat).last == "after" }
        #expect(await ben.texts(in: chat) == ["hi", "after"])
        try await eventually("gone here") { await back.texts(in: chat) == ["hi", "after"] }
        for d in [back, ben] {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    // MARK: The chat deleted on another device before the answer

    @Test(arguments: Kind.allCases) func aLateAnswerDoesNotKeepAMessageOfADeletedChat(_ kind: Kind) async throws {
        let p = try await twoPhones()
        let id = try await deletedBeforeTheAnswer(p, kind)
        await p.server.releaseAnswers(Self.bundles)
        try await eventually("gone with its chat") { await p.ana.probe.conversations.contains { $0.id == p.chat } == false }
        // Its key is here before its self copy: a handoff record cannot bring it back.
        #expect(await rows("SELECT count(*) FROM replay WHERE hex(client_id) = '\(id.replacing("-", with: "").uppercased())'", p.ana) == 1)
        await p.server.flushHeldSelfCopies()
        try await eventually("nothing on its way") { await rows("SELECT count(*) FROM outbox", p.ana) == 0 }
        for table in ["message", "attachment", "countdown"] { #expect(await rows("SELECT count(*) FROM \(table)", p.ana) == 0, "\(table)") }
        #expect(await p.ben.engine.messages(conversationID: p.chat, limit: 10).items.contains { $0.id == id })
        // The chat starts again with what comes after.
        _ = await p.ben.send("still there?", in: p.chat)
        try await eventually("back") { await p.ana.texts(in: p.chat) == ["still there?"] }
        await stop(p)
    }

    @Test func aMessageAfterTheDeleteStays() async throws {
        let p = try await twoPhones()
        _ = try await deletedBeforeTheAnswer(p, .text)
        let newer = await p.ana.send("newer", in: p.chat)
        try await p.ana.engine.store?.write { db in
            try db.execute(sql: "INSERT INTO hidden_mark (conversation, message) VALUES (?, ?)", arguments: [p.chat, newer])
        }
        await p.server.releaseAnswers(Self.bundles)
        try await eventually("Ben has both") { await p.ben.texts(in: p.chat) == ["hello", "late", "newer"] }
        try await eventually("only the newer one is here") { await p.ana.texts(in: p.chat) == ["newer"] }
        try await eventually("sent") { await p.ana.item("newer", in: p.chat)?.delivery ?? .sending >= .sent }
        #expect(await p.ana.probe.conversations.contains { $0.id == p.chat })
        #expect(await rows("SELECT count(*) FROM hidden_mark", p.ana) == 1)
        await stop(p)
    }

    @Test func anAnswerBeforeTheDeleteGoesWithIt() async throws {
        let p = try await twoPhones()
        _ = await p.ana.send("late", in: p.chat)
        try await eventually("sent") { await p.ana.item("late", in: p.chat)?.delivery ?? .sending >= .sent }
        try await eventually("on the other phone") { await p.other.texts(in: p.chat) == ["hello", "late"] }
        try await p.other.engine.deleteConversation(conversationID: p.chat)
        try await eventually("gone with its chat") { await p.ana.probe.conversations.contains { $0.id == p.chat } == false }
        #expect(await rows("SELECT count(*) FROM message", p.ana) == 0)
        await stop(p)
    }

    /// Its message goes from this phone, and the unsend still reaches the others.
    @Test func anUnsendStillGoesFromADeletedChat() async throws {
        let p = try await twoPhones()
        let id = try await deletedBeforeTheAnswer(p, .countdown)
        try await p.ana.engine.unsend(messageID: id, conversationID: p.chat)
        await p.server.releaseAnswers(Self.bundles)
        try await eventually("unsent on Ben's") { await p.ben.texts(in: p.chat) == ["hello", "<unsent>"] }
        try await eventually("gone with its chat") { await p.ana.probe.conversations.contains { $0.id == p.chat } == false }
        #expect(await rows("SELECT count(*) FROM message", p.ana) == 0)
        #expect(await p.server.countdownMembers.contains { $0.hasPrefix("unsend:") })
        await stop(p)
    }

    /// The unsend waits for its next try when the delete comes.
    @Test func aDeleteDoesNotStopAnUnsendOnItsWay() async throws {
        let p = try await twoPhones()
        let id = await p.ana.send("late", in: p.chat)
        try await eventually("sent") { await p.ana.item("late", in: p.chat)?.delivery ?? .sending >= .sent }
        try await eventually("on the others") {
            let ben = await p.ben.texts(in: p.chat), other = await p.other.texts(in: p.chat)
            return ben == ["hello", "late"] && other == ben
        }
        try await eventually("nothing on its way") { await rows("SELECT count(*) FROM outbox", p.ana) == 0 }
        try await receiptIsIn(for: "late", from: p.ana, to: p.ben, in: p.chat)
        await p.server.refuse(Self.bundles, times: 1, status: 429, code: "rate_limited", retryAfter: 600)
        try await p.ana.engine.unsend(messageID: id, conversationID: p.chat)
        try await eventually("waiting") { await rows("SELECT count(*) FROM outbox WHERE kind = 2 AND attempts = 1", p.ana) == 1 }
        try await p.other.engine.deleteConversation(conversationID: p.chat)
        try await eventually("the delete is here") { await rows("SELECT count(*) FROM message", p.ana) == 0 }
        #expect(await p.ben.texts(in: p.chat) == ["hello", "late"])
        try await p.ana.engine.store?.write { db in try db.execute(sql: "UPDATE outbox SET next_attempt_at = 0") }
        await p.ana.engine.wakeOutbox()
        try await eventually("unsent on Ben's") { await p.ben.texts(in: p.chat) == ["hello", "<unsent>"] }
        await stop(p)
    }

    // MARK: Helpers

    static let bundles = "/v1/bundles"
    static let history = "/v1/history"

    private func rows(_ sql: String, _ d: TestDevice) async -> Int {
        let store = await d.engine.store
        return ((try? await store?.read { db in try db.int(sql) }) ?? nil).map(Int.init) ?? -1
    }

    private func ready() async throws -> Pair {
        let pair = try await Pair.make()
        _ = await pair.ana.send("hi", in: pair.conversation)
        try await eventually("Ben has hi") { await pair.ben.texts(in: pair.conversation) == ["hi"] }
        try await eventually("nothing on its way") { await rows("SELECT count(*) FROM outbox", pair.ana) == 0 }
        try await receiptIsIn(for: "hi", from: pair.ana, to: pair.ben, in: pair.conversation)
        return pair
    }

    private func arm(_ refusal: Refusal, on pair: Pair) async throws {
        let server = pair.server
        switch refusal {
        case .membershipStale:
            let id = try #require(ID16(uuidString: pair.conversation))
            let create = try #require(await pair.ana.engine.chain(of: id)?.receive.first?.commit)
            await server.answerStale(id, version: 1, commits: [(seq: 1, commit: create)], times: 1)
        case .devicesChanged: await server.refuse(Self.bundles, times: 1, status: 409, code: "devices_changed")
        case .prekeyStale: await server.refuse(Self.bundles, times: 1, status: 409, code: "prekey_stale")
        case .notFound: await server.refuse(Self.bundles, times: 1, status: 404, code: "not_found")
        case .rateLimited: await server.refuse(Self.bundles, times: 1, status: 429, code: "rate_limited", retryAfter: 1)
        case .clockAhead: await server.refuse(Self.bundles, times: 1, status: 400, code: "clock_ahead")
        }
    }

    /// Ben gets the message sent after it and never this one, and nothing of it is left on Ana's.
    private func expectNeverSent(_ id: String, _ pair: Pair, ana: TestDevice) async throws {
        _ = await ana.send("after", in: pair.conversation)
        try await eventually("Ben has the next one") { await pair.ben.texts(in: pair.conversation).last == "after" }
        #expect(await pair.ben.texts(in: pair.conversation) == ["hi", "after"])
        try await eventually("gone here") { await ana.texts(in: pair.conversation) == ["hi", "after"] }
        try await eventually("nothing on its way") { await rows("SELECT count(*) FROM outbox", ana) == 0 }
        let posts = await pair.server.postedBundleClientIDs.filter { $0.uuidString == id }.count
        #expect(posts == 1)
    }

    @discardableResult
    private func send(_ kind: Kind, from d: TestDevice, in chat: String) async -> String {
        let id = Identifiers.makeClientID(nowMs: await d.engine.nowMs).uuidString
        var message = OutgoingMessage(text: "late")
        let file = FileManager.default.temporaryDirectory.appending(path: "plain-send-race-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: file) }
        switch kind {
        case .text: break
        case .file:
            try? Data("late".utf8).write(to: file)
            message = OutgoingMessage(text: "late", attachments: [OutgoingAttachment(kind: .file, file: file, name: "late.txt")])
        case .countdown:
            message = OutgoingMessage(text: "late", countdown: OutgoingCountdown(durationS: 600, words: "10 min", emptyText: "On in 10 min"))
        }
        await d.engine.send(message, id: id, sentAt: Date(), conversationID: chat)
        return id
    }

    private struct TwoPhones {
        let server: FakeServer
        let ana: TestDevice
        let other: TestDevice
        let ben: TestDevice
        let chat: String
    }

    /// Ana's two phones and Ben's, with "hello" from Ana on all three.
    private func twoPhones() async throws -> TwoPhones {
        let server = FakeServer()
        func phone(_ secrets: InMemorySecretStore = InMemorySecretStore()) async -> TestDevice {
            await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: secrets)
        }
        let ana = await phone(), ben = await phone()
        for (d, name) in [(ana, "ana"), (ben, "ben")] {
            try await d.signUp(name: name, handle: name)
            await d.engine.setActive(true)
        }
        let chat = try await ana.engine.openConversation(withAccount: await ben.accountID)
        _ = await ana.send("hello", in: chat)
        try await eventually("Ben has it") { await ben.texts(in: chat) == ["hello"] }
        let secrets = InMemorySecretStore()
        let account = try #require(ID16(uuidString: await ana.accountID))
        try secrets.store(try #require(try ana.secrets.accountKey(account)), account: account)
        let other = await phone(secrets)
        try await other.engine.signInForDevelopment(name: "ana")
        try await eventually("the second phone is ready") { await other.probe.account.isReady }
        await other.engine.setActive(true)
        try await eventually("the second phone has it") { await other.texts(in: chat) == ["hello"] }
        try await eventually("nothing on its way") { await rows("SELECT count(*) FROM outbox", ana) == 0 }
        try await receiptIsIn(for: "hello", from: ana, to: ben, in: chat)
        return TwoPhones(server: server, ana: ana, other: other, ben: ben, chat: chat)
    }

    /// The server takes Ana's message, the answer and her own copy wait, and her other phone
    /// deletes the chat with that message in it. The history log waits too: it would tell her phone
    /// the message's place before the delete.
    private func deletedBeforeTheAnswer(_ p: TwoPhones, _ kind: Kind) async throws -> String {
        await p.server.hold(Self.history, of: "ana")
        await p.server.setHoldSelfCopies(of: "ana", true)
        await p.server.holdAnswers(Self.bundles, of: "ana", true)
        let id = await send(kind, from: p.ana, in: p.chat)
        try await eventually("on the other phone") {
            await p.other.engine.messages(conversationID: p.chat, limit: 10).items.contains { $0.id == id }
        }
        try await p.other.engine.deleteConversation(conversationID: p.chat)
        try await eventually("the delete is here") {
            await p.ana.engine.messages(conversationID: p.chat, limit: 10).items.map(\.id) == [id]
        }
        return id
    }

    private func stop(_ p: TwoPhones) async {
        await p.server.release(Self.history)
        for d in [p.ana, p.other, p.ben] {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }
}
