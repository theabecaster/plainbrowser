import BrowserCore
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

    // MARK: A try without an answer, then a refusal

    /// An unsent message is settled by the server's answer or by its own copy. The first try
    /// arrives at 45 s, and the second was answered at 22.9 s.
    @Test(arguments: Refusal.allCases) func anUnsentMessageIsSettledByItsOwnCopy(_ refusal: Refusal) async throws {
        let pair = try await ready()
        let id = try await unsentBeforeTheRefusal(refusal, pair)
        #expect(await pair.ben.texts(in: pair.conversation) == ["hi"])
        let before = await posts(pair.server)
        pair.clock.advance(22.1)
        await pair.server.commitDeferred()
        try await eventually("unsent on Ben's") { await pair.ben.texts(in: pair.conversation) == ["hi", "<unsent>"] }
        try await expectSettled(id, pair.ana)
        #expect(await pair.ana.texts(in: pair.conversation) == ["hi"])
        // The copy comes a second time.
        await pair.server.replayEnvelope(id, to: "ana")
        _ = await pair.ana.send("after", in: pair.conversation)
        try await eventually("Ben has the next one") { await pair.ben.texts(in: pair.conversation) == ["hi", "<unsent>", "after"] }
        try await eventually("nothing on its way") { await rows("SELECT count(*) FROM outbox", pair.ana) == 0 }
        // The first try, one unsend and the next message.
        #expect(await posts(pair.server) == before + 3)
        #expect(await pair.ana.texts(in: pair.conversation) == ["hi", "after"])
        await pair.stop()
    }

    @Test func anUnsentCountdownIsSettledByItsOwnCopy() async throws {
        let pair = try await ready()
        let id = try await unsentBeforeTheRefusal(.prekeyStale, pair, kind: .countdown)
        #expect(await pair.server.countdownMembers.isEmpty)
        await pair.server.commitDeferred()
        try await eventually("unsent on Ben's") { await pair.ben.texts(in: pair.conversation) == ["hi", "<unsent>"] }
        try await expectSettled(id, pair.ana)
        let members = await pair.server.countdownMembers
        #expect(members.filter { $0.hasPrefix("unsend:") }.count == 1)
        #expect(members.last?.hasPrefix("unsend:") == true)
        #expect(await rows("SELECT count(*) FROM countdown", pair.ana) == 0)
        await pair.stop()
    }

    /// The refusal came first, and the unsend finds a message ready to go again.
    @Test func aMessageUnsentAfterTheRefusalIsSettledByItsOwnCopy() async throws {
        let p = try await twoPhones()
        let id = try await unsentAfterTheRefusal(p)
        #expect(await p.ana.texts(in: p.chat) == ["hello"])
        await p.server.commitDeferred()
        try await eventually("unsent on Ben's") { await p.ben.texts(in: p.chat) == ["hello", "<unsent>"] }
        try await eventually("and on the other phone") { await p.other.texts(in: p.chat) == ["hello", "<unsent>"] }
        try await expectSettled(id, p.ana)
        #expect(await p.ana.texts(in: p.chat).contains("late") == false)
        await stop(p)
    }

    /// The history log brings the copy before the queue does.
    @Test func theHistoryLogSettlesAnUnsentMessageToo() async throws {
        let p = try await twoPhones()
        let id = try await unsentAfterTheRefusal(p)
        await p.server.setHoldSelfCopies(of: "ana", true)
        let before = await posts(p.server)
        await p.server.commitDeferred()
        try await eventually("on the other phone") { await p.other.texts(in: p.chat) == ["hello", "late"] }
        try await eventually("unsent on Ben's") {
            _ = await p.ana.engine.readHistory()
            return await p.ben.texts(in: p.chat) == ["hello", "<unsent>"]
        }
        await p.server.setHoldSelfCopies(of: "ana", false)
        await p.server.flushHeldSelfCopies()
        try await expectSettled(id, p.ana)
        _ = await p.ana.send("after", in: p.chat)
        try await eventually("Ben has the next one") { await p.ben.texts(in: p.chat).last == "after" }
        #expect(await posts(p.server) == before + 3)
        #expect(await p.ana.texts(in: p.chat).contains("late") == false)
        await stop(p)
    }

    /// The queue is read while Plain is in the background, and the unsend goes once it is open.
    @Test func aBackgroundReadSettlesAnUnsentMessageToo() async throws {
        let pair = try await ready()
        let id = try await unsentBeforeTheRefusal(.prekeyStale, pair)
        await pair.ana.engine.setActive(false)
        await pair.ana.engine.stopLoops()
        await pair.server.commitDeferred()
        #expect(await pair.ana.engine.drainQueue())
        #expect(await rows("SELECT count(*) FROM outbox WHERE kind = 2", pair.ana) == 1)
        #expect(await records(pair.ana).isEmpty)
        await pair.ana.engine.setActive(true)
        try await eventually("unsent on Ben's") { await pair.ben.texts(in: pair.conversation) == ["hi", "<unsent>"] }
        try await expectSettled(id, pair.ana)
        await pair.stop()
    }

    @Test func anUnsentMessageIsSettledAfterARestart() async throws {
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
        await server.deferNextRequest(Self.bundles, of: "ana")
        await server.hold(Self.bundles, of: "ana")
        let id = await ana.send("oops", in: chat)
        try await eventually("the second try") { await server.waitingCount(Self.bundles) == 1 }
        // Plain ends in the middle of the second try, and the third is refused.
        await server.fail(Self.bundles, times: 1, of: "ana")
        async let closed: Void = ana.engine.closeForTest()
        try await eventually("closing") { await ana.engine.outboxTask == nil }
        await server.release(Self.bundles)
        try await closed
        await ana.probe.stop()
        #expect(await rows("SELECT count(*) FROM outbox WHERE state = 2", ana) == 1)
        await server.refuse(Self.bundles, times: 1, status: 429, code: "rate_limited", retryAfter: 600, forAccount: "ana")

        let back = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory)
        try await eventually("Ana is back") { await back.probe.account.isReady }
        await back.engine.setActive(true)
        try await eventually("refused again") { await records(back).map(\.client) == [id] }
        try await back.engine.unsend(messageID: id, conversationID: chat)
        #expect(await back.texts(in: chat) == ["hi"])
        await back.engine.setActive(false)
        try await back.engine.closeForTest()
        await back.probe.stop()

        await server.commitDeferred()
        let again = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory)
        try await eventually("Ana is back again") { await again.probe.account.isReady }
        await again.engine.setActive(true)
        try await eventually("unsent on Ben's") { await ben.texts(in: chat) == ["hi", "<unsent>"] }
        try await expectSettled(id, again)
        #expect(await again.texts(in: chat) == ["hi"])
        for d in [again, ben] {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    /// Another phone's snapshot of it never brings it back, before its own copy or after.
    @Test(arguments: [true, false]) func aSnapshotDoesNotSettleAnUnsentMessage(_ snapshotFirst: Bool) async throws {
        let p = try await twoPhones()
        let id = try await unsentAfterTheRefusal(p)
        await p.server.hold("/v1/history/forget", of: "ana")
        if snapshotFirst {
            try await snapshot(of: id, on: p.ana, in: p.chat)
            #expect(await p.ana.texts(in: p.chat) == ["hello"])
            #expect(await records(p.ana).map(\.unsent) == [true])
            await p.server.commitDeferred()
        } else {
            await p.ana.engine.setActive(false)
            await p.server.commitDeferred()
            await p.server.hold(Self.bundles, of: "ana")
            await p.ana.engine.setActive(true)
            try await eventually("its copy is here") { await records(p.ana).isEmpty }
            try await eventually("forgotten") { await rows("SELECT count(*) FROM history_forget", p.ana) > 0 }
            try await snapshot(of: id, on: p.ana, in: p.chat)
            #expect(await p.ana.texts(in: p.chat) == ["hello"])
            await p.server.release(Self.bundles)
        }
        try await eventually("unsent on Ben's") { await p.ben.texts(in: p.chat) == ["hello", "<unsent>"] }
        await p.server.release("/v1/history/forget")
        try await expectSettled(id, p.ana)
        #expect(await p.ana.texts(in: p.chat).contains("late") == false)
        await stop(p)
    }

    /// A row that shows it is unsent with it.
    @Test func aRowOfAnUnsentMessageIsUnsentToo() async throws {
        let p = try await twoPhones()
        let id = try await unsentAfterTheRefusal(p)
        let client = try #require(ID16(uuidString: id))
        try await p.ana.engine.store?.write { db in
            try db.execute(
                sql: """
                    INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state, body)
                    SELECT conversation_id, author_id, ?, 2, 2, 0, sent_at, server_at, 0, 1, 'late' FROM message
                    """,
                arguments: [client.bytes]
            )
        }
        #expect(await p.ana.texts(in: p.chat) == ["hello", "late"])
        await p.server.commitDeferred()
        for d in [p.ana, p.ben, p.other] {
            try await eventually("unsent") { await d.texts(in: p.chat) == ["hello", "<unsent>"] }
        }
        try await expectSettled(id, p.ana)
        await stop(p)
    }

    /// The device signs in again, over its kept store, and the copy names the device it was.
    @Test(arguments: [true, false]) func anUnsentMessageIsSettledUnderANewDeviceID(_ unsentFirst: Bool) async throws {
        let p = try await twoPhones()
        await p.server.deferRequests(Self.bundles)
        let id = await p.ana.send("late", in: p.chat)
        try await eventually("no answer") { await rows("SELECT count(*) FROM outbox WHERE state = 2 AND attempts > 0", p.ana) == 1 }
        if unsentFirst { try await p.ana.engine.unsend(messageID: id, conversationID: p.chat) }
        await p.ana.engine.setActive(false)
        await p.server.commitDeferred()
        try await eventually("on the other phone") { await p.other.texts(in: p.chat) == ["hello", "late"] }
        let device = try #require(await p.ana.engine.own?.device)
        await p.server.endSessions(of: [device], except: nil, reason: "device_removed")
        await p.ana.engine.setActive(true)
        try await eventually("asks to sign in again") { await p.ana.probe.account == .signInAgain }
        await p.ana.engine.setActive(false)
        // An answer or the copy would settle the record before the look at it.
        for path in [Self.bundles, Self.history] { await p.server.hold(path, of: "ana") }
        try await p.ana.engine.signInForDevelopment(name: "ana")
        try await eventually("back") { await p.ana.probe.account.isReady }
        #expect(await p.ana.engine.own?.device != device)
        #expect(await records(p.ana).map(\.unsent) == [unsentFirst])
        if !unsentFirst { try await p.ana.engine.unsend(messageID: id, conversationID: p.chat) }
        for path in [Self.bundles, Self.history] { await p.server.release(path) }
        await p.ana.engine.setActive(true)
        try await eventually("unsent on Ben's") { await p.ben.texts(in: p.chat) == ["hello", "<unsent>"] }
        try await eventually("nothing waits any more") {
            let left = await records(p.ana).count, going = await rows("SELECT count(*) FROM outbox", p.ana)
            return left == 0 && going == 0
        }
        #expect(await p.ana.texts(in: p.chat).contains("late") == false)
        await stop(p)
    }

    enum Answer: CaseIterable { case accepted, refused, none }

    /// Under a new device id the message goes again, and is unsent on its way. The copy of the first
    /// try comes before the answer of the new one.
    @Test(arguments: Answer.allCases) func aCopyFromTheEarlierDeviceIDComesBeforeTheAnswer(_ answer: Answer) async throws {
        let p = try await twoPhones()
        let (id, seq) = try await signedInAgain(p)
        let before = await posts(p.server)
        try await p.ana.engine.unsend(messageID: id, conversationID: p.chat)
        await p.server.release(Self.history)
        try await eventually("the copy is here") {
            _ = await p.ana.engine.readHistory()
            return await rows("SELECT count(*) FROM message WHERE state = 4 AND seq = \(seq)", p.ana) == 1
        }
        switch answer {
        case .accepted: break
        case .refused: await p.server.refuse(Self.bundles, times: 1, status: 409, code: "prekey_stale", forAccount: "ana")
        case .none: await p.server.fail(Self.bundles, times: 1, of: "ana")
        }
        await p.server.release(Self.bundles)
        try await eventually("unsent on Ben's") { await p.ben.texts(in: p.chat) == ["hello", "<unsent>"] }
        try await eventually("nothing waits any more") {
            let left = await records(p.ana).count, going = await rows("SELECT count(*) FROM outbox", p.ana)
            return left == 0 && going == 0
        }
        _ = await p.ana.send("after", in: p.chat)
        try await eventually("Ben has the next one") { await p.ben.texts(in: p.chat) == ["hello", "<unsent>", "after"] }
        #expect(await p.ana.texts(in: p.chat) == ["hello", "<unsent>", "after"])
        #expect(await rows("SELECT count(*) FROM message WHERE state = 4 AND seq = \(seq)", p.ana) == 1)
        // One unsend and the next message.
        #expect(await posts(p.server) == before + 2)
        await stop(p)
    }

    enum InFront: CaseIterable { case accepted, refused, failed, lost }

    /// Under a new device id something else goes first, so the message is unsent before its new try.
    /// Its first try got through: its copy brings the unsend, before or after that other answer.
    @Test(arguments: InFront.allCases, [true, false]) func anUnsentMessageBehindAnotherSendIsSettled(_ answer: InFront, _ copyFirst: Bool) async throws {
        let p = try await twoPhones()
        let earlier = try #require(await p.ana.engine.own?.device)
        let (id, seq) = try await signedInAgain(p, behind: true)
        let client = id.replacing("-", with: "").uppercased()
        #expect(await rows("SELECT count(*) FROM outbox WHERE kind = 5 AND state = 2", p.ana) == 1)
        #expect(await rows("SELECT count(*) FROM outbox WHERE kind = 0 AND state = 1 AND hex(client_id) = '\(client)'", p.ana) == 1)
        let devices = [earlier, try #require(await p.ana.engine.own?.device)]
        try await p.ana.engine.unsend(messageID: id, conversationID: p.chat)
        #expect(await records(p.ana).map(\.unsent) == [true])
        #expect(await p.ana.texts(in: p.chat) == ["hello"])
        func readCopy() async throws {
            await p.server.release(Self.history)
            try await eventually("the copy is here") {
                _ = await p.ana.engine.readHistory()
                return await records(p.ana).isEmpty
            }
        }
        if copyFirst { try await readCopy() }
        switch answer {
        case .accepted: break
        case .refused: await p.server.refuse(Self.bundles, times: 1, status: 409, code: "prekey_stale", forAccount: "ana")
        case .failed: await p.server.fail(Self.bundles, times: 1, of: "ana")
        case .lost: await p.server.loseAnswer(Self.bundles, times: 1)
        }
        await p.server.release(Self.bundles)
        if !copyFirst {
            try await eventually("the other one went") { await rows("SELECT count(*) FROM outbox", p.ana) == 0 }
            try await readCopy()
        }
        for (name, d) in [("Ben's", p.ben), ("the other phone", p.other)] {
            try await eventually("unsent on \(name)") { await d.texts(in: p.chat) == ["hello", "<unsent>"] }
        }
        try await expectSettled(id, p.ana, under: devices)
        // Here it went whole, as any message unsent while it waits for a try.
        #expect(await p.ana.texts(in: p.chat) == ["hello"])
        #expect(await rows("SELECT count(*) FROM message WHERE seq = \(seq)", p.ana) == 0)
        _ = await p.ana.send("after", in: p.chat)
        for (name, d) in [("Ben's", p.ben), ("the other phone", p.other)] {
            try await eventually("the next one on \(name)") { await d.texts(in: p.chat) == ["hello", "<unsent>", "after"] }
        }
        #expect(await p.ana.texts(in: p.chat) == ["hello", "after"])
        try await expectSettled(id, p.ana, under: devices)
        await stop(p)
    }

    /// The chat is deleted here under the new device id: the copy names the earlier one.
    @Test func aDeletedChatStaysAwayUnderANewDeviceID() async throws {
        let p = try await twoPhones()
        _ = try await signedInAgain(p)
        try await p.ana.engine.deleteConversation(conversationID: p.chat)
        #expect(await records(p.ana).isEmpty)
        await p.server.release(Self.history)
        await p.server.release(Self.bundles)
        try await eventually("the log is read") { await p.ana.engine.readHistory() }
        #expect(await rows("SELECT count(*) FROM message", p.ana) == 0)
        #expect(await p.ana.probe.conversations.contains { $0.id == p.chat } == false)
        await stop(p)
    }

    /// Another member's message with the same client id is another message.
    @Test func aFriendsMessageWithTheSameIDStays() async throws {
        let p = try await twoPhones()
        let id = try await unsentAfterTheRefusal(p)
        let client = try #require(ID16(uuidString: id)), friend = try #require(ID16(uuidString: await p.ben.accountID))
        try await p.ana.engine.store?.write { db in
            try db.execute(
                sql: """
                    INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state, body)
                    SELECT conversation_id, ?, ?, 90, 90, 0, sent_at, server_at, 0, 3, 'from Ben' FROM message
                    """,
                arguments: [try db.contactID(friend, nowMs: 0), client.bytes]
            )
        }
        await p.server.commitDeferred()
        try await eventually("unsent on Ben's") { await p.ben.texts(in: p.chat) == ["hello", "<unsent>"] }
        try await expectSettled(id, p.ana)
        #expect(await p.ana.texts(in: p.chat) == ["hello", "from Ben"])
        #expect(await rows("SELECT count(*) FROM message WHERE seq = 90 AND state = 3", p.ana) == 1)
        await stop(p)
    }

    /// The list is full of unsent ones: the newest unsent one still finds its place.
    @Test func aFullListKeepsTheNewestUnsentMessage() async throws {
        let pair = try await ready()
        let now = await pair.ana.engine.nowMs
        let full = (0..<FixedChoices.messagesUnansweredSends).map {
            MessagesEngine.UnansweredSend(client: "\($0)", conversation: "c", countdown: false, unsent: true, at: now)
        }
        let data = try JSONEncoder().encode(full)
        try await pair.ana.engine.store?.write { db in try db.setEngineValue(MessagesEngine.unansweredSendsKey, data) }
        let id = try await unsentBeforeTheRefusal(.prekeyStale, pair)
        await pair.server.commitDeferred()
        try await eventually("unsent on Ben's") { await pair.ben.texts(in: pair.conversation) == ["hi", "<unsent>"] }
        #expect(await records(pair.ana).contains { $0.client == id } == false)
        await pair.stop()
    }

    /// The server refuses the unsend (more than a day late): it ends, and nothing shows.
    @Test func aRefusedUnsendOfAGoneMessageEnds() async throws {
        let pair = try await ready()
        let id = try await unsentBeforeTheRefusal(.prekeyStale, pair)
        await pair.ana.engine.setActive(false)
        await pair.server.commitDeferred()
        await pair.server.refuse(Self.bundles, times: 1, status: 400, code: "bad_retract", forAccount: "ana")
        await pair.ana.engine.setActive(true)
        try await eventually("refused") { await pair.server.refusalsLeft(Self.bundles) == 0 }
        try await expectSettled(id, pair.ana)
        #expect(await pair.ana.texts(in: pair.conversation) == ["hi"])
        await pair.stop()
    }

    /// Every try had its answer: nothing is left to wait for.
    @Test func answeredTriesLeaveNoRecord() async throws {
        let pair = try await ready()
        await pair.server.hold(Self.bundles, of: "ana")
        let id = await pair.ana.send("oops", in: pair.conversation)
        try await eventually("on its way") { await pair.server.waitingCount(Self.bundles) == 1 }
        try await pair.ana.engine.unsend(messageID: id, conversationID: pair.conversation)
        try await arm(.prekeyStale, on: pair)
        await pair.server.release(Self.bundles)
        try await expectNeverSent(id, pair, ana: pair.ana)
        #expect(await records(pair.ana).isEmpty)
        await pair.stop()
    }

    /// Without a network the person sees the same: the message goes at once and stays away.
    @Test func offlineTriesShowNothingMore() async throws {
        let pair = try await ready()
        await pair.server.fail(Self.bundles, times: 1, of: "ana")
        await pair.server.refuse(Self.bundles, times: 0, status: 409, code: "prekey_stale")
        await pair.server.hold(Self.bundles, of: "ana")
        let id = await pair.ana.send("oops", in: pair.conversation)
        try await eventually("offline") { await pair.server.waitingCount(Self.bundles) == 1 }
        await pair.server.releaseOne(Self.bundles)
        try await eventually("the second try") {
            let tried = await rows("SELECT count(*) FROM outbox WHERE attempts = 1", pair.ana) == 1
            let waiting = await pair.server.waitingCount(Self.bundles) == 1
            return tried && waiting
        }
        try await pair.ana.engine.unsend(messageID: id, conversationID: pair.conversation)
        try await arm(.prekeyStale, on: pair)
        await pair.server.release(Self.bundles)
        try await eventually("gone here") { await pair.ana.texts(in: pair.conversation) == ["hi"] }
        _ = await pair.ana.send("after", in: pair.conversation)
        try await eventually("Ben has the next one") { await pair.ben.texts(in: pair.conversation) == ["hi", "after"] }
        #expect(await pair.ana.texts(in: pair.conversation) == ["hi", "after"])
        await pair.stop()
    }

    /// Nobody unsent it: it arrives once and stays, and its record goes with its answer.
    @Test func aWantedMessageStays() async throws {
        let pair = try await ready()
        await pair.server.deferNextRequest(Self.bundles, of: "ana")
        try await arm(.prekeyStale, on: pair)
        _ = await pair.ana.send("keep me", in: pair.conversation)
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation) == ["hi", "keep me"] }
        try await eventually("sent") { await pair.ana.item("keep me", in: pair.conversation)?.delivery ?? .sending >= .sent }
        #expect(await records(pair.ana).isEmpty)
        await pair.server.commitDeferred()
        _ = await pair.ana.send("after", in: pair.conversation)
        for d in [pair.ana, pair.ben] {
            try await eventually("both stay") { await d.texts(in: pair.conversation) == ["hi", "keep me", "after"] }
        }
        await pair.stop()
    }

    /// Its own copy comes while the message still waits for its next try.
    @Test func aWantedMessageStaysWhenItsCopyComesFirst() async throws {
        let p = try await twoPhones()
        await p.server.deferNextRequest(Self.bundles, of: "ana")
        await p.server.refuse(Self.bundles, times: 1, status: 429, code: "rate_limited", retryAfter: 600, forAccount: "ana")
        let id = await p.ana.send("late", in: p.chat)
        try await eventually("refused") { await records(p.ana).map(\.client) == [id] }
        await p.server.commitDeferred()
        for d in [p.ana, p.other, p.ben] {
            try await eventually("everybody has it") { await d.texts(in: p.chat) == ["hello", "late"] }
        }
        try await eventually("sent") { await p.ana.item("late", in: p.chat)?.delivery ?? .sending >= .sent }
        #expect(await records(p.ana).isEmpty)
        #expect(await rows("SELECT count(*) FROM outbox", p.ana) == 0)
        await stop(p)
    }

    /// An edit and a reaction made while it waits follow it.
    @Test func whatFollowsAWaitingMessageStillGoes() async throws {
        let p = try await twoPhones()
        await p.server.deferNextRequest(Self.bundles, of: "ana")
        await p.server.refuse(Self.bundles, times: 1, status: 429, code: "rate_limited", retryAfter: 600, forAccount: "ana")
        let id = await p.ana.send("late", in: p.chat)
        try await eventually("refused") { await records(p.ana).map(\.client) == [id] }
        try await p.ana.engine.edit(messageID: id, conversationID: p.chat, text: "later")
        try await p.ana.engine.react(emoji: "🦖", messageID: id, conversationID: p.chat)
        await p.server.commitDeferred()
        for d in [p.ana, p.other, p.ben] {
            try await eventually("both are there") {
                let item = await d.item("later", in: p.chat)
                return item?.reactions.map(\.emoji) == ["🦖"]
            }
            #expect(await d.texts(in: p.chat) == ["hello", "later"])
        }
        #expect(await records(p.ana).isEmpty)
        await stop(p)
    }

    /// Another phone of the account unsends it before this one has its copy.
    @Test func anUnsendFromTheOtherPhoneComesFirst() async throws {
        let p = try await twoPhones()
        let id = try await unsentAfterTheRefusal(p)
        await p.ana.engine.setActive(false)
        await p.server.commitDeferred()
        try await eventually("on the other phone") { await p.other.texts(in: p.chat) == ["hello", "late"] }
        try await p.other.engine.unsend(messageID: id, conversationID: p.chat)
        try await eventually("unsent on Ben's") { await p.ben.texts(in: p.chat) == ["hello", "<unsent>"] }
        await p.ana.engine.setActive(true)
        try await expectSettled(id, p.ana)
        _ = await p.ana.send("after", in: p.chat)
        for d in [p.other, p.ben] {
            try await eventually("the next one") { await d.texts(in: p.chat) == ["hello", "<unsent>", "after"] }
        }
        #expect(await p.ana.texts(in: p.chat).contains("late") == false)
        await stop(p)
    }

    /// Deleted here, a chat sends nothing more (docs/messages-storage.md L3) and stays away.
    @Test func aDeletedChatTakesItsRecords() async throws {
        let p = try await twoPhones()
        _ = try await unsentAfterTheRefusal(p)
        try await p.ana.engine.deleteConversation(conversationID: p.chat)
        #expect(await records(p.ana).isEmpty)
        await p.server.commitDeferred()
        try await eventually("Ben's phone has the queue read") { await p.ben.texts(in: p.chat).count == 2 }
        #expect(await p.ana.engine.drainQueue())
        #expect(await rows("SELECT count(*) FROM message", p.ana) == 0)
        #expect(await rows("SELECT count(*) FROM outbox WHERE kind = 2", p.ana) == 0)
        #expect(await p.ana.probe.conversations.contains { $0.id == p.chat } == false)
        await stop(p)
    }

    /// Deleted on another phone, a chat still sends this phone's unsend.
    @Test func aChatDeletedElsewhereStillSettlesAnUnsentMessage() async throws {
        let p = try await twoPhones()
        let id = try await unsentAfterTheRefusal(p)
        try await p.other.engine.deleteConversation(conversationID: p.chat)
        try await eventually("gone with its chat") { await p.ana.probe.conversations.contains { $0.id == p.chat } == false }
        #expect(await records(p.ana).map(\.unsent) == [true])
        await p.server.commitDeferred()
        try await eventually("unsent on Ben's") { await p.ben.texts(in: p.chat) == ["hello", "<unsent>"] }
        try await expectSettled(id, p.ana)
        #expect(await p.ana.probe.conversations.contains { $0.id == p.chat } == false)
        await stop(p)
    }

    /// Nothing waits for a record that does not read.
    @Test(arguments: ["", "not json", #"{"v":2,"sends":[]}"#, #"[{"client":1}]"#, Self.impossibleTime]) func anUnreadableRecordStopsNothing(_ value: String) async throws {
        let pair = try await ready()
        _ = try await unsentBeforeTheRefusal(.prekeyStale, pair)
        try await pair.ana.engine.store?.write { db in try db.setEngineValue(MessagesEngine.unansweredSendsKey, Data(value.utf8)) }
        #expect(await records(pair.ana).isEmpty)
        try await pair.ana.engine.store?.write { db in try MessagesEngine.expireUnansweredSends(nowMs: 1, in: db) }
        await pair.server.commitDeferred()
        _ = await pair.ana.send("after", in: pair.conversation)
        try await eventually("Ben has the next one") { await pair.ben.texts(in: pair.conversation).last == "after" }
        _ = await pair.ben.send("me too", in: pair.conversation)
        try await eventually("Ana has Ben's") { await pair.ana.texts(in: pair.conversation) == ["hi", "after", "me too"] }
        await pair.stop()
    }

    @Test func recordsAreFewAndEnd() {
        let limit = FixedChoices.messagesUnansweredSends
        func send(_ n: Int, unsent: Bool = false) -> MessagesEngine.UnansweredSend {
            .init(client: "\(n)", conversation: "c", countdown: false, unsent: unsent, at: UInt64(n))
        }
        func clients(_ list: [MessagesEngine.UnansweredSend], now: UInt64 = 1000) -> [String] {
            MessagesEngine.trimmedUnansweredSends(list, nowMs: now).map(\.client)
        }
        // The oldest that is not unsent goes first.
        let mixed = [send(0, unsent: true), send(1)] + (2...limit).map { send($0) }
        #expect(clients(mixed) == ["0"] + (2...limit).map(String.init))
        // A new one finds no place among unsent ones only.
        let full = (0..<limit).map { send($0, unsent: true) }
        #expect(clients(full + [send(limit)]) == (0..<limit).map(String.init))
        #expect(clients(full + [send(limit, unsent: true)]) == (1...limit).map(String.init))
        // Its copy can no longer come.
        #expect(clients([send(5, unsent: true), send(6)], now: 6 + MessagesRules.replayRecordTTLMs) == ["6"])
        // Nor does a time far ahead keep one.
        #expect(clients([send(Int.max, unsent: true), send(6)]) == ["6"])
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

    private func records(_ d: TestDevice) async -> [MessagesEngine.UnansweredSend] {
        let store = await d.engine.store
        return (try? await store?.read { db in try MessagesEngine.unansweredSends(in: db) }) ?? []
    }

    private static let impossibleTime = #"[{"client":"a","conversation":"c","countdown":false,"unsent":true,"at":18446744073709551615}]"#

    /// What another phone of the account may put in the history log.
    private func snapshot(of id: String, on d: TestDevice, in chat: String) async throws {
        let account = try #require(ID16(uuidString: await d.accountID))
        let conversation = try #require(ID16(uuidString: chat)), client = try #require(ID16(uuidString: id))
        let keys = try #require(await d.engine.accountDataKeys())
        let now = await d.engine.nowMs
        let value = HistorySnapshot(
            kind: 0, sentAt: Int64(now), body: "late", editCount: 0, editedAt: nil, lastEffectSeq: 0, delivered: false, read: false, reactions: []
        )
        let s = HistoryRecord.Snapshot(conversation: conversation, seq: 2, at: now, author: account, client: client, json: try JSONEncoder().encode(value))
        let record = keys.snapshotRecordID(conversation: conversation, author: account, client: client)
        _ = try await d.engine.store?.write { db in
            try MessagesEngine.writeHistorySnapshot(s, value: value, id: record, ownAccount: account, now: now, keys: keys, in: db)
        }
    }

    /// The bundles Ana's phones posted, but for what they told each other alone.
    private func posts(_ server: FakeServer) async -> Int {
        await server.bundlesPosted["ana"]?.filter { !$0 }.count ?? 0
    }

    /// Ana's first try has no answer and is still on its way to the server. She unsends the message
    /// during the second, which is refused.
    private func unsentBeforeTheRefusal(_ refusal: Refusal, _ pair: Pair, kind: Kind = .text) async throws -> String {
        await pair.server.deferNextRequest(Self.bundles, of: "ana")
        await pair.server.hold(Self.bundles, of: "ana")
        let id = await send(kind, from: pair.ana, in: pair.conversation)
        try await eventually("the second try") { await pair.server.waitingCount(Self.bundles) == 1 }
        try await pair.ana.engine.unsend(messageID: id, conversationID: pair.conversation)
        #expect(await pair.ana.texts(in: pair.conversation) == ["hi", "<unsent>"])
        try await arm(refusal, on: pair)
        await pair.server.release(Self.bundles)
        try await eventually("gone here") { await pair.ana.texts(in: pair.conversation) == ["hi"] }
        #expect(await rows("SELECT count(*) FROM outbox", pair.ana) == 0)
        #expect(await records(pair.ana).last?.client == id)
        #expect(await records(pair.ana).last?.unsent == true)
        return id
    }

    /// Ana's message got through without an answer, and her phone signs in again under a new device
    /// id before its copy comes. It is on its way again, and the log waits. The copy's `seq`. `behind`:
    /// another send is on its way instead, and the message waits behind it.
    private func signedInAgain(_ p: TwoPhones, behind: Bool = false) async throws -> (id: String, seq: Int) {
        await p.server.deferRequests(Self.bundles)
        let id = await p.ana.send("late", in: p.chat)
        try await eventually("no answer") { await rows("SELECT count(*) FROM outbox WHERE state = 2 AND attempts > 0", p.ana) == 1 }
        await p.ana.engine.setActive(false)
        await p.server.hold(Self.history, of: "ana")
        await p.server.commitDeferred()
        try await eventually("on the other phone") { await p.other.texts(in: p.chat) == ["hello", "late"] }
        let seq = await rows("SELECT max(seq) FROM message", p.other)
        let device = try #require(await p.ana.engine.own?.device)
        await p.server.endSessions(of: [device], except: nil, reason: "device_removed")
        await p.ana.engine.setActive(true)
        try await eventually("asks to sign in again") { await p.ana.probe.account == .signInAgain }
        if behind {
            let content = try JSONEncoder().encode(
                OutboxContent(body: BodyEncoder.syncPrefs(readReceipts: true), envelopeClass: EnvelopeClass.selfCopy.rawValue, audience: .own)
            )
            let client = Identifiers.makeClientID(nowMs: await p.ana.engine.nowMs).bytes
            try await p.ana.engine.store?.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO outbox (id, client_id, conversation_id, kind, content, state, next_attempt_at, created_at)
                        SELECT min(id) - 1, ?, conversation_id, 5, ?, 1, 0, created_at FROM outbox
                        """,
                    arguments: [client, content]
                )
            }
            // What the other phone tells the new device id goes by itself.
            await p.server.answerOwnBundles(of: "ana", .taken, from: try #require(await p.other.engine.own?.device))
        }
        await p.server.hold(Self.bundles, of: "ana")
        try await p.ana.engine.signInForDevelopment(name: "ana")
        try await eventually("back") { await p.ana.probe.account.isReady }
        await p.ana.engine.setActive(true)
        try await eventually("on its way again") { await p.server.waitingCount(Self.bundles) == 1 }
        #expect(await p.server.postedBundleClientIDs.filter { $0.uuidString == id }.count == (behind ? 1 : 2))
        return (id, seq)
    }

    /// As above, but she unsends it after the refusal, before the third try.
    private func unsentAfterTheRefusal(_ p: TwoPhones) async throws -> String {
        await p.server.deferNextRequest(Self.bundles, of: "ana")
        await p.server.refuse(Self.bundles, times: 1, status: 429, code: "rate_limited", retryAfter: 600, forAccount: "ana")
        let id = await p.ana.send("late", in: p.chat)
        try await eventually("refused") { await records(p.ana).map(\.unsent) == [false] }
        try await eventually("waiting") { await rows("SELECT count(*) FROM outbox WHERE state = 1 AND attempts = 2", p.ana) == 1 }
        try await p.ana.engine.unsend(messageID: id, conversationID: p.chat)
        #expect(await rows("SELECT count(*) FROM outbox", p.ana) == 0)
        #expect(await records(p.ana).map(\.unsent) == [true])
        return id
    }

    /// `devices`: the device ids a copy of it may still name, if not today's alone.
    private func expectSettled(_ id: String, _ d: TestDevice, under devices: [ID16]? = nil) async throws {
        try await eventually("nothing waits any more") {
            let left = await records(d).count, going = await rows("SELECT count(*) FROM outbox", d)
            return left == 0 && going == 0
        }
        let store = await d.engine.store, client = id.replacing("-", with: "").uppercased()
        let keys = try await store?.read { db in try String.fetchAll(db, sql: "SELECT sender_device FROM replay WHERE hex(client_id) = ?", arguments: [client]) }
        if let devices {
            #expect(keys?.sorted() == devices.map(\.uuidString).sorted())
        } else {
            #expect(keys?.count == 1)
        }
        #expect(await rows("SELECT count(*) FROM message WHERE seq IS NULL", d) == 0)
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
        try await haveToldEachOther(ana, other)
        // A phone that signs in again here says it anew.
        await server.answerOwnBundles(of: "ana", .taken)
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
