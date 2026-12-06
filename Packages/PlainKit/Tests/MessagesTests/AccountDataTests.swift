import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// Account data follows the account (docs/messages-account-data.md): the settings record and the
/// history log. Several phones of one account against the scripted server.
@Suite(.serialized) struct AccountDataTests {
    let server = FakeServer()
    static let base = URL(string: "https://fake.invalid")!

    private func device(_ secrets: InMemorySecretStore = InMemorySecretStore()) async -> TestDevice {
        await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets, sleep: { _ in try? await Task.sleep(for: .milliseconds(5)) }
        )
    }

    private func online(_ d: TestDevice) async throws {
        await d.engine.setActive(true)
        try await eventually("connected") { await d.probe.connection == .connected }
    }

    /// A first phone of a new account, online.
    private func signUp(_ name: String) async throws -> TestDevice {
        let d = await device()
        try await d.signUp(name: name, handle: name)
        try await online(d)
        return d
    }

    /// Another phone of the account (the account key came through iCloud Keychain), online.
    private func phone(of first: TestDevice, name: String) async throws -> TestDevice {
        let secrets = InMemorySecretStore()
        let account = try #require(ID16(uuidString: await first.accountID))
        try secrets.store(try #require(try first.secrets.accountKey(account)), account: account)
        return try await signIn(secrets, name: name)
    }

    private func signIn(_ secrets: InMemorySecretStore, name: String) async throws -> TestDevice {
        let d = await device(secrets)
        try await d.engine.signInForDevelopment(name: name)
        try await eventually("ready") { await d.probe.account.isReady }
        try await online(d)
        return d
    }

    /// A reinstall: this phone's own items and files are gone; the account key stays.
    private func reinstall(_ d: TestDevice, name: String) async throws -> TestDevice {
        await d.engine.setActive(false)
        await d.probe.stop()
        try d.secrets.deleteDeviceItems()
        return try await signIn(d.secrets, name: name)
    }

    /// What a conversation shows, line by line: id, author, words, edits, reactions; with
    /// `delivery`, the own messages' Sent, Delivered or Read too.
    private func transcript(_ d: TestDevice, _ conversation: String, delivery: Bool = false) async -> [String] {
        await d.engine.messages(conversationID: conversation, limit: 500).items.filter { !$0.isKeyChangeRow }.map { item in
            let words = switch item.content {
            case .text(let t): t
            case .card(let c, let t): "card:\(c.url.absoluteString):\(t ?? "")"
            case .unsent: "<unsent>"
            case .unreadable: "<unreadable>"
            case .unsupported: "<unsupported>"
            case .notice(let n): "<notice:\(n)>"
            }
            let reactions = item.reactions.map { "\($0.emoji)\($0.senders.sorted())" }.sorted().joined(separator: ",")
            var line = "\(item.id)|\(item.sender.accountID)|\(words)|e\(item.editCount)|\(reactions)"
            if delivery { line += "|\(item.delivery.map { "\($0)" } ?? "-")" }
            return line
        }
    }

    private func same(_ a: TestDevice, _ b: TestDevice, _ conversation: String) async -> Bool {
        let x = await transcript(a, conversation), y = await transcript(b, conversation)
        return !x.isEmpty && x == y
    }

    private func dm(_ a: TestDevice, with handle: String) async throws -> String {
        let friend = try await a.engine.lookUp(handle: handle)
        return try await a.engine.openConversation(withAccount: friend.id)
    }

    private func stop(_ devices: TestDevice...) async {
        for d in devices {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    // MARK: Settings (protocol §9B)

    /// Pins, "marked unread", Read Receipts and deleted chats belong to the account: the other
    /// phone follows at once and a new phone gets them back. Read Receipts stay Off on a new phone
    /// until it has read the account's choice.
    @Test func settingsFollowTheAccount() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("hello", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["hello"] }

        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 has the chat") { await ana2.probe.conversations.contains { $0.id == chat } }

        // Pin on one phone: the other shows it.
        await ana1.engine.setPinned(true, conversationID: chat)
        try await eventually("pinned on ana2") { await ana2.probe.conversations.first { $0.id == chat }?.isPinned == true }
        await ana2.engine.setMarkedUnread(true, conversationID: chat)
        try await eventually("marked on ana1") { await ana1.probe.conversations.first { $0.id == chat }?.isMarkedUnread == true }
        // Read Receipts Off on ana2: ana1 follows; nothing stays queued.
        try await ana2.engine.setReadReceipts(false)
        try await eventually("receipts off on ana1") { await ana1.engine.readReceipts() == false }

        // A new phone: the same choices before anything else; its receipts were Off until it
        // read them.
        let ana3 = try await phone(of: ana1, name: "ana")
        try await eventually("ana3 restored") {
            let row = await ana3.probe.conversations.first { $0.id == chat }
            return row?.isPinned == true && row?.isMarkedUnread == true
        }
        #expect(await ana3.engine.readReceipts() == false)
        #expect(await ana3.engine.readReceiptsOn() == false)

        // Reading ends "marked unread" on the account.
        await ana3.engine.markRead(conversationID: chat)
        try await eventually("unmarked on ana1") { await ana1.probe.conversations.first { $0.id == chat }?.isMarkedUnread == false }

        // Read Receipts back On on one phone: on for all, and now in force.
        try await ana1.engine.setReadReceipts(true)
        try await eventually("receipts on for all") {
            let a = await ana2.engine.readReceiptsOn(), b = await ana3.engine.readReceiptsOn()
            return a && b
        }

        // Deleting the chat on one phone deletes it on the others, and a new phone keeps it gone.
        try await ana2.engine.deleteConversation(conversationID: chat)
        try await eventually("gone on ana1") { await ana1.probe.conversations.contains { $0.id == chat } == false }
        try await eventually("gone on ana3") { await ana3.probe.conversations.contains { $0.id == chat } == false }
        let ana4 = try await phone(of: ana1, name: "ana")
        try await eventually("ana4 settled") { await ana4.engine.readReceiptsOn() }
        #expect(await ana4.probe.conversations.contains { $0.id == chat } == false)
        #expect(await ana4.texts(in: chat).isEmpty)
        // A new message brings it back, without what was deleted.
        _ = await ben.send("still there?", in: chat)
        try await eventually("back on ana4") { await ana4.texts(in: chat) == ["still there?"] }
        try await eventually("back on ana1") { await ana1.texts(in: chat) == ["still there?"] }
        await stop(ana1, ana2, ana3, ana4, ben)
    }

    /// A server that serves an older settings record (rolled back) does not undo a choice a phone
    /// already applied.
    @Test func anOlderSettingsRecordIsIgnored() async throws {
        let ana1 = try await signUp("ana")
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("restored") { await ana2.engine.readReceiptsOn() }
        try await ana1.engine.setReadReceipts(false)
        try await eventually("off on ana2") { await ana2.engine.readReceipts() == false }
        // The server goes back to the record with the switch On, under a newer revision.
        await server.rollBackSettings("ana")
        await ana2.engine.syncSettings()
        #expect(await ana2.engine.readReceipts() == false)
        await stop(ana1, ana2)
    }

    // MARK: History (protocol §9C)

    /// A new phone gets the whole conversation from the account's history log: messages from both
    /// sides, edits, reactions and an unsend. The unsent words leave the server's copy, and the
    /// server holds no words in the clear.
    @Test func aNewPhoneGetsTheHistory() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        let first = await ana1.send("first from ana", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat).count == 1 }
        _ = await ben.send("hi ana", in: chat)
        // Ben's reply comes between Ana's two messages: `send` only queues it, and two sends in
        // flight at once take whichever `seq` the server gives them first (both phones then show
        // that order). Ana answers once she has it, so the server's order is the one below.
        try await eventually("ana1 has ben's reply") { await ana1.texts(in: chat) == ["first from ana", "hi ana"] }
        let gone = await ana1.send("say nothing", in: chat)
        try await eventually("all on ana1") { await ana1.texts(in: chat).count == 3 }
        try await ana1.engine.edit(messageID: first, conversationID: chat, text: "first from ana, edited")
        try await ben.engine.react(emoji: "👍", messageID: first, conversationID: chat)
        try await eventually("ben saw the words") { await ben.texts(in: chat).contains("say nothing") }
        // An edit's words go with the message they edit.
        try await ana1.engine.edit(messageID: gone, conversationID: chat, text: "say nothing at all")
        try await eventually("ben saw the edit") { await ben.texts(in: chat).contains("say nothing at all") }
        try await eventually("the edit is in the log") { await server.historyCount("ana") >= 6 }
        try await ana1.engine.unsend(messageID: gone, conversationID: chat)
        let settled = [
            "first from ana, edited", "hi ana", "<unsent>",
        ]
        try await eventually("ana1 settled") {
            let texts = await ana1.texts(in: chat)
            let reacted = await ana1.item("first from ana, edited", in: chat)?.reactions.count == 1
            return texts == settled && reacted
        }
        try await eventually("ben settled") { await ben.texts(in: chat) == settled }
        try await eventually("the log has it") { await server.historyCount("ana") >= 6 }

        let ana2 = try await phone(of: ana1, name: "ana")
        do {
            try await eventually("ana2 backfilled", seconds: 20) { await same(ana2, ana1, chat) }
        } catch {
            Issue.record("ana1: \(await transcript(ana1, chat))\nana2: \(await transcript(ana2, chat))")
            throw error
        }
        #expect(await ana2.texts(in: chat) == settled)
        // Backfilled history is read: no badge for old messages.
        #expect(await ana2.probe.conversations.first { $0.id == chat }?.unreadCount == 0)
        // The server's copies hold no words in the clear, and the unsent ones are forgotten.
        try await eventually("the log forgot the unsent words") {
            let keys = await ana1.engine.accountDataKeys()
            let records = await server.history["ana"] ?? []
            return keys != nil && !records.contains { r in
                guard case .record(.envelope(let e))? = keys?.openRecord(id: r.id, blob: r.blob), let body = try? Body.parse(e.body) else { return false }
                switch body {
                case .text(let t, _): return t.hasPrefix("say nothing")
                case .editText(_, let t): return t.hasPrefix("say nothing")
                default: return false
                }
            }
        }
        let records = await server.history["ana"] ?? []
        for words in ["first from ana", "hi ana", "say nothing"] {
            #expect(!records.contains { $0.blob.range(of: Data(words.utf8)) != nil })
        }
        let keys = try #require(await ana1.engine.accountDataKeys())
        let opened = records.compactMap { r -> HistoryRecord? in
            if case .record(let rec) = keys.openRecord(id: r.id, blob: r.blob) { return rec }
            return nil
        }
        let texts = opened.compactMap { rec -> String? in
            guard case .envelope(let e) = rec, case .text(let t, _)? = try? Body.parse(e.body) else { return nil }
            return t
        }
        #expect(!texts.contains("say nothing"))
        #expect(texts.contains("first from ana"))
        await stop(ana1, ana2, ben)
    }

    /// Two messages in flight at once take the order the server gives them, whoever pressed Send
    /// first: both sides, and a new phone reading the history log, show that one order.
    @Test func messagesInFlightTogetherTakeTheServersOrder() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("first from ana", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["first from ana"] }
        // Ben's receipt is out: his next bundle is his message.
        try await eventually("delivered") { await ana1.item("first from ana", in: chat)?.delivery == .delivered }
        // Ben presses Send first, but his tries do not reach the server until Ana's message has
        // its seq.
        let tries = await server.count("POST /v1/bundles")
        await server.holdBundles(of: "ben", true)
        _ = await ben.send("hi ana", in: chat)
        try await eventually("ben's first try failed") { await server.count("POST /v1/bundles") > tries }
        _ = await ana1.send("say nothing", in: chat)
        try await eventually("ana's is on the server") { await ana1.item("say nothing", in: chat)?.delivery ?? .sending >= .sent }
        await server.holdBundles(of: "ben", false)
        let order = ["first from ana", "say nothing", "hi ana"]
        try await eventually("ana1 in the server's order") { await ana1.texts(in: chat) == order }
        try await eventually("ben in the server's order") { await ben.texts(in: chat) == order }
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 backfilled") { await same(ana2, ana1, chat) }
        #expect(await ana2.texts(in: chat) == order)
        await stop(ana1, ana2, ben)
    }

    /// History from before the log existed: a device that stored messages earlier sends them up
    /// once as snapshots, and a new phone shows them.
    @Test func historyFromBeforeTheLogComesAlong() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("old one", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["old one"] }
        try await ben.engine.react(emoji: "❤️", messageID: try #require(await ben.item("old one", in: chat)?.id), conversationID: chat)
        try await eventually("ana1 has the reaction") { await ana1.item("old one", in: chat)?.reactions.count == 1 }
        // As if these came before the log: the log forgets them, and the store marks them for
        // the one-time snapshot.
        try await eventually("uploaded") { await server.historyCount("ana") >= 2 }
        let store = try #require(await ana1.engine.store)
        _ = try await store.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO history_seed (message_id) SELECT id FROM message WHERE seq IS NOT NULL")
        }
        await server.dropHistory("ana")
        await ana1.engine.flushHistory()
        try await eventually("snapshot uploaded") { await server.historyCount("ana") >= 1 }

        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 has the old message", seconds: 20) { await same(ana2, ana1, chat) }
        await stop(ana1, ana2, ben)
    }

    /// The server's daily history budget (N17, api §4C): a read past it answers 429 `quota`. The
    /// new phone stays signed in and keeps its cursor, and a later read takes up where it stopped.
    @Test func historyWaitsOutTheDailyBudget() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("before the budget", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["before the budget"] }
        try await eventually("in the log") { await server.historyCount("ana") >= 1 }

        await server.refuse("GET /v1/history/records", times: 1000, status: 429, code: "quota")
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 asked") { await server.count("GET /v1/history/records") >= 1 }
        await ana2.engine.readHistory()
        #expect(await ana2.texts(in: chat).isEmpty)
        #expect(await ana2.probe.account.isReady)

        // The next day (the refusal ends): the next read restores it.
        await server.refuse("GET /v1/history/records", times: 0, status: 429, code: "quota")
        await ana2.engine.readHistory()
        try await eventually("ana2 restored") { await ana2.texts(in: chat) == ["before the budget"] }
        await stop(ana1, ana2, ben)
    }

    /// A friend's new phone learns this account's name: it is sent again when the friend's device
    /// list grows (M25).
    @Test func aFriendsNewPhoneLearnsTheName() async throws {
        let ana = try await signUp("ana")
        try await ana.engine.setProfile(MessagesProfile(name: "Ana Gómez"))
        let ben1 = try await signUp("ben")
        let chat = try await dm(ana, with: "ben")
        _ = await ana.send("hello", in: chat)
        try await eventually("ben1 knows her name") { await ben1.probe.friends.first?.name == "Ana Gómez" }
        let before = await server.count("POST /v1/bundles")
        let ben2 = try await phone(of: ben1, name: "ben")
        try await eventually("ben2 knows her name") { await ben2.probe.conversations.first { $0.id == chat }?.title == "Ana Gómez" }
        // Ana sent her name again for the new device.
        try await eventually("a resend") { await server.count("POST /v1/bundles") > before }
        await stop(ana, ben1, ben2)
    }

    // MARK: Convergence (owner, 2026-12-05)

    /// "for the chat history accounts need to sync across devices and ensure it doesn't break
    /// apart and make conversations incoherent": three phones of Ana and her friend Ben. Sends
    /// from all four interleave; one phone goes offline and comes back; a phone is added midway
    /// and another is reinstalled midway. At the end every phone shows the same transcript, in the
    /// server's order, with the same edits, reactions, unsends and receipts.
    @Test func threePhonesAndAFriendConverge() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        var ids = [String]()
        ids.append(await ana1.send("a1: hi Ben", in: chat))
        try await eventually("ben has a1") { await ben.texts(in: chat).count == 1 }
        ids.append(await ben.send("b1: hi Ana", in: chat))

        // A second phone joins; both of Ana's phones and Ben write at once.
        let ana2 = try await phone(of: ana1, name: "ana")
        ids.append(await ana2.send("a2: from my other phone", in: chat))
        ids.append(await ben.send("b2: nice", in: chat))
        ids.append(await ana1.send("a1: back on the first", in: chat))
        try await eventually("ben has five") { await ben.texts(in: chat).count == 5 }
        try await eventually("ana1 and ana2 have five") {
            let a = await ana1.texts(in: chat).count, b = await ana2.texts(in: chat).count
            return a == 5 && b == 5
        }
        try await ana2.engine.react(emoji: "😀", messageID: ids[1], conversationID: chat)
        try await ana1.engine.edit(messageID: ids[2], conversationID: chat, text: "a2: from my other phone (edited on the first)")

        // ana2 goes offline; the others keep writing; a third phone joins meanwhile.
        try await eventually("ana2 settled before going") { await ana2.texts(in: chat).count == 5 }
        await ana2.engine.setActive(false)
        ids.append(await ben.send("b3: while you were away", in: chat))
        let ana3 = try await phone(of: ana1, name: "ana")
        ids.append(await ana3.send("a3: the third phone", in: chat))
        ids.append(await ben.send("b4: three phones!", in: chat))
        try await eventually("ben has a3") { await ben.texts(in: chat).contains("a3: the third phone") }
        try await ben.engine.react(emoji: "🎉", messageID: ids[6], conversationID: chat)
        let unsent = await ana1.send("a1: oops", in: chat)
        try await eventually("ben and ana3 saw oops") {
            let b = await ben.texts(in: chat).contains("a1: oops"), c = await ana3.texts(in: chat).contains("a1: oops")
            return b && c
        }
        try await ana3.engine.unsend(messageID: unsent, conversationID: chat)

        // ana1 is reinstalled midway; ana2 comes back.
        let ana1b = try await reinstall(ana1, name: "ana")
        try await online(ana2)
        ids.append(await ana2.send("a2: I'm back", in: chat))
        ids.append(await ana1b.send("a1: reinstalled", in: chat))
        ids.append(await ben.send("b5: welcome back", in: chat))
        try await eventually("ana2 has b5") { await ana2.texts(in: chat).contains("b5: welcome back") }
        try await ana2.engine.react(emoji: "👋", messageID: ids[10], conversationID: chat)
        // Ben reads everything: read receipts go to every phone of Ana.
        try await eventually("ben has everything") { await ben.texts(in: chat).count == 12 }
        await ben.engine.markRead(conversationID: chat)

        let phones = [("ana1b", ana1b), ("ana2", ana2), ("ana3", ana3)]
        // The end state, not the first moment they agree: Ben's read receipts may still be on
        // their way while every phone shows Delivered alike.
        @Sendable func allRead(_ d: TestDevice) async -> Bool {
            await d.engine.messages(conversationID: chat, limit: 500).items.allSatisfy { item in
                if case .unsent = item.content { return true }
                return !item.sender.isMe || item.delivery == .read
            }
        }
        do {
            try await eventually("Ana's phones agree", seconds: 45) {
                // Read never goes back: once ana1b shows it, equal transcripts read after show it too.
                let read = await allRead(ana1b)
                let a = await transcript(ana1b, chat, delivery: true)
                let b = await transcript(ana2, chat, delivery: true)
                let c = await transcript(ana3, chat, delivery: true)
                return read && a.count == 12 && a == b && b == c
            }
        } catch {
            var dump = ""
            for (name, d) in phones { dump += "\n\(name): \(await transcript(d, chat, delivery: true).joined(separator: "\n  "))" }
            dump += "\nben: \(await transcript(ben, chat).joined(separator: "\n  "))"
            Issue.record("\(error)\(dump)")
            throw error
        }
        // Ben sees the same messages, edits and reactions (his own view of delivery aside).
        try await eventually("Ben agrees", seconds: 20) {
            await same(ben, ana2, chat)
        }
        // One canonical order: the server's seq, the same on every phone, with no gaps or repeats.
        let order = await ana3.engine.messages(conversationID: chat, limit: 500).items.map(\.id)
        #expect(Set(order).count == order.count)
        let bensOrder = await ben.engine.messages(conversationID: chat, limit: 500).items.map(\.id)
        #expect(order == bensOrder)
        let expected = await transcript(ana2, chat)
        #expect(expected.contains { $0.contains("a2: from my other phone (edited on the first)") && $0.contains("|e1|") })
        #expect(expected.contains { $0.hasPrefix(unsent) && $0.contains("<unsent>") })
        #expect(expected.contains { $0.hasPrefix(ids[1]) && $0.contains("😀") })
        // Every own message Ben read shows Read on every phone of Ana.
        for (name, d) in phones {
            let mine = await d.engine.messages(conversationID: chat, limit: 500).items.filter { item in
                if case .unsent = item.content { return false }
                return item.sender.isMe
            }
            #expect(mine.allSatisfy { $0.delivery == .read }, "\(name): \(mine.map { "\($0.text ?? ""):\(String(describing: $0.delivery))" })")
        }
        await stop(ana1b, ana2, ana3, ben)
    }
}
