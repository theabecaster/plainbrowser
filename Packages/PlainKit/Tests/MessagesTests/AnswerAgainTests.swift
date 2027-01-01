import BrowserCore
import Foundation
@testable import Messages
@testable import MessagesCore
import PlainSQLite
import Testing

/// A message asked for goes again to the device that asked, from what this phone kept of it
/// (messages-protocol.md §11 rule 2), behind everything else it has to send.
@Suite(.serialized, .timeLimit(.minutes(4))) struct AnswerAgainTests {
    private let day: Double = 86_400

    /// The answers Ben's phone `device` got.
    private func answers(_ s: AskScene, to device: TestDevice) async throws -> [Body.ResendOriginal] {
        try await s.bodies(to: device, from: "ana").compactMap { if case .resend(let o) = $0 { o } else { nil } }
    }

    /// Ana has read the request and sent what she will.
    private func ask(_ s: AskScene, _ targets: [String], in chat: String? = nil, from device: TestDevice? = nil) async throws {
        let request = try await s.request(targets, in: chat ?? s.chat, from: device ?? s.ben)
        try await s.until("read") { try await s.ana.int("SELECT 1 FROM replay WHERE client_id = ?", [request.bytes]) != nil }
        try await s.until("answered") { try await s.ana.int("SELECT count(*) FROM sent_audience WHERE asked_at IS NOT NULL") == 0 }
        try await s.quiet()
    }

    @Test func theAskingPhoneAloneGetsTheOriginal() async throws {
        let s = try await AskScene.make()
        let benTwo = try await s.otherPhone(of: s.ben, name: "ben"), anaTwo = try await s.otherPhone(of: s.ana, name: "ana")
        let first = try #require(await s.ana.item("hi", in: s.chat))
        let id = await s.ana.send("look", in: s.chat, replyTo: first.id)
        try await eventually("both have it") {
            let one = await s.ben.item("look", in: s.chat), two = await benTwo.item("look", in: s.chat)
            return one != nil && two != nil
        }
        let sent = try #require(try await s.headers(to: s.ben, from: "ana").first { $0.clientID.uuidString == id })
        try await ask(s, [id])
        let answer = try #require(try await answers(s, to: s.ben).first)
        #expect(try await answers(s, to: s.ben).count == 1)
        #expect(try await answers(s, to: benTwo).isEmpty)
        #expect(try await s.bodies(to: anaTwo, from: "ana").allSatisfy { $0.kind != .resend })
        #expect(answer.clientID == sent.clientID && answer.senderTs == sent.senderTs && answer.membershipVersion == sent.membershipVersion)
        #expect(answer.envelopeClass == .message && answer.notify == sent.notify && answer.reply == sent.reply && answer.reply != nil)
        #expect(Crypto.sha256(answer.body) == sent.bodyHash)
        // Signed as the original for this phone, but for the prekey, which is the answer's own.
        let carrier = try #require(try await s.headers(to: s.ben, from: "ana").last)
        #expect(carrier.envelopeClass == .control && carrier.notify == .none && carrier.clientID != sent.clientID)
        var header = sent
        header.prekeyID = carrier.prekeyID
        let key = try #require(await s.ben.engine.pin(of: sent.senderAccount)?.currentDeviceKey(sent.senderDevice))
        #expect(Envelope.isSigned(header: header.encoded(), sig: answer.sig, by: key))
        #expect(await s.ana.probe.unsent == 0)
        await s.stop(benTwo, anaTwo)
    }

    /// As a copy for someone left out has them: what the message says now.
    @Test func anEditedMessageGoesWithItsNewWords() async throws {
        let s = try await AskScene.make()
        let id = await s.ana.send("old words", in: s.chat)
        try await eventually("ben has it") { await s.ben.item("old words", in: s.chat) != nil }
        try await s.ana.engine.edit(messageID: id, conversationID: s.chat, text: "new words")
        try await ask(s, [id])
        let answer = try #require(try await answers(s, to: s.ben).first)
        #expect(try Body.parse(answer.body) == .text(text: "new words", mentions: []))
        await s.stop()
    }

    @Test func anEditKeepsWhatElseTheBodyHas() throws {
        let body = BodyEncoder.text("old", countdown: .init(durationS: 600, line: nil))
        let edited = BodyEncoder.foldingEdit(in: body, text: "new")
        let o = try #require(try JSONSerialization.jsonObject(with: edited) as? [String: Any])
        #expect(o["text"] as? String == "new" && o[CountdownBody.member] != nil)
    }

    @Test func theLongestTextGoesWhole() async throws {
        let s = try await AskScene.make()
        let text = String(repeating: "漢", count: 4000)
        let id = await s.ana.send(text, in: s.chat)
        try await eventually("ben has it") { await s.ben.item(text, in: s.chat) != nil }
        try await ask(s, [id])
        #expect(try await answers(s, to: s.ben).map { try Body.parse($0.body) } == [.text(text: text, mentions: [])])
        await s.stop()
    }

    enum Silent: CaseIterable { case unsent, deletedForMe, old, blocked, notInAudience, left, otherChat, unknown, removedDevice }

    @Test(arguments: Silent.allCases) func theseAreNotAnswered(_ why: Silent) async throws {
        let s = try await AskScene.make()
        let group = try await s.group()
        let inGroup = why == .left
        let chat = inGroup ? group : s.chat
        var id = await s.ana.send("words", in: chat), from = s.ben!
        try await eventually("ben has it") { await s.ben.item("words", in: chat) != nil }
        try await s.quiet()
        switch why {
        case .unsent: try await s.ana.engine.unsend(messageID: id, conversationID: chat)
        case .deletedForMe: #expect(await s.ana.engine.deleteLocallyOutcome(messageID: id, conversationID: chat))
        // Kept past its days by a phone that was not connected since.
        case .old: try await s.ana.run("UPDATE sent_record SET sent_at = ?", [Int64(s.clock.now) - Int64(7.1 * day * 1000)])
        case .blocked: try await s.ana.run("INSERT INTO block (account_id, blocked_at) VALUES (?, 1)", [await s.ben.accountID])
        case .notInAudience: from = try await s.otherPhone(of: s.ben, name: "ben")
        case .left: try await s.ana.engine.changeGroup(conversationID: group, change: .remove([await s.ben.accountID]))
        case .otherChat: break
        case .unknown: id = Identifiers.makeClientID(nowMs: s.clock.now).uuidString
        case .removedDevice: break
        }
        switch why {
        // Asked in a chat the message is not of.
        case .otherChat: try await ask(s, [id], in: group)
        // What came before the change is not answered after it.
        case .left, .removedDevice, .blocked, .old:
            let device = why == .removedDevice ? ID16.random().uuidString : try await s.ben.deviceID()
            try await s.ana.run("UPDATE sent_audience SET device_id = ?, asked_at = 1 WHERE client_id = ?", [device, try #require(ID16(uuidString: id)).bytes])
            await s.ana.engine.noteAsked()
            try await s.reconnect(s.ana)
            try await s.until("looked") { try await s.ana.int("SELECT count(*) FROM sent_audience WHERE asked_at IS NOT NULL") == 0 }
            try await s.quiet()
        default: try await ask(s, [id], in: chat, from: from)
        }
        #expect(try await answers(s, to: from).isEmpty)
        #expect(try await s.ana.int("SELECT coalesce(sum(answers), 0) FROM sent_audience") == 0)
        if from.engine !== s.ben.engine { await s.stop(from) } else { await s.stop() }
    }

    @Test func threeTimesAndOnceForRequestsThatWait() async throws {
        let s = try await AskScene.make()
        let id = await s.ana.send("words", in: s.chat)
        try await eventually("ben has it") { await s.ben.item("words", in: s.chat) != nil }
        await s.ana.engine.setActive(false)
        for _ in 0..<2 { try await s.request([id], in: s.chat, from: s.ben) }
        try await s.quiet(s.ben)
        try await s.online(s.ana)
        try await ask(s, [id])
        // The two that waited are one.
        #expect(try await answers(s, to: s.ben).count == 2)
        for _ in 0..<3 { try await ask(s, [id]) }
        #expect(try await answers(s, to: s.ben).count == 3)
        await s.stop()
    }

    enum Limit: CaseIterable { case device, all }

    @Test(arguments: Limit.allCases) func soManyADay(_ limit: Limit) async throws {
        let s = try await AskScene.make()
        let id = await s.ana.send("words", in: s.chat)
        try await eventually("ben has it") { await s.ben.item("words", in: s.chat) != nil }
        let most = limit == .device ? FixedChoices.messagesAnswersPerDevice : FixedChoices.messagesAnswersInAll
        let device = limit == .device ? try await s.ben.deviceID() : ID16.random().uuidString
        // As many others today, in rows of the first message.
        let greeting = try #require(await s.ana.item("hello", in: s.chat)), hello = try #require(ID16(uuidString: greeting.id))
        try await s.ana.run("DELETE FROM sent_audience WHERE client_id = ?", [hello.bytes])
        try await s.ana.run(
            "INSERT INTO sent_audience (client_id, device_id, answers, answered_at) VALUES (?, ?, ?, ?)", [hello.bytes, device, most, Int64(s.clock.now)]
        )
        try await ask(s, [id])
        #expect(try await answers(s, to: s.ben).isEmpty)
        s.clock.advance(1.1 * day)
        try await ask(s, [id])
        #expect(try await answers(s, to: s.ben).count == 1)
        await s.stop()
    }

    /// A message someone sends never waits behind the answers that wait.
    @Test func whatISendGoesFirst() async throws {
        let s = try await AskScene.make()
        var ids: [String] = []
        for n in 0..<3 { ids.append(await s.ana.send("words \(n)", in: s.chat)) }
        try await eventually("ben has them") { await s.ben.item("words 2", in: s.chat) != nil }
        try await s.quiet()
        await s.server.hold("POST /v1/bundles", of: "ana")
        try await s.request(ids, in: s.chat, from: s.ben)
        try await eventually("the first answer is on its way") { await s.server.waitingCount("POST /v1/bundles") == 1 }
        #expect(await s.ana.probe.unsent == 0)
        _ = await s.ana.send("now", in: s.chat)
        await s.server.release("POST /v1/bundles")
        try await eventually("ben has it") { await s.ben.item("now", in: s.chat) != nil }
        try await s.until("all answered") { try await answers(s, to: s.ben).count == 3 }
        let kinds = try await s.bodies(to: s.ben, from: "ana").suffix(4).map(\.kind)
        #expect(kinds == [.resend, .text, .resend, .resend], "\(kinds)")
        await s.stop()
    }

    /// Plain went to the background with one on its way: it goes again as it was, when Plain is back.
    @Test func oneCutOffGoesWhenPlainIsBack() async throws {
        let s = try await AskScene.make()
        let id = await s.ana.send("words", in: s.chat)
        try await eventually("ben has it") { await s.ben.item("words", in: s.chat) != nil }
        try await s.quiet()
        await s.server.hold("POST /v1/bundles", of: "ana")
        try await s.request([id], in: s.chat, from: s.ben)
        try await eventually("it is on its way") { await s.server.waitingCount("POST /v1/bundles") == 1 }
        let client = try await s.ana.rows("SELECT client_id FROM outbox WHERE kind = 6 AND state = 2") { $0["client_id"] as Data }
        #expect(client.count == 1)
        await s.server.dropCancelledRequests()
        await s.ana.engine.setActive(false)
        #expect(await s.ana.engine.sendDueNow(within: 1))
        #expect(try await s.ana.int("SELECT count(*) FROM outbox WHERE kind = 6") == 1)
        #expect(try await answers(s, to: s.ben).isEmpty)
        // As after a start: nobody's list is read yet.
        await s.ana.engine.dropPins()
        await s.server.release("POST /v1/bundles")
        try await s.online(s.ana)
        try await s.quiet()
        #expect(try await answers(s, to: s.ben).count == 1)
        #expect(try await s.headers(to: s.ben, from: "ana").last?.clientID.bytes == client.first)
        #expect(try await s.ana.int("SELECT sum(answers) FROM sent_audience") == 1)
        await s.stop()
    }

    /// An answer that waited over a day stays when this phone asks for something itself.
    @Test func askingLeavesAnAnswerThatWaits() async throws {
        let s = try await AskScene.make()
        let id = await s.ana.send("words", in: s.chat)
        try await eventually("ben has it") { await s.ben.item("words", in: s.chat) != nil }
        try await s.quiet()
        await s.server.hold("POST /v1/bundles", of: "ana")
        try await s.request([id], in: s.chat, from: s.ben)
        try await eventually("it is on its way") { await s.server.waitingCount("POST /v1/bundles") == 1 }
        await s.server.dropCancelledRequests()
        await s.ana.engine.setActive(false)
        s.clock.advance(1.1 * day)
        try await s.fail(in: s.chat, client: Identifiers.makeClientID(nowMs: s.clock.now), atAnas: true)
        try await s.online(s.ana)
        await s.ana.engine.askNow()
        #expect(try await s.ana.int("SELECT count(*) FROM outbox WHERE kind = 6 AND state = 2") == 1)
        await s.server.release("POST /v1/bundles")
        try await s.quiet()
        #expect(try await answers(s, to: s.ben).count == 1)
        await s.stop()
    }
}
