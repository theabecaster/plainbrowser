import BrowserCore
import Foundation
@testable import Messages
@testable import MessagesCore
import PlainSQLite
import Testing

/// A message that did not open is asked for from the one phone that sent it (messages-protocol.md
/// §11): a few times, far apart, and only where an answer may come.
@Suite(.serialized, .timeLimit(.minutes(4))) struct AskAgainTests {
    private let day: Double = 86_400

    /// The ids each request named, as Ana's phone `device` got them.
    private func asked(_ s: AskScene, _ device: TestDevice) async throws -> [[String]] {
        try await s.bodies(to: device, from: "ben").compactMap { if case .resendRequest(let t) = $0 { t.map(\.uuidString) } else { nil } }
    }

    /// Ben connected and looked, and what that queued has gone.
    private func settle(_ s: AskScene) async throws {
        try await s.reconnect(s.ben)
        await s.ben.engine.askNow()
        try await s.quiet()
    }

    @Test func aMessageThatDidNotOpenIsAskedForFromThePhoneThatSentIt() async throws {
        let s = try await AskScene.make()
        let other = try await s.otherPhone(of: s.ana, name: "ana")
        try await s.keepNothing()
        let id = try await s.lost("lost", in: s.chat)
        let ana = s.ana!
        try await s.until("asked") { try await self.asked(s, ana) == [[id]] }
        try await s.quiet()
        #expect(try await asked(s, other).isEmpty)
        #expect(try await s.ben.int("SELECT resend_requests FROM receive_failure") == 1)
        // Nobody sees it.
        #expect(await s.ana.texts(in: s.chat) == ["hello", "hi", "lost"])
        #expect(await s.ben.texts(in: s.chat) == ["hello", "hi", "<unreadable>"])
        #expect(await s.ana.probe.conversations.first { $0.id == s.chat }?.unreadCount ?? 0 == 1)
        #expect(await s.ben.probe.unsent == 0)
        await s.stop(other)
    }

    @Test func onceADayAndThreeTimes() async throws {
        let s = try await AskScene.make()
        try await s.keepNothing()
        let id = try await s.lost("lost", in: s.chat), ana = s.ana!
        try await s.until("asked") { try await self.asked(s, ana) == [[id]] }
        for (later, times) in [(0.9, 1), (0.2, 2), (1.1, 3), (1.1, 3), (4, 3)] {
            s.clock.advance(later * day)
            try await settle(s)
            #expect(try await asked(s, ana).count == times, "after \(later) more days")
        }
        await s.stop()
    }

    enum Late: CaseIterable { case failed, sent, fresh }

    /// Seven days count from the failure, and from the send: one that waited long here is gone at the
    /// sender's.
    @Test(arguments: Late.allCases) func notAfterSevenDays(_ late: Late) async throws {
        let s = try await AskScene.make()
        await s.ben.engine.setActive(false)
        let now = s.clock.now, old = now - UInt64(7.1 * day * 1000), recent = now - UInt64(6.9 * day * 1000)
        try await s.fail(in: s.chat, client: Identifiers.makeClientID(nowMs: late == .fresh ? recent : old), at: late == .failed ? old : recent)
        try await settle(s)
        #expect(try await asked(s, s.ana).count == (late == .fresh ? 1 : 0))
        await s.stop()
    }

    /// Up to 20 in one, those of one chat and one phone together, and not more than are open at once.
    @Test func whatComesTogetherIsAskedForTogether() async throws {
        let s = try await AskScene.make()
        let group = try await s.group()
        await s.ben.engine.setActive(false)
        for n in 0..<25 { try await s.fail(in: s.chat, client: Identifiers.makeClientID(nowMs: s.clock.now - UInt64(n))) }
        for n in 0..<3 { try await s.fail(in: group, client: Identifiers.makeClientID(nowMs: s.clock.now - UInt64(n))) }
        try await settle(s)
        #expect(try await asked(s, s.ana).map(\.count).sorted() == [3, 5, 20])
        #expect(Set(try await asked(s, s.ana).joined()).count == 28)
        for n in 0..<100 { try await s.fail(in: s.chat, client: Identifiers.makeClientID(nowMs: s.clock.now - UInt64(n))) }
        try await settle(s)
        #expect(Int64(try await asked(s, s.ana).joined().count) == FixedChoices.messagesAskAgainOpen)
        await s.stop()
    }

    enum Silent: CaseIterable { case noPlaceholder, otherResult, unsent, filled, requestToMe, left, unverifiable, deleted, otherDevice, blocked }

    @Test(arguments: Silent.allCases) func theseAreNotAskedFor(_ why: Silent) async throws {
        let s = try await AskScene.make()
        await s.ben.engine.setActive(false)
        try await s.fail(in: s.chat, client: Identifiers.makeClientID(nowMs: s.clock.now))
        switch why {
        case .noPlaceholder: try await s.ben.run("UPDATE receive_failure SET message_id = NULL")
        case .otherResult: try await s.ben.run("UPDATE receive_failure SET result = 2")
        case .unsent: try await s.ben.run("UPDATE message SET state = 4 WHERE kind = 4")
        case .filled: try await s.ben.run("UPDATE message SET kind = 0, body = 'here' WHERE kind = 4")
        case .requestToMe: try await s.ben.run("UPDATE conversation SET state = 1")
        case .left: try await s.ben.run("UPDATE conversation SET state = 2")
        case .deleted: try await s.ben.run("UPDATE conversation SET state = 3")
        case .unverifiable: try await s.ben.run("UPDATE conversation SET state = 4")
        // Not in the accepted list any more.
        case .otherDevice: try await s.ben.run("UPDATE receive_failure SET sender_device = ?", [ID16.random().uuidString])
        case .blocked: try await s.ben.run("INSERT INTO block (account_id, blocked_at) VALUES (?, 1)", [await s.ana.accountID])
        }
        try await settle(s)
        #expect(try await asked(s, s.ana).isEmpty)
        #expect(try await s.ben.int("SELECT resend_requests FROM receive_failure") == 0)
        await s.stop()
    }

    /// A key that waits for an Accept: nothing is sent on it.
    @Test func aChangedKeyIsNotAsked() async throws {
        let s = try await AskScene.make()
        let pinned = try #require(ID16(uuidString: await s.ana.accountID)), key = try #require(try s.ana.secrets.accountKey(pinned))
        // Only a key that was checked waits for an Accept.
        let scan = try await s.ben.engine.check(handle: "ana", k: SafetyNumber.codeFingerprint(accountKey: key.publicKey), scanned: true)
        _ = try await s.ben.engine.add(scan, n: nil)
        await s.ana.engine.setActive(false)
        let clock = s.clock
        let fresh = try await Pair.replaceKey(of: "ana", on: s.server, sleep: MentionsEngineTests.fastSleep, now: { clock.now })
        try await eventually("the change is seen") { await s.ben.engine.pin(of: pinned)?.state == .changed }
        try await s.fail(in: s.chat, client: Identifiers.makeClientID(nowMs: s.clock.now))
        try await s.reconnect(s.ben)
        await s.ben.engine.askNow()
        #expect(try await s.ben.int("SELECT resend_requests FROM receive_failure") == 0)
        await s.stop(fresh)
    }

    /// What the chat says now goes first, and nothing of it goes while Plain is not in front.
    @Test func itGoesBehindEverythingElseAndOnlyInFront() async throws {
        let s = try await AskScene.make()
        await s.ben.engine.setActive(false)
        let message = try #require(await s.ben.item("hello", in: s.chat))
        let store = try #require(await s.ben.engine.store), now = s.clock.now
        let chat = try #require(ID16(uuidString: s.chat)), ana = await s.ana.accountID, device = try await s.ana.deviceID()
        let client = Identifiers.makeClientID(nowMs: now), before = try await s.bodies(to: s.ana, from: "ben").count
        try await s.fail(in: s.chat, client: client)
        try await store.write { db in
            let row = try #require(try db.conversationRowID(chat))
            func put(_ body: Data, _ kind: StoredOutboxKind, toDevice: String? = nil) throws {
                var content = OutboxContent(body: body, envelopeClass: EnvelopeClass.control.rawValue, audience: .account, toAccount: ana)
                content.toDevice = toDevice
                try MessagesEngine.enqueue(content, kind: kind, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: row, messageID: nil, nowMs: now, in: db)
            }
            try put(BodyEncoder.resendRequest(targets: [client]), .repair, toDevice: device)
            try put(BodyEncoder.receipt(.delivered, targets: [try #require(ID16(uuidString: message.id))]), .receipt)
            try put(BodyEncoder.profile(name: "Ben"), .control)
        }
        #expect(await s.ben.engine.sendDueNow(within: 2))
        #expect(try await s.ben.int("SELECT count(*) FROM outbox WHERE kind = 6") == 1)
        #expect(try await asked(s, s.ana).isEmpty)
        try await s.online(s.ben)
        try await s.quiet()
        let kinds = try await s.bodies(to: s.ana, from: "ben").dropFirst(before).map(\.kind)
        #expect(kinds.last == .resendRequest && kinds.contains(.receipt) && kinds.contains(.profile), "\(kinds)")
        await s.stop()
    }

    /// A refused one goes without a word: the next day asks again.
    @Test func aRefusedRequestGoes() async throws {
        let s = try await AskScene.make()
        await s.ben.engine.setActive(false)
        try await s.fail(in: s.chat, client: Identifiers.makeClientID(nowMs: s.clock.now))
        await s.server.refuse("POST /v1/bundles", times: 1, status: 403, code: "blocked", forAccount: "ben")
        try await settle(s)
        #expect(await s.server.refusalsLeft("POST /v1/bundles") == 0)
        #expect(try await asked(s, s.ana).isEmpty)
        #expect(await s.ben.probe.unsent == 0)
        s.clock.advance(1.1 * day)
        try await settle(s)
        #expect(try await asked(s, s.ana).count == 1)
        await s.stop()
    }

    /// One that had to wait names nothing past its days: the next day asks for the rest.
    @Test func aRequestThatWaitedNamesNothingTooOld() async throws {
        let s = try await AskScene.make()
        await s.ben.engine.setActive(false)
        let now = s.clock.now, old = Identifiers.makeClientID(nowMs: now - UInt64(6.9 * day * 1000)), fresh = Identifiers.makeClientID(nowMs: now)
        for client in [old, fresh] { try await s.fail(in: s.chat, client: client) }
        await s.server.refuse("POST /v1/bundles", times: 1, status: 503, code: "unavailable", forAccount: "ben")
        try await s.online(s.ben)
        await s.ben.engine.askNow()
        try await s.until("it was tried") { try await s.ben.int("SELECT count(*) FROM outbox WHERE kind = 6 AND state = 2 AND attempts = 1") == 1 }
        await s.ben.engine.setActive(false)
        s.clock.advance(0.2 * day)
        try await s.online(s.ben)
        try await s.quiet()
        #expect(try await asked(s, s.ana).isEmpty)
        s.clock.advance(1.1 * day)
        try await settle(s)
        #expect(try await asked(s, s.ana) == [[fresh.uuidString]])
        await s.stop()
    }

    /// Under a new device id nobody would answer: what failed before is not asked for.
    @Test func aNewDeviceIDAsksForNothingOfBefore() async throws {
        let s = try await AskScene.make()
        await s.ben.engine.setActive(false)
        try await s.fail(in: s.chat, client: Identifiers.makeClientID(nowMs: s.clock.now))
        try await s.signInAgain(s.ben, name: "ben")
        try await s.online(s.ben)
        try await settle(s)
        #expect(try await asked(s, s.ana).isEmpty)
        await s.stop()
    }

    /// Nothing to ask for costs one read, by an index that holds only failures with a placeholder.
    @Test func failuresWithoutAPlaceholderAreNotRead() async throws {
        let s = try await AskScene.make()
        let plan = try await s.ben.rows("EXPLAIN QUERY PLAN " + MessagesEngine.unopenedSQL, [0, Data(), 3, 0, 1]) { $0["detail"] as String }
        #expect(plan.contains { $0.contains("receive_failure_to_ask") }, "\(plan)")
        #expect(!plan.contains { $0.hasPrefix("SCAN f") && !$0.contains("receive_failure_to_ask") }, "\(plan)")
        await s.stop()
    }
}
