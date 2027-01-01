import Foundation
@testable import Messages
@testable import MessagesCore
import PlainSQLite
import Testing

/// What a send was sealed from, and for which devices, stays 7 days and never longer than its
/// message (messages-protocol.md §11, messages-storage.md S13.11).
@Suite(.serialized, .timeLimit(.minutes(3))) struct SentRecordTests {
    private struct Kept: Sendable {
        let client: ID16
        let target: ID16?
        let header: SentHeader
        let body: Body
        let sentAt: UInt64
        let devices: [String]
        let notifies: Set<UInt8>
    }

    private func kept(_ d: TestDevice) async throws -> [Kept] {
        let store = try #require(await d.engine.store)
        return try await store.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM sent_record ORDER BY sent_at, client_id").map { r in
                let audience = try Row.fetchAll(
                    db, sql: "SELECT device_id, notify FROM sent_audience WHERE client_id = ? ORDER BY device_id", arguments: [r["client_id"] as Data]
                )
                return Kept(
                    client: try #require(ID16(blob: r["client_id"] as Data)), target: ID16(blob: r["target_client_id"] as Data?),
                    header: try #require(SentHeader(r["header"] as Data)), body: try Body.parse(r["body"] as Data), sentAt: UInt64(r["sent_at"] as Int64),
                    devices: audience.map { $0["device_id"] }, notifies: Set(audience.map { UInt8($0["notify"] as Int64) })
                )
            }
        }
    }

    private func counts(_ d: TestDevice) async throws -> [Int64?] {
        [try await d.int("SELECT count(*) FROM sent_record"), try await d.int("SELECT count(*) FROM sent_audience")]
    }

    @Test func aSendKeepsItsWordsItsGroupAndItsDevices() async throws {
        let s = try await AskScene.make()
        let other = try await s.otherPhone(of: s.ana, name: "ana")
        let cy = try await s.person("cy")
        let group = try await s.group(with: [cy])
        let first = await s.ben.send("who is in?", in: group)
        try await eventually("ana has the question") { await s.ana.item("who is in?", in: group) != nil }
        let id = await s.ana.send("me", in: group, replyTo: first)
        try await eventually("ben has the answer") { await s.ben.item("me", in: group) != nil }
        let record = try #require(try await kept(s.ana).first { $0.client.uuidString == id })
        #expect(record.body == .text(text: "me", mentions: []))
        #expect(record.target == nil)
        #expect(record.sentAt == Identifiers.clientIDTimestamp(record.client))
        let groupID = try #require(ID16(uuidString: group))
        let chain = try #require(await s.ana.engine.chain(of: groupID))
        #expect(record.header.version == chain.sendState.version && record.header.hash == chain.sendState.hash)
        #expect(record.header.reply?.clientID.uuidString == first)
        #expect(record.header.reply?.senderAccount.uuidString == (await s.ben.accountID))
        // Not this account's other phone, whose copy never asks.
        #expect(record.devices == [try await s.ben.deviceID(), try await cy.deviceID()].sorted())
        // Ben wrote what it answers.
        #expect(record.notifies == [Notify.normal.rawValue, Notify.ping.rawValue])
        await s.stop(other, cy)
    }

    @Test func aReactionPointsAtItsMessageAndControlWordsAreNotKept() async throws {
        let s = try await AskScene.make()
        let before = try await kept(s.ana).count
        let question = try #require(await s.ana.item("hi", in: s.chat))
        try await s.ana.engine.react(emoji: "👍", messageID: question.id, conversationID: s.chat)
        try await s.quiet()
        let all = try await kept(s.ana)
        #expect(all.count == before + 1)
        let reaction = try #require(all.last)
        #expect(reaction.target?.uuidString == question.id)
        guard case .reaction(let target, _, "👍", false) = reaction.body else { Issue.record("not the reaction"); return }
        #expect(target.uuidString == question.id)
        let id = await s.ana.send("typo", in: s.chat)
        try await s.quiet()
        try await s.ana.engine.edit(messageID: id, conversationID: s.chat, text: "fixed")
        try await s.ana.engine.markRead(conversationID: s.chat)
        try await s.quiet()
        #expect(try await kept(s.ana).count == before + 2)
        await s.stop()
    }

    enum End: CaseIterable { case unsend, deleteForMe, deleteChat, freshID }

    /// With a reaction on it, which goes too.
    @Test(arguments: End.allCases) func itGoesWithItsMessage(_ end: End) async throws {
        let s = try await AskScene.make()
        let id = await s.ana.send("bye", in: s.chat)
        try await s.quiet()
        try await s.ana.engine.react(emoji: "👍", messageID: id, conversationID: s.chat)
        try await s.quiet()
        let client = try #require(ID16(uuidString: id))
        func left() async throws -> Int64? {
            try await s.ana.int("SELECT count(*) FROM sent_record WHERE client_id = ? OR target_client_id = ?", [client.bytes, client.bytes])
        }
        #expect(try await left() == 2)
        switch end {
        case .unsend: try await s.ana.engine.unsend(messageID: id, conversationID: s.chat)
        case .deleteForMe: #expect(await s.ana.engine.deleteLocallyOutcome(messageID: id, conversationID: s.chat))
        case .deleteChat: try await s.ana.engine.deleteConversation(conversationID: s.chat)
        // As a send that goes again under another id.
        case .freshID: try await s.ana.run("UPDATE message SET client_id = ? WHERE client_id = ?", [ID16.random().bytes, client.bytes])
        }
        #expect(try await left() == 0)
        let others = try await counts(s.ana)
        #expect(end == .deleteChat ? others == [0, 0] : others == [1, 1])
        await s.stop()
    }

    @Test func itGoesAfterSevenDays() async throws {
        let s = try await AskScene.make()
        s.clock.advance(6.9 * 86_400)
        try await s.reconnect(s.ana)
        _ = await s.ana.send("later", in: s.chat)
        try await s.quiet()
        #expect(try await counts(s.ana) == [2, 2])
        s.clock.advance(0.2 * 86_400)
        try await s.reconnect(s.ana)
        #expect(try await counts(s.ana) == [1, 1])
        #expect(try await kept(s.ana).first?.body == .text(text: "later", mentions: []))
        await s.stop()
    }

    /// An answer comes from the device that sealed the message, and this one is another now.
    @Test func aNewDeviceIDKeepsNone() async throws {
        let s = try await AskScene.make()
        #expect(try await counts(s.ana) == [1, 1])
        let device = try #require(await s.ana.engine.own?.device)
        await s.server.endSessions(of: [device], except: nil, reason: "device_removed")
        try await eventually("asks to sign in again") { await s.ana.probe.account == .signInAgain }
        await s.ana.engine.setActive(false)
        try await s.ana.engine.signInForDevelopment(name: "ana")
        try await eventually("back") { await s.ana.probe.account.isReady }
        #expect(await s.ana.engine.own?.device != device)
        #expect(try await counts(s.ana) == [0, 0])
        await s.stop()
    }

    /// Sealed again after a refusal: the devices of the bundle that went.
    @Test func sealedAgainItKeepsTheLastDevices() async throws {
        let s = try await AskScene.make()
        await s.server.refuse("POST /v1/bundles", times: 1, status: 409, code: "prekey_stale", forAccount: "ana")
        let id = await s.ana.send("again", in: s.chat)
        try await eventually("ben has it") { await s.ben.item("again", in: s.chat) != nil }
        let record = try #require(try await kept(s.ana).first { $0.client.uuidString == id })
        #expect(record.devices == [try await s.ben.deviceID()])
        #expect(await s.server.refusalsLeft("POST /v1/bundles") == 0)
        await s.stop()
    }

    /// The Share extension sealed it: its bundle names the devices, whichever came first, the
    /// record or the copy from the queue.
    @Test(arguments: [true, false]) func aShareIsKeptOnceItIsInPlain(_ closed: Bool) async throws {
        let w = try await ShareSendTests.world(activate: !closed)
        _ = await w.share.send(ShareSendTests.link, to: [w.ben])
        if !closed { try await eventually("Plain has its own copy") { await w.mine().count == 1 } }
        #expect(await w.importRecords() == 1)
        let record = try #require(try await kept(w.pair.ana).first)
        guard case .card(let card, "look") = record.body else { Issue.record("not the card"); return }
        #expect(card.url == "https://example.com/a")
        #expect(record.devices == [try await w.pair.ben.deviceID()])
        #expect(try await counts(w.pair.ana) == [1, 1])
        await w.stop()
    }
}
