import BrowserCore
import Foundation
@testable import Messages
@testable import MessagesCore
import PlainSQLite
import Testing

/// An answer fills the placeholder it is for, and nothing else (messages-protocol.md §11 rule 3).
@Suite(.serialized, .timeLimit(.minutes(5))) struct RecoverTests {
    private func placeholders(_ d: TestDevice) async throws -> Int64? {
        try await d.int("SELECT count(*) FROM message WHERE kind = 4 AND state != 4")
    }

    /// As stored: the list shows it a moment later.
    private func unread(_ d: TestDevice, _ chat: String) async -> Int64? {
        try? await d.int("SELECT unread_count FROM conversation WHERE server_id = ?", [chat])
    }

    private func place(_ d: TestDevice, _ id: String) async throws -> [Int64?] {
        let client = try #require(ID16(uuidString: id)).bytes
        return try await d.rows("SELECT seq, server_at FROM message WHERE client_id = ?", [client]) {
            [$0["seq"] as Int64?, $0["server_at"] as Int64?]
        }.first ?? []
    }

    /// The whole way, as two phones do it by themselves.
    @Test(arguments: [false, true]) func aMessageThatDidNotOpenComesBack(_ inGroup: Bool) async throws {
        let s = try await AskScene.make()
        let chat = inGroup ? try await s.group() : s.chat
        let first = await s.ben.send("question", in: chat)
        try await eventually("ana has it") { await s.ana.item("question", in: chat) != nil }
        let count = try #require(await unread(s.ben, chat))
        await s.server.hold("POST /v1/bundles", of: "ben")
        await s.damageNext()
        let id = await s.ana.send("answer", in: chat, replyTo: first)
        try await s.until("it stands as a placeholder") { try await placeholders(s.ben) == 1 }
        let before = try await place(s.ben, id)
        _ = await s.ana.send("after", in: chat)
        try await eventually("the later one is here") { await s.ben.item("after", in: chat) != nil }
        #expect(await unread(s.ben, chat) == count + 2)
        await s.server.release("POST /v1/bundles")
        try await eventually("it is the message") { await s.ben.item("answer", in: chat) != nil }
        #expect(await s.ben.texts(in: chat).suffix(3) == ["question", "answer", "after"])
        #expect(try await place(s.ben, id) == before)
        #expect(await s.ben.item("answer", in: chat)?.reply?.messageID == first)
        #expect(await s.ben.item("answer", in: chat)?.reply?.text == "question")
        #expect(await unread(s.ben, chat) == count + 2)
        #expect(try await s.ben.int("SELECT count(*) FROM receive_failure") == 0)
        try await eventually("ana sees it delivered") { (await s.ana.item("answer", in: chat)?.delivery ?? .sending) >= .delivered }
        // The message itself, later, changes nothing.
        await s.server.replayEnvelope(id, to: "ben")
        try await s.reconnect(s.ben)
        #expect(await s.ben.texts(in: chat).filter { $0 == "answer" }.count == 1)
        #expect(try await placeholders(s.ben) == 0)
        await s.stop()
    }

    @Test func aReactionGoesToItsMessage() async throws {
        let s = try await AskScene.make()
        let hi = try #require(await s.ana.item("hi", in: s.chat))
        let count = try #require(await unread(s.ben, s.chat))
        await s.damageNext()
        try await s.ana.engine.react(emoji: "👍", messageID: hi.id, conversationID: s.chat)
        try await eventually("it is on its message") { await s.ben.item("hi", in: s.chat)?.reactions.map(\.emoji) == ["👍"] }
        #expect(try await placeholders(s.ben) == 0)
        #expect(await s.ben.texts(in: s.chat) == ["hello", "hi"])
        try await eventually("nothing new to read") { await unread(s.ben, s.chat) == count }
        #expect(try await s.ben.int("SELECT count(*) FROM receive_failure") == 0)
        await s.stop()
    }

    @Test func theLongestTextComesBack() async throws {
        let s = try await AskScene.make()
        let text = String(repeating: "漢", count: 4000)
        await s.damageNext()
        _ = await s.ana.send(text, in: s.chat)
        try await eventually("it is the message") { await s.ben.item(text, in: s.chat) != nil }
        #expect(try await s.bodies(to: s.ben, from: "ana").last?.kind == .resend)
        await s.stop()
    }

    enum Order: CaseIterable { case editFirst, answerFirst }

    /// The answer has the words of now; the edit brings its mark, whichever comes first.
    @Test(arguments: Order.allCases) func anEditEndsInTheSameWords(_ order: Order) async throws {
        let s = try await AskScene.make()
        await s.server.hold("POST /v1/bundles", of: "ben")
        let id = try await s.lost("old", in: s.chat), client = try #require(ID16(uuidString: id)).bytes
        try await s.quiet(s.ana)
        if order == .editFirst {
            try await s.ana.engine.edit(messageID: id, conversationID: s.chat, text: "new")
            try await s.until("the edit waits") { try await s.ben.int("SELECT count(*) FROM pending_effect") == 1 }
            try await s.reconnect(s.ben)
            #expect(try await s.ben.int("SELECT count(*) FROM pending_effect") == 1)
            #expect(try await placeholders(s.ben) == 1)
            // Both in one write: a quit after it leaves no edit to count again.
            await s.ben.engine.setApplyAfterCommit {
                let waits = try? await s.ben.int("SELECT count(*) FROM pending_effect"), missing = try? await s.ben.int("SELECT count(*) FROM message WHERE kind = 4")
                #expect(waits == missing)
            }
            await s.server.release("POST /v1/bundles")
        } else {
            // Edited, and its edit not here yet when the answer is.
            try await s.ana.run("UPDATE message SET body = 'new', edit_count = 1, edited_at = ? WHERE client_id = ?", [Int64(s.clock.now), client])
            await s.server.release("POST /v1/bundles")
            try await eventually("it is the message") { await s.ben.item("new", in: s.chat) != nil }
            #expect(await s.ben.item("new", in: s.chat)?.editCount == 0)
            try await s.ana.run("UPDATE message SET body = 'old', edit_count = 0, edited_at = NULL WHERE client_id = ?", [client])
            try await s.ana.engine.edit(messageID: id, conversationID: s.chat, text: "new")
        }
        try await eventually("the new words with their mark") { await s.ben.item("new", in: s.chat)?.editCount == 1 }
        #expect(await s.ben.texts(in: s.chat) == ["hello", "hi", "new"])
        #expect(try await s.ben.int("SELECT count(*) FROM pending_effect") == 0)
        #expect(try await s.ben.int("SELECT count(*) FROM message_edit") == 0)
        await s.stop()
    }

    /// An unsend ends the place, and the edit that waited there.
    @Test func whatWasUnsentStaysSo() async throws {
        let s = try await AskScene.make()
        await s.server.hold("POST /v1/bundles", of: "ben")
        let id = try await s.lost("old", in: s.chat)
        try await s.quiet(s.ana)
        try await s.ana.engine.edit(messageID: id, conversationID: s.chat, text: "new")
        try await s.until("the edit waits") { try await s.ben.int("SELECT count(*) FROM pending_effect") == 1 }
        try await s.ana.engine.unsend(messageID: id, conversationID: s.chat)
        try await eventually("unsent") { await s.ben.texts(in: s.chat) == ["hello", "hi", "<unsent>"] }
        #expect(try await s.ben.int("SELECT count(*) FROM pending_effect") == 0)
        await s.server.release("POST /v1/bundles")
        try await s.quiet()
        #expect(await s.ben.texts(in: s.chat) == ["hello", "hi", "<unsent>"])
        await s.stop()
    }

    enum Sent: CaseIterable {
        case asItWas
        case otherSignature, otherBody, otherVersion, otherNotify, otherReply, otherClass, noSuchMessage, otherPhoneOfTheirs, notAMessage
        case unsent, alreadyHere, noFailure, consumed
    }

    /// Only the message that stood there, as its phone signed it.
    @Test(arguments: Sent.allCases) func onlyTheMessageThatStoodThere(_ sent: Sent) async throws {
        let s = try await AskScene.make()
        let ana = try #require(await s.ana.engine.own), ben = try #require(await s.ben.engine.own)
        let key = try #require(await s.ana.engine.deviceKey), conversation = try #require(ID16(uuidString: s.chat))
        let state = try #require(await s.ana.engine.chain(of: conversation)).sendState
        let client = Identifiers.makeClientID(nowMs: s.clock.now), time = try #require(Identifiers.clientIDTimestamp(client))
        let other = Identifiers.makeClientID(nowMs: s.clock.now), otherTime = try #require(Identifiers.clientIDTimestamp(other))
        try await s.fail(in: s.chat, client: client)
        switch sent {
        case .otherPhoneOfTheirs: try await s.ben.run("UPDATE receive_failure SET sender_device = ?", [ID16.random().uuidString])
        case .unsent: try await s.ben.run("UPDATE message SET state = 4 WHERE kind = 4")
        case .alreadyHere: try await s.ben.run("UPDATE message SET kind = 0, body = 'as it was' WHERE kind = 4")
        case .noFailure: try await s.ben.run("DELETE FROM receive_failure")
        case .consumed:
            try await s.ben.run(
                "INSERT INTO replay (sender_account, sender_device, client_id, sent_at) VALUES (?, ?, ?, ?)",
                [ana.account.uuidString, ana.device.uuidString, client.bytes, Int64(s.clock.now)]
            )
        default: break
        }
        try await s.answer { target in
            let signed = sent == .notAMessage ? BodyEncoder.typing(on: true) : BodyEncoder.text("words")
            var header = EnvelopeHeader(
                envelopeClass: .message, notify: .normal, conversationID: conversation, membershipVersion: state.version, membershipHash: state.hash,
                senderAccount: ana.account, senderDevice: ana.device, recipientAccount: ben.account, recipientDevice: ben.device,
                prekeyID: target.prekey.prekey.prekeyID, clientID: client, senderTs: time, reply: nil, bodyLen: UInt32(signed.count),
                bodyHash: Crypto.sha256(signed)
            )
            // Another key, or another field than the signed one.
            let sig = try Envelope.sign(header: header.encoded(), with: sent == .otherSignature ? DeviceKey() : key)
            switch sent {
            case .noSuchMessage: (header.clientID, header.senderTs) = (other, otherTime)
            case .otherVersion: header.membershipVersion += 1
            case .otherNotify: header.notify = .ping
            case .otherReply: header.reply = ReplyTarget(clientID: other, senderAccount: ana.account)
            case .otherClass: header.envelopeClass = .control
            default: break
            }
            return BodyEncoder.resend(sent == .otherBody ? BodyEncoder.text("others") : signed, header: header, sig: sig)
        }
        // What Ana says next is here: the answer was read.
        _ = await s.ana.send("next", in: s.chat)
        try await eventually("read past it") { await s.ben.item("next", in: s.chat) != nil }
        let shown = await s.ben.texts(in: s.chat)
        let place = switch sent {
        case .asItWas: "words"
        case .unsent: "<unsent>"
        case .alreadyHere: "as it was"
        default: "<unreadable>"
        }
        #expect(shown == ["hello", "hi", place, "next"])
        let consumed = try await s.ben.int("SELECT count(*) FROM replay WHERE client_id = ?", [client.bytes])
        #expect(consumed == (sent == .asItWas || sent == .consumed ? 1 : 0))
        await s.stop()
    }

    /// Ben's other phone opened it, and the account's history brings it here before the answer.
    @Test func theHistoryIsFirst() async throws {
        let s = try await AskScene.make()
        let two = try await s.otherPhone(of: s.ben, name: "ben")
        try await s.quiet()
        await s.server.hold("POST /v1/bundles", of: "ana")
        let id = await s.ana.send("words", in: s.chat)
        try await eventually("on its way") { await s.server.waitingCount("POST /v1/bundles") == 1 }
        await s.damageNext(device: try #require(await s.ben.engine.own).device)
        await s.server.releaseOne("POST /v1/bundles")
        try await eventually("the other phone has it") { await two.item("words", in: s.chat) != nil }
        try await s.until("the history has it") { try await two.int("SELECT count(*) FROM history_out") == 0 }
        try await s.reconnect(s.ben)
        try await eventually("it came from the history") { await s.ben.item("words", in: s.chat)?.id == id }
        try await s.request([id], in: s.chat, from: s.ben)
        await s.server.release("POST /v1/bundles")
        try await s.until("the answer came") { try await s.bodies(to: s.ben, from: "ana").contains { $0.kind == .resend } }
        _ = await s.ana.send("next", in: s.chat)
        try await eventually("read past it") { await s.ben.item("next", in: s.chat) != nil }
        #expect(await s.ben.texts(in: s.chat) == ["hello", "hi", "words", "next"])
        try await s.quiet()
        #expect(try await s.ben.int("SELECT count(*) FROM receive_failure") == 0)
        await s.stop(two)
    }

    /// Recovered here, it is in the account's history like any message: a second phone that opened
    /// the first one keeps it, and one that reads the history alone has it whole.
    @Test(arguments: [true, false]) func theHistoryHasIt(_ secondOpensItself: Bool) async throws {
        let s = try await AskScene.make()
        let two = try await s.otherPhone(of: s.ben, name: "ben")
        try await s.quiet()
        let one = try #require(await s.ben.engine.own).device, second = try #require(await two.engine.own).device
        await two.engine.setActive(false)
        let hi = try #require(await s.ana.item("hi", in: s.chat))
        await s.damageNext(device: one)
        let id = await s.ana.send("old", in: s.chat)
        try await eventually("recovered") { await s.ben.item("old", in: s.chat) != nil }
        await s.damageNext(device: one)
        let picks = MediaTests.Picks()
        let photo = Identifiers.makeClientID(nowMs: s.clock.now).uuidString
        let isSent = await s.ana.engine.send(
            OutgoingMessage(text: "photo", attachments: [OutgoingAttachment(kind: .photo, file: picks.photo())]), id: photo, sentAt: Date(),
            conversationID: s.chat
        )
        #expect(isSent)
        try await eventually("the photo too", seconds: 30) { MediaTests.media(await s.ben.item("photo", in: s.chat)).first?.state == .ready }
        await s.damageNext(device: one)
        try await s.ana.engine.react(emoji: "👍", messageID: hi.id, conversationID: s.chat)
        try await eventually("the reaction too") { await s.ben.item("hi", in: s.chat)?.reactions.map(\.emoji) == ["👍"] }
        try await s.ana.engine.edit(messageID: id, conversationID: s.chat, text: "new")
        try await eventually("edited") { await s.ben.item("new", in: s.chat)?.editCount == 1 }
        try await s.quiet()
        try await s.until("the history has them") { try await s.ben.int("SELECT count(*) FROM history_out") == 0 }

        @Sendable func hasAll(_ d: TestDevice) async -> Bool {
            let words = await d.item("new", in: s.chat), reacted = await d.item("hi", in: s.chat), photo = await d.item("photo", in: s.chat)
            return words?.editCount == 1 && reacted?.reactions.map(\.emoji) == ["👍"] && MediaTests.media(photo).count == 1
        }
        if !secondOpensItself { await s.server.expireQueue(of: second) }
        try await s.online(two)
        try await eventually("the second phone has all", seconds: 30) { await hasAll(two) }
        #expect(await two.texts(in: s.chat) == ["hello", "hi", "new", "media:1:photo"])
        let fresh = try await s.otherPhone(of: s.ben, name: "ben")
        try await eventually("a new phone has all", seconds: 30) { await hasAll(fresh) }
        #expect(await fresh.texts(in: s.chat) == ["hello", "hi", "new", "media:1:photo"])
        await s.stop(two, fresh)
    }

    /// Read with others from the queue, as after an hour away.
    @Test func anAnswerAmongOthersIsTaken() async throws {
        let s = try await AskScene.make()
        await s.server.hold("POST /v1/bundles", of: "ana")
        let id = await s.ana.send("words", in: s.chat)
        try await eventually("on its way") { await s.server.waitingCount("POST /v1/bundles") == 1 }
        await s.damageNext()
        await s.server.releaseOne("POST /v1/bundles")
        try await s.until("it did not open") { try await placeholders(s.ben) == 1 }
        try await eventually("the answer is on its way") { await s.server.waitingCount("POST /v1/bundles") == 1 }
        await s.ben.engine.setActive(false)
        _ = await s.ana.send("one", in: s.chat)
        await s.server.release("POST /v1/bundles")
        _ = await s.ana.send("two", in: s.chat)
        try await s.quiet(s.ana)
        try await s.online(s.ben)
        try await eventually("all of it") { await s.ben.texts(in: s.chat) == ["hello", "hi", "words", "one", "two"] }
        #expect(await s.ben.item("words", in: s.chat)?.id == id)
        await s.stop()
    }

    /// The history's record of a recovered message may have later words than the one a phone got
    /// itself: what is there stays.
    @Test(arguments: [true, false]) func theHistoryNeverChangesAMessageThatIsHere(_ remembersIt: Bool) async throws {
        let s = try await AskScene.make()
        let id = await s.ana.send("old", in: s.chat), client = try #require(ID16(uuidString: id))
        try await eventually("ben has it") { await s.ben.item("old", in: s.chat) != nil }
        if !remembersIt { try await s.ben.run("DELETE FROM replay WHERE client_id = ?", [client.bytes]) }
        let (opened, fields) = try await s.sentAgain(client, try await place(s.ben, id), text: "new")
        try await s.ben.engine.applyBody(opened, fields: fields, heldID: nil, history: .init(recordID: Data(repeating: 1, count: 32)))
        #expect(await s.ben.texts(in: s.chat) == ["hello", "hi", "old"])
        #expect(await s.ben.item("old", in: s.chat)?.editCount == 0)
        await s.stop()
    }

    /// The message itself comes after its unsend: its words go nowhere, the history included.
    @Test func whatWasUnsentLeavesNoWordsInTheHistory() async throws {
        let s = try await AskScene.make()
        await s.server.hold("POST /v1/bundles", of: "ben")
        let id = try await s.lost("old", in: s.chat), client = try #require(ID16(uuidString: id))
        try await s.quiet(s.ana)
        let place = try await place(s.ben, id)
        try await s.ana.engine.unsend(messageID: id, conversationID: s.chat)
        try await eventually("unsent") { await s.ben.texts(in: s.chat) == ["hello", "hi", "<unsent>"] }
        try await s.until("the history is up") { try await s.ben.int("SELECT count(*) FROM history_out") == 0 }
        await s.server.hold("/v1/history/", of: "ben")
        let (opened, fields) = try await s.sentAgain(client, place, text: "old")
        try await s.ben.engine.applyBody(opened, fields: fields, heldID: 9_999)
        #expect(await s.ben.texts(in: s.chat) == ["hello", "hi", "<unsent>"])
        #expect(try await s.ben.int("SELECT count(*) FROM history_out") == 0)
        #expect(try await s.ben.int("SELECT count(*) FROM history_forget") ?? 0 > 0)
        await s.server.release("/v1/history/")
        await s.server.release("POST /v1/bundles")
        await s.stop()
    }

    /// So does an own message's copy that comes after the unsend from another phone.
    @Test func whatIUnsentLeavesNoWordsInTheHistory() async throws {
        let s = try await AskScene.make()
        let id = await s.ana.send("old", in: s.chat), client = try #require(ID16(uuidString: id))
        try await eventually("ben has it") { await s.ben.item("old", in: s.chat) != nil }
        try await s.quiet()
        let place = try await place(s.ana, id)
        try await s.ana.engine.unsend(messageID: id, conversationID: s.chat)
        try await s.quiet(s.ana)
        try await s.until("the history is up") {
            try await s.ana.int("SELECT (SELECT count(*) FROM history_out) + (SELECT count(*) FROM history_forget)") == 0
        }
        await s.server.hold("/v1/history/", of: "ana")
        let (opened, fields) = try await s.sentAgain(client, place, text: "old")
        try await s.ana.run("DELETE FROM replay WHERE client_id = ?", [client.bytes])
        try await s.ana.engine.applyBody(opened, fields: fields, heldID: 9_999)
        #expect(await s.ana.texts(in: s.chat) == ["hello", "hi", "<unsent>"])
        #expect(try await s.ana.int("SELECT count(*) FROM history_out") == 0)
        #expect(try await s.ana.int("SELECT count(*) FROM history_forget") ?? 0 > 0)
        await s.server.release("/v1/history/")
        await s.stop()
    }

    /// What the unread count is made of: a message that came back, and one that did not yet.
    @Test func aCountMadeAgainKeepsThem() async throws {
        let s = try await AskScene.make()
        let count = try #require(await unread(s.ben, s.chat)), hi = try #require(await s.ana.item("hi", in: s.chat))
        await s.damageNext()
        _ = await s.ana.send("back", in: s.chat)
        try await eventually("it is the message") { await s.ben.item("back", in: s.chat) != nil }
        try await s.keepNothing()
        _ = try await s.lost("gone", in: s.chat)
        try await s.ana.run("DROP TRIGGER keep_nothing")
        await s.damageNext()
        try await s.ana.engine.react(emoji: "👍", messageID: hi.id, conversationID: s.chat)
        try await eventually("it is on its message") { await s.ben.item("hi", in: s.chat)?.reactions.map(\.emoji) == ["👍"] }
        try await eventually("two to read") { await unread(s.ben, s.chat) == count + 2 }
        await s.stop()
    }
}
