import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import SQLite3
import Synchronization
import Testing

/// Account data follows the account (docs/messages-account-data.md): the settings record and the
/// history log. Several phones of one account against the scripted server.
@Suite(.serialized) struct AccountDataTests {
    let server = FakeServer()
    static let base = URL(string: "https://fake.invalid")!

    private func device(
        _ secrets: InMemorySecretStore = InMemorySecretStore(), directory: URL? = nil, sleeps: Sleeps? = nil,
        now: (@Sendable () -> UInt64)? = nil
    ) async -> TestDevice {
        await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: directory,
            sleep: { seconds in
                sleeps?.record(seconds)
                try? await Task.sleep(for: .milliseconds(5))
            },
            now: now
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
    private func phone(of first: TestDevice, name: String, now: (@Sendable () -> UInt64)? = nil) async throws -> TestDevice {
        let secrets = InMemorySecretStore()
        let account = try #require(ID16(uuidString: await first.accountID))
        try secrets.store(try #require(try first.secrets.accountKey(account)), account: account)
        return try await signIn(secrets, name: name, now: now)
    }

    private func signIn(_ secrets: InMemorySecretStore, name: String, now: (@Sendable () -> UInt64)? = nil) async throws -> TestDevice {
        let d = await device(secrets, now: now)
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
            case .media(let items, let t): "media:\(items.count):\(t ?? "")"
            case .file(let f, let t): "file:\(f.name ?? ""):\(t ?? "")"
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

    /// The history records a phone parked until its sender's pin moves (review N7).
    private func parked(_ d: TestDevice) async -> Int {
        let store = await d.engine.store
        return Int((try? await store?.read { db in try db.int("SELECT count(*) FROM history_wait") ?? 0 }) ?? 0)
    }

    /// Records a phone accepted and has not sent up yet.
    private func unsent(_ d: TestDevice) async -> Int {
        let store = await d.engine.store
        return Int((try? await store?.read { db in try db.int("SELECT count(*) FROM history_out") ?? 0 }) ?? 0)
    }

    private func unread(_ d: TestDevice, _ conversation: String) async -> Int? {
        await d.probe.conversations.first { $0.id == conversation }?.unreadCount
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

    /// The countdown's one-time moment (owner, 2026-12-16, countdown-answers-clear) is the
    /// account's: due on every phone until one of them has it, then had on all of them and on a
    /// new one; it never comes back, and an older build's record keeps it (unknown members stay).
    @Test func aOneTimeMomentFollowsTheAccount() async throws {
        let topic = FixedChoices.messagesCountdownIntroTopic
        let ana1 = try await signUp("ana")
        let ana2 = try await phone(of: ana1, name: "ana")
        #expect(await ana1.engine.isTaught(topic) == false, "everybody gets it once")
        #expect(await ana2.engine.isTaught(topic) == false)
        await ana1.engine.markTaught(topic)
        #expect(await ana1.engine.isTaught(topic), "at once on the phone that had it")
        try await eventually("had on ana2") { await ana2.engine.isTaught(topic) }
        let ana3 = try await phone(of: ana1, name: "ana")
        try await eventually("had on a new phone") { await ana3.engine.isTaught(topic) }
        // Another setting written later keeps it: the topics only ever add up.
        try await ana2.engine.setReadReceipts(false)
        try await eventually("receipts off on ana1") { await ana1.engine.readReceipts() == false }
        #expect(await ana1.engine.isTaught(topic))
        #expect(await ana3.engine.isTaught("another-topic") == false)
        // The record itself still holds it after that write: a phone added now reads it from the
        // server (Codex r1: not only the phones' own mirrors).
        let ana4 = try await phone(of: ana1, name: "ana")
        try await eventually("ana4 settled") { await ana4.engine.readReceipts() == false }
        try await eventually("had on a phone added after another write") { await ana4.engine.isTaught(topic) }
        await stop(ana1, ana2, ana3, ana4)
    }

    /// The quick reactions learn the emoji the person reacts with, on every phone of the account
    /// and on a new one (any-emoji-reactions): the uses ride the settings record, sealed.
    @Test func reactionUsesFollowTheAccount() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        let id = await ben.send("hi Ana", in: chat)
        try await eventually("ana has it") { await ana1.texts(in: chat).count == 1 }
        let ana2 = try await phone(of: ana1, name: "ana")
        #expect(await ana2.engine.quickReactions() == QuickReactions.defaults)
        try await ana1.engine.react(emoji: "🦖", messageID: id, conversationID: chat)
        #expect(await ana1.engine.quickReactions().row.last == "🦖", "at once on the phone that reacted")
        try await eventually("ana2 learns it") { await ana2.engine.quickReactions().row.contains("🦖") }
        // A removal teaches nothing; a skin-toned ZWJ emoji is one emoji.
        try await eventually("ana2 has the message") { await ana2.texts(in: chat).count == 1 }
        try await ana2.engine.react(emoji: nil, messageID: id, conversationID: chat)
        try await ana2.engine.react(emoji: "👩🏽‍🚀", messageID: id, conversationID: chat)
        try await eventually("ana1 learns the second") { await ana1.engine.quickReactions().row.contains("👩🏽‍🚀") }
        #expect(await ana1.engine.quickReactions().row.contains("🦖"), "both phones' uses kept")
        // Text is refused, here as on every recipient.
        await #expect(throws: (any Error).self) { try await ana1.engine.react(emoji: "ok", messageID: id, conversationID: chat) }
        let ana3 = try await phone(of: ana1, name: "ana")
        try await eventually("a new phone has them") {
            let row = await ana3.engine.quickReactions().row
            return row.contains("🦖") && row.contains("👩🏽‍🚀")
        }
        await stop(ana1, ana2, ana3, ben)
    }

    /// The uses' merge in the record: a union, so applying the pending list twice changes nothing,
    /// and other members stay.
    @Test func reactionUsesMergeIntoTheRecord() {
        var record: [String: Any] = ["reaction_uses": ["🔥": [NSNumber(value: 10)]], "future_member": 7]
        MessagesEngine.apply(.reactionUse("🔥", at: 20), to: &record)
        MessagesEngine.apply(.reactionUse("🔥", at: 20), to: &record)
        MessagesEngine.apply(.reactionUse("🙏", at: 5), to: &record)
        let uses = ReactionUses(json: record["reaction_uses"])
        #expect(uses.times == ["🔥": [20, 10], "🙏": [5]])
        #expect(record["future_member"] as? Int == 7)
    }

    /// The record's merge: a topic is added once, never removed, and other members stay.
    @Test func taughtMergesIntoTheRecord() {
        var record: [String: Any] = ["taught": ["older"], "future_member": 7]
        MessagesEngine.apply(.taught("countdown-answers"), to: &record)
        MessagesEngine.apply(.taught("countdown-answers"), to: &record)
        #expect(record["taught"] as? [String] == ["older", "countdown-answers"])
        #expect(record["future_member"] as? Int == 7)
    }

    /// A deleted chat leaves the other phone's list when the deleting phone's `sync` message gets
    /// there before the settings record does (the record is held back here), and stays gone once
    /// the record follows.
    /// Hidden messages (docs/state-rules.md, "Messages: hidden messages"): Hide Media and the
    /// marks are the account's, on every phone of it, and never the other person's.
    @Test func hiddenMessagesFollowTheAccount() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        let hello = await ana1.send("hello", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["hello"] }
        await ana1.engine.setHidden(true, messageID: hello, conversationID: chat)
        await ana1.engine.setHidesMedia(true, conversationID: chat)

        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 restored") {
            let row = await ana2.probe.conversations.first { $0.id == chat }
            let item = await ana2.engine.messages(conversationID: chat, limit: 50).items.first { $0.id == hello }
            return row?.hidesMedia == true && item?.isHidden == true
        }
        // Unhide on one phone: the other follows.
        await ana2.engine.setHidden(false, messageID: hello, conversationID: chat)
        await ana2.engine.setHidesMedia(false, conversationID: chat)
        try await eventually("ana1 follows") {
            let row = await ana1.probe.conversations.first { $0.id == chat }
            let item = await ana1.engine.messages(conversationID: chat, limit: 50).items.first { $0.id == hello }
            return row?.hidesMedia == false && item?.isHidden == false
        }
        #expect(await ben.engine.messages(conversationID: chat, limit: 50).items.allSatisfy { !$0.isHidden })
        #expect(await ben.probe.conversations.first { $0.id == chat }?.hidesMedia == false)
    }

    // MARK: Gallery pins (chat-gallery design §7)

    /// Each phone's gallery pins, item to `local_only`.
    private func galleryPins(_ d: TestDevice) async -> [String: Int64] {
        let store = await d.engine.store
        return ((try? await store?.read { db in
            var pins = [String: Int64]()
            for r in try Row.fetchAll(db, sql: "SELECT item, local_only FROM gallery_pin") { pins[r["item"] as String] = r["local_only"] as Int64 }
            return pins
        }) ?? nil) ?? [:]
    }

    /// Each phone's gallery pins, item to `(localOnly, pinnedAt)`.
    private func galleryPinRows(_ d: TestDevice) async -> [String: (localOnly: Int64, pinnedAt: UInt64?)] {
        let store = await d.engine.store
        return ((try? await store?.read { db in
            var pins = [String: (localOnly: Int64, pinnedAt: UInt64?)]()
            for r in try Row.fetchAll(db, sql: "SELECT item, local_only, pinned_at FROM gallery_pin") {
                let at = (r["pinned_at"] as Int64?).flatMap { $0 >= 0 ? UInt64($0) : nil }
                pins[r["item"] as String] = (r["local_only"] as Int64, at)
            }
            return pins
        }) ?? nil) ?? [:]
    }

    /// The pins in the order the gallery shows them, oldest first.
    private func galleryPinOrder(_ d: TestDevice) async -> [String] {
        let store = await d.engine.store
        return ((try? await store?.read { db in
            try Row.fetchAll(db, sql: "SELECT item FROM gallery_pin ORDER BY pinned_order").map { $0["item"] as String }
        }) ?? nil) ?? []
    }

    private func settingsPending(_ d: TestDevice) async -> Bool {
        let store = await d.engine.store
        return ((try? await store?.read { db in try db.engineValue("settings.pending") }) ?? nil) != nil
    }

    /// Opens an account's settings record from the server (or falls back to the device's cached
    /// `settings.record` JSON), returning the serialized JSON bytes if present.
    private func settingsRecordData(_ d: TestDevice, account: String) async throws -> Data? {
        if let blob = await server.settings[account]?.blob {
            let keys = try #require(await d.engine.accountDataKeys())
            guard case .plaintext(let json) = keys.openSettings(blob) else {
                Issue.record("could not open \(account)'s settings record")
                return nil
            }
            return json
        }
        let store = await d.engine.store
        return (try? await store?.read { db in try db.engineValue("settings.record") }) ?? nil
    }

    /// The `gallery_pins` carried in an account's own settings record, empty when none exist.
    private func recordGalleryPins(_ d: TestDevice, account: String) async throws -> [String: [String]] {
        guard let data = try await settingsRecordData(d, account: account) else { return [:] }
        let record = MessagesEngine.settingsJSON(data)
        return ((record["gallery_pins"] as? [String: Any]) ?? [:]).compactMapValues { $0 as? [String] }
    }

    private func galleryKey(_ message: String) throws -> String {
        MessagesEngine.galleryKey(message: try #require(ID16(uuidString: message)), attachment: 0)
    }

    private func sendFile(_ name: String, from device: TestDevice, in conversation: String) async throws -> String {
        let url = FileManager.default.temporaryDirectory.appending(path: "plain-account-test-\(UUID().uuidString)-\(name)")
        try Data("hello \(name)".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let id = Identifiers.makeClientID(nowMs: await device.engine.nowMs).uuidString
        let ok = await device.engine.send(
            OutgoingMessage(text: "", attachments: [OutgoingAttachment(kind: .file, file: url, name: name)]),
            id: id, sentAt: Date(), conversationID: conversation
        )
        #expect(ok)
        return id
    }

    /// Two phones pin at once while the record is held: one write loses the race, reads the
    /// record again and goes on top (a conflict), so both pins are the account's, on both phones
    /// and on a new one (the pins outlive a reinstall through the account, review code-9).
    @Test func galleryPinsFollowTheAccountThroughAConflict() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        let a = try await sendFile("first.txt", from: ana1, in: chat)
        let b = try await sendFile("second.txt", from: ana1, in: chat)
        try await eventually("ben has them", seconds: 30) {
            await ben.engine.galleryPage(.files, conversationID: chat, after: nil, includeHidden: true).items.count == 2
        }
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 has them", seconds: 30) {
            await ana2.engine.galleryPage(.files, conversationID: chat, after: nil, includeHidden: true).items.count == 2
        }
        let ka = try galleryKey(a), kb = try galleryKey(b)

        // The writes alone are held: each phone reads the record first, and a held read counted
        // as a waiting write let one phone write after the other had landed, with no conflict
        // (FLAKY in the merge gate of 2026-12-15).
        await server.hold("PUT /v1/account/settings")
        #expect(await ana1.engine.setGalleryPinned(true, key: ka, conversationID: chat))
        #expect(await ana2.engine.setGalleryPinned(true, key: kb, conversationID: chat))
        // Both phones' writes are under way on the same record (review indep-8): one of them
        // loses the race when they go.
        try await eventually("both writes wait at the server") { await server.waitingCount("PUT /v1/account/settings") == 2 }
        let conflictsBefore = await server.settingsConflicts["ana"] ?? 0
        await server.release("PUT /v1/account/settings")
        try await eventually("both pins on both phones") {
            let one = await galleryPins(ana1), two = await galleryPins(ana2)
            let pendingOne = await settingsPending(ana1), pendingTwo = await settingsPending(ana2)
            let settled = !pendingOne && !pendingTwo
            return settled && one == [ka: 0, kb: 0] && two == [ka: 0, kb: 0]
        }
        #expect((await server.settingsConflicts["ana"] ?? 0) > conflictsBefore, "one write met a conflict, and recovered")
        // Pins are personal to Ana's account: Ben received neither pin.
        await ben.engine.syncSettings()
        #expect(await galleryPins(ben).isEmpty)
        #expect(try await recordGalleryPins(ben, account: "ben").isEmpty)
        #expect(await ben.engine.galleryPinned(.files, conversationID: chat, includeHidden: true).isEmpty)
        // Unpin on one phone: gone from the other.
        #expect(await ana2.engine.setGalleryPinned(false, key: ka, conversationID: chat))
        try await eventually("unpinned on ana1") { await galleryPins(ana1) == [kb: 0] }
        // A new phone of the account (a reinstall) gets the pin back from the record.
        let ana3 = try await phone(of: ana1, name: "ana")
        try await eventually("ana3 restored") { await galleryPins(ana3) == [kb: 0] }
        // After unpin and restore, Ben still has no gallery pins.
        await ben.engine.syncSettings()
        #expect(await galleryPins(ben).isEmpty)
        #expect(try await recordGalleryPins(ben, account: "ben").isEmpty)
        #expect(await ben.engine.galleryPinned(.files, conversationID: chat, includeHidden: true).isEmpty)
        await stop(ana1, ana2, ana3, ben)
    }

    /// A pin past the record's limit stays on this phone (`local_only`). The order of a pin and an
    /// unpin made while the record is held decides: a pin made while full stays this phone's own
    /// though an unpin after it frees a place; an unpin first makes room, and the pin after it
    /// is the account's.
    @Test func aPinPastTheLimitStaysOnThisPhoneInTheOrderItWasMade() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        let x = try await sendFile("one.txt", from: ana1, in: chat)
        let y = try await sendFile("two.txt", from: ana1, in: chat)
        let z = try await sendFile("three.txt", from: ana1, in: chat)
        let w = try await sendFile("four.txt", from: ana1, in: chat)
        try await eventually("ben has them", seconds: 30) {
            await ben.engine.galleryPage(.files, conversationID: chat, after: nil, includeHidden: true).items.count == 4
        }
        let ana2 = try await phone(of: ana1, name: "ana")
        // The record full: pins of messages not here (kept, waiting for them).
        let full = (0..<FixedChoices.messagesGalleryPinsSynced).map { MessagesEngine.galleryKey(message: .random(), attachment: Int64($0 % 3)) }
        #expect(await ana1.engine.noteSettings(full.map { MessagesEngine.SettingsOp.galleryPin(chat, $0, true) }))
        try await eventually("ana2 has the full record") {
            let pins = await galleryPins(ana2)
            let pending = await settingsPending(ana1)
            return pins.count == full.count && !pending
        }
        let kx = try galleryKey(x), ky = try galleryKey(y)

        // Pin while full, then unpin one: the pin stays this phone's own.
        await server.hold("/v1/account/settings")
        #expect(await ana1.engine.setGalleryPinned(true, key: kx, conversationID: chat))
        #expect(await ana1.engine.setGalleryPinned(false, key: full[0], conversationID: chat))
        await server.release("/v1/account/settings")
        try await eventually("settled") { await settingsPending(ana1) == false }
        try await eventually("ana2 follows the unpin") { await galleryPins(ana2)[full[0]] == nil }
        #expect(await galleryPins(ana1)[kx] == 1, "kept on this phone only")
        #expect(await galleryPins(ana2)[kx] == nil, "not the account's")

        // Unpin first, then pin: the place freed takes it, on the account.
        await server.hold("/v1/account/settings")
        #expect(await ana1.engine.setGalleryPinned(false, key: full[1], conversationID: chat))
        #expect(await ana1.engine.setGalleryPinned(true, key: ky, conversationID: chat))
        await server.release("/v1/account/settings")
        try await eventually("ana2 has it") {
            let two = await galleryPins(ana2)
            return two[ky] == 0 && two[full[1]] == nil
        }
        #expect(await galleryPins(ana1)[ky] == 0)

        // Two pins while full, kept together: both this phone's own, in the order they were
        // made, after the one kept before (review code-10).
        let kz = try galleryKey(z), kw = try galleryKey(w)
        // The record full again (ky took full[1]'s place; full[0]'s is free).
        let filler = MessagesEngine.galleryKey(message: .random(), attachment: 0)
        #expect(await ana1.engine.noteSettings([MessagesEngine.SettingsOp.galleryPin(chat, filler, true)]))
        try await eventually("full again") {
            let pending = await settingsPending(ana1)
            let pins2 = await galleryPins(ana2)
            return pins2[filler] == 0 && !pending
        }
        await server.hold("/v1/account/settings")
        #expect(await ana1.engine.setGalleryPinned(true, key: kz, conversationID: chat))
        #expect(await ana1.engine.setGalleryPinned(true, key: kw, conversationID: chat))
        await server.release("/v1/account/settings")
        try await eventually("settled") { await settingsPending(ana1) == false }
        let pins = await galleryPins(ana1)
        #expect(pins[kz] == 1 && pins[kw] == 1, "kept on this phone only")
        let order = await galleryPinOrder(ana1).filter { [kx, kz, kw].contains($0) }
        #expect(order == [kx, kz, kw])
        await stop(ana1, ana2, ben)
    }

    /// A pin of a message unsent before the pin is written takes no place: nothing kept, nothing
    /// sent (review code-9: the message is read again inside the pin's own write).
    @Test func aPinOfAnUnsentMessageTakesNoPlace() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        let gone = try await sendFile("nevermind.txt", from: ana1, in: chat)
        try await eventually("ben has it", seconds: 30) {
            await ben.engine.galleryPage(.files, conversationID: chat, after: nil, includeHidden: true).items.count == 1
        }
        try await ana1.engine.unsend(messageID: gone, conversationID: chat)
        try await eventually("unsent") { await ana1.texts(in: chat) == ["<unsent>"] }
        let key = try galleryKey(gone)
        #expect(await ana1.engine.setGalleryPinned(true, key: key, conversationID: chat) == false)
        #expect(await galleryPins(ana1).isEmpty)
        #expect(await settingsPending(ana1) == false)
        await stop(ana1, ben)
    }

    /// 200 link pins across 200 chats with long keys stay within the serialized byte budget:
    /// overflow stays local-only, the settings record seals without `tooLarge`, and later
    /// unrelated settings still sync (review round 1, 3.6).
    @Test func galleryPinByteBudgetKeepsOverflowLocalAndSyncsOtherSettings() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("hello", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["hello"] }
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 has the chat") { await ana2.probe.conversations.contains { $0.id == chat } }

        // 200 long link keys spread across 200 distinct chats (~123 KB total with timestamps if all
        // synced, exceeding AccountData.settingsMaxBlobBytes).
        let baseMs = await ana1.engine.nowMs
        let suffix = String(repeating: "a", count: 240)
        let pairs: [(chat: String, key: String, at: UInt64)] = (0..<FixedChoices.messagesGalleryPinsSynced).map { i in
            (ID16.random().uuidString, "\(ID16.random().uuidString)/l\(suffix)", baseMs + UInt64(i))
        }
        #expect(await ana1.engine.noteSettings(pairs.map { MessagesEngine.SettingsOp.galleryPin($0.chat, $0.key, true, at: $0.at) }))
        try await eventually("settings write succeeds and drains pending", seconds: 30) {
            await settingsPending(ana1) == false
        }
        let pins1 = await galleryPins(ana1)
        let synced = pins1.filter { $0.value == 0 }
        let localOnly = pins1.filter { $0.value == 1 }
        #expect(pins1.count == pairs.count, "all 200 pins retained locally or synced")
        #expect(!synced.isEmpty, "pins fitting the byte budget synced")
        #expect(!localOnly.isEmpty, "pins past the byte budget stayed local-only")
        let blob = try #require(await server.settings["ana"]?.blob)
        #expect(blob.count <= AccountData.settingsMaxBlobBytes)
        let json = try #require(try await settingsRecordData(ana1, account: "ana"))
        #expect(AccountData.settingsCanSeal(jsonBytes: json.count))
        try await eventually("ana2 mirrored the synced subset") {
            await galleryPins(ana2) == synced
        }
        // An unrelated setting written afterward still syncs cleanly.
        try await ana1.engine.setReadReceipts(false)
        try await eventually("read receipts synced to ana2") { await ana2.engine.readReceipts() == false }
        #expect(await settingsPending(ana1) == false)
        await stop(ana1, ana2, ben)
    }

    /// Pin budget accounts for the complete serialized record (review round 2, 3.3): 500 hidden
    /// marks across 150 chats, 300 trust entries and 153 link pins across 153 chats still write
    /// cleanly, unrelated settings still sync, pins past the record's remaining room stay
    /// local-only, and no pins are lost.
    @Test func galleryPinBudgetAccountsForFullRecordWithMarksAndTrust() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("hello", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["hello"] }
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 has the chat") { await ana2.probe.conversations.contains { $0.id == chat } }

        let markChats = (0..<150).map { _ in ID16.random().uuidString }
        let markOps: [MessagesEngine.SettingsOp] = (0..<FixedChoices.messagesHiddenSyncedMarks).map { i in
            .hideMessage(markChats[i % markChats.count], ID16.random().uuidString, true)
        }
        let trustOps: [MessagesEngine.SettingsOp] = (0..<300).map { _ in
            .trust(ID16.random().uuidString, key: String(repeating: "k", count: 22), verified: true)
        }
        let baseMs = await ana1.engine.nowMs
        let pinPairs: [(chat: String, key: String, at: UInt64)] = (0..<153).map { i in
            (ID16.random().uuidString, MessagesEngine.galleryKey(message: .random(), link: "https://example.com/\(i)"), baseMs + UInt64(i))
        }
        let pinOps: [MessagesEngine.SettingsOp] = pinPairs.map { .galleryPin($0.chat, $0.key, true, at: $0.at) }

        #expect(await ana1.engine.noteSettings(markOps + trustOps + pinOps))
        try await eventually("full-record write succeeds and drains pending", seconds: 30) {
            await settingsPending(ana1) == false
        }
        let blob = try #require(await server.settings["ana"]?.blob)
        #expect(blob.count <= AccountData.settingsMaxBlobBytes)
        let json = try #require(try await settingsRecordData(ana1, account: "ana"))
        #expect(AccountData.settingsCanSeal(jsonBytes: json.count))

        let pins1 = await galleryPins(ana1)
        let synced = pins1.filter { $0.value == 0 }
        let localOnly = pins1.filter { $0.value == 1 }
        #expect(pins1.count == pinPairs.count, "all 153 pins retained locally or synced")
        #expect(!synced.isEmpty, "pins fitting the remaining record capacity synced")
        #expect(!localOnly.isEmpty, "pins past the remaining record capacity stayed local-only")
        try await eventually("ana2 mirrored the synced subset", seconds: 30) {
            await galleryPins(ana2) == synced
        }
        // Unrelated settings still sync cleanly after the full-record write.
        try await ana1.engine.setReadReceipts(false)
        try await eventually("read receipts synced to ana2") { await ana2.engine.readReceipts() == false }
        #expect(await settingsPending(ana1) == false)
        await stop(ana1, ana2, ben)
    }

    /// When other settings grow after gallery pins were already synced and sealing would exceed
    /// the record limit, the write path moves the newest synced gallery pins to `local_only` until
    /// the record seals instead of skipping the write (review round 2, 3.3).
    @Test func growingOtherSettingsMovesNewestSyncedPinsLocalInsteadOfSkipping() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("hello", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["hello"] }
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 has the chat") { await ana2.probe.conversations.contains { $0.id == chat } }

        // First sync 153 link pins across 153 chats cleanly while the record has room.
        let baseMs = await ana1.engine.nowMs
        let pinPairs: [(chat: String, key: String, at: UInt64)] = (0..<153).map { i in
            (ID16.random().uuidString, MessagesEngine.galleryKey(message: .random(), link: "https://example.com/\(i)"), baseMs + UInt64(i))
        }
        #expect(await ana1.engine.noteSettings(pinPairs.map { .galleryPin($0.chat, $0.key, true, at: $0.at) }))
        try await eventually("all 153 pins synced", seconds: 30) {
            let pending = await settingsPending(ana1)
            let pins2 = await galleryPins(ana2)
            return !pending && pins2.count == pinPairs.count
        }

        // Now grow unrelated settings past the 64 KiB limit: newest synced pins move local-only.
        let markChats = (0..<150).map { _ in ID16.random().uuidString }
        let markOps: [MessagesEngine.SettingsOp] = (0..<FixedChoices.messagesHiddenSyncedMarks).map { i in
            .hideMessage(markChats[i % markChats.count], ID16.random().uuidString, true)
        }
        let trustOps: [MessagesEngine.SettingsOp] = (0..<300).map { _ in
            .trust(ID16.random().uuidString, key: String(repeating: "k", count: 22), verified: true)
        }
        #expect(await ana1.engine.noteSettings(markOps + trustOps + [.readReceipts(false)]))
        try await eventually("write succeeds by evicting newest synced pins", seconds: 30) {
            await settingsPending(ana1) == false
        }

        let pins1 = await galleryPins(ana1)
        let synced = pins1.filter { $0.value == 0 }
        let localOnly = pins1.filter { $0.value == 1 }
        #expect(pins1.count == pinPairs.count, "no pins lost when moved to local-only")
        #expect(!synced.isEmpty && !localOnly.isEmpty)
        let indexByKey = Dictionary(uniqueKeysWithValues: pinPairs.enumerated().map { ($0.element.key, $0.offset) })
        let maxSynced = try #require(synced.keys.compactMap { indexByKey[$0] }.max())
        let minLocal = try #require(localOnly.keys.compactMap { indexByKey[$0] }.min())
        #expect(maxSynced < minLocal, "newest synced pins moved to local-only first")

        let json = try #require(try await settingsRecordData(ana1, account: "ana"))
        #expect(AccountData.settingsCanSeal(jsonBytes: json.count))
        let record = MessagesEngine.settingsJSON(json)
        let times = MessagesEngine.galleryPinTimes(in: record)
        #expect(Set(times.keys) == Set(synced.keys), "evicted pins also leave gallery_pin_at")

        try await eventually("ana2 synced the unrelated setting and remaining pins", seconds: 30) {
            let receipts = await ana2.engine.readReceipts()
            let pins2 = await galleryPins(ana2)
            return receipts == false && pins2 == synced
        }
        await stop(ana1, ana2, ben)
    }

    /// Evicted synced gallery pins are stored `local_only` (with their `pinned_at`) before the
    /// PUT leaves, so a PUT accepted by the server whose response is lost never loses those pins
    /// when a later sync adopts the smaller record (review round 3, 3.1).
    @Test func evictedPinsAreKeptHereBeforeTheWriteLeaves() async throws {
        let ana1 = try await signUp("ana")
        // First sync 153 link pins across 153 chats with distinct timestamps while the record has room.
        let baseMs = await ana1.engine.nowMs
        let pinPairs: [(chat: String, key: String, at: UInt64)] = (0..<153).map { i in
            (ID16.random().uuidString, MessagesEngine.galleryKey(message: .random(), link: "https://example.com/\(i)"), baseMs + UInt64(i))
        }
        let expectedTimes = Dictionary(uniqueKeysWithValues: pinPairs.map { ($0.key, $0.at) })
        #expect(await ana1.engine.noteSettings(pinPairs.map { .galleryPin($0.chat, $0.key, true, at: $0.at) }))
        try await eventually("all 153 pins synced", seconds: 30) {
            let pending = await settingsPending(ana1)
            let pins = await galleryPins(ana1)
            return !pending && pins.count == pinPairs.count && pins.values.allSatisfy { $0 == 0 }
        }
        // Close loops so no unrelated connect/stream sync consumes the lost answer.
        try await ana1.engine.closeForTest()

        let revisionBefore = try #require(await server.settings["ana"]?.revision)
        await server.loseAnswer("PUT /v1/account/settings", times: 1)

        // Grow unrelated settings past the 64 KiB limit so the write evicts the newest synced pins.
        let markChats = (0..<150).map { _ in ID16.random().uuidString }
        let markOps: [MessagesEngine.SettingsOp] = (0..<FixedChoices.messagesHiddenSyncedMarks).map { i in
            .hideMessage(markChats[i % markChats.count], ID16.random().uuidString, true)
        }
        let trustOps: [MessagesEngine.SettingsOp] = (0..<300).map { _ in
            .trust(ID16.random().uuidString, key: String(repeating: "k", count: 22), verified: true)
        }
        #expect(await ana1.engine.noteSettings(markOps + trustOps + [.readReceipts(false)]))
        try await eventually("evicting PUT landed on server and its answer was lost", seconds: 30) {
            let rev = await server.settings["ana"]?.revision ?? 0
            let left = await server.lostAnswers["PUT /v1/account/settings"] ?? 0
            let syncing = await ana1.engine.settingsSyncing
            return rev == revisionBefore + 1 && left == 0 && !syncing
        }

        // The server accepted the smaller record, while the client lost the response and still
        // holds the pending operations.
        let serverPinsAfterLostPUT = try await recordGalleryPins(ana1, account: "ana")
        let serverPinKeys = Set(serverPinsAfterLostPUT.values.joined())
        let evictedKeys = Set(pinPairs.map(\.key)).subtracting(serverPinKeys)
        #expect(!serverPinKeys.isEmpty && !evictedKeys.isEmpty, "write evicted some synced pins from the server record")
        #expect(await settingsPending(ana1) == true, "pending ops remain queued after lost PUT response")

        // The evicted pins were already persisted `local_only` with their times before the PUT left.
        let beforeAdopt = await galleryPinRows(ana1)
        for key in evictedKeys {
            #expect(beforeAdopt[key]?.localOnly == 1, "evicted pin must be local_only before PUT leaves")
            #expect(beforeAdopt[key]?.pinnedAt == expectedTimes[key])
        }

        // Next sync adopts the smaller record (writing idempotent pending ops on top, then a read
        // pass too): every evicted pin stays on this phone as `local_only` with its `pinned_at`.
        await ana1.engine.syncSettings()
        #expect(await settingsPending(ana1) == false)
        await ana1.engine.syncSettings()

        let afterAdopt = await galleryPinRows(ana1)
        #expect(afterAdopt.count == pinPairs.count, "no evicted pin lost after adopting the smaller record")
        for key in serverPinKeys {
            #expect(afterAdopt[key]?.localOnly == 0)
            #expect(afterAdopt[key]?.pinnedAt == expectedTimes[key])
        }
        for key in evictedKeys {
            #expect(afterAdopt[key]?.localOnly == 1, "evicted pin survived adopt as local_only")
            #expect(afterAdopt[key]?.pinnedAt == expectedTimes[key], "evicted pin kept its pinned_at")
        }
        await stop(ana1)
    }

    /// Sign-out leftovers never evict previously synced gallery pins from the server record
    /// (there is no local database left to keep displaced pins): unrelated leftovers that cannot
    /// seal with the record's synced pins skip the write, and leftovers that include pin adds
    /// drop only those pin adds so unrelated settings still land without removing any pin that
    /// was in the record as read (review round 3, 3.2).
    @Test func aLeftoverWriteAtSignOutNeverDropsSyncedPins() async throws {
        let server = self.server
        let ana1 = try await signUp("ana")
        let ana2 = try await phone(of: ana1, name: "ana")

        // Fill the settings record right near the 64 KiB limit with synced long-key gallery pins
        // (~104 pins, leaving less than one pin's worth of room).
        let baseMs = await ana1.engine.nowMs
        let suffix = String(repeating: "a", count: 240)
        let pairs: [(chat: String, key: String, at: UInt64)] = (0..<FixedChoices.messagesGalleryPinsSynced).map { i in
            (ID16.random().uuidString, "\(ID16.random().uuidString)/l\(suffix)", baseMs + UInt64(i))
        }
        #expect(await ana1.engine.noteSettings(pairs.map { .galleryPin($0.chat, $0.key, true, at: $0.at) }))
        try await eventually("record filled near limit and synced to ana2", seconds: 30) {
            let pending1 = await settingsPending(ana1)
            let pins1 = await galleryPins(ana1)
            let pins2 = await galleryPins(ana2)
            let synced1 = pins1.filter { $0.value == 0 }
            return !pending1 && !synced1.isEmpty && pins2 == synced1
        }

        let syncedBefore = try await recordGalleryPins(ana1, account: "ana")
        let syncedKeysBefore = Set(syncedBefore.values.joined())
        #expect(syncedKeysBefore.count >= 100, "record filled near limit with synced pins")

        let ana2Device = try #require(await ana2.engine.own?.device)
        try await ana1.engine.closeForTest()
        try await ana2.engine.closeForTest()

        // Part 1: ana2 goes offline, queues unrelated settings whose write would exceed 64 KiB
        // with the synced pins, and signs out.
        let failOffline: @Sendable (Int) async -> Void = { times in
            await server.fail("/v1/account/settings", times: times)
            await server.fail("/v1/accounts", times: times)
            await server.fail("/v1/history", times: times)
            await server.fail("/v1/devices", times: times)
            await server.fail("/v1/auth", times: times)
        }
        await failOffline(1000)

        let largeTrustOps: [MessagesEngine.SettingsOp] = (0..<12).map { _ in
            .trust(ID16.random().uuidString, key: String(repeating: "k", count: 22), verified: true)
        }
        let failedBefore2 = await server.count("GET /v1/account/settings")
        #expect(await ana2.engine.noteSettings(largeTrustOps + [.readReceipts(false)]))
        try await eventually("ana2's offline settings sync ended") {
            let tried = await server.count("GET /v1/account/settings") > failedBefore2
            let syncing = await ana2.engine.settingsSyncing
            return tried && !syncing
        }

        try await ana2.engine.signOut()
        await ana2.engine.leavingTask?.value
        try await eventually("ana2 signed out") { await ana2.probe.account == .signedOut }
        #expect(await ana2.engine.store == nil)
        let pendingIDs2 = try await ana2.engine.readPendingSignOutIDs()
        #expect(pendingIDs2.count == 1)
        let pendingID2 = try #require(pendingIDs2.first)
        let savedLeft2 = try await ana2.engine.readLeftovers(pendingID2)
        #expect(savedLeft2?.settings.isEmpty == false, "leftover settings were saved for sign-out flush")

        // Back online: flush ana2's leftovers. The server record must still hold every synced pin.
        await failOffline(0)
        let readsBefore1 = await server.count("GET /v1/account/settings")
        await ana2.engine.retryPendingSignOut()
        #expect(try await ana2.engine.readPendingSignOutIDs().isEmpty)
        #expect(await server.signedOut.contains(ana2Device))
        #expect(await server.count("GET /v1/account/settings") > readsBefore1, "leftover flush read settings")

        let syncedAfter1 = try await recordGalleryPins(ana1, account: "ana")
        #expect(syncedAfter1 == syncedBefore, "leftover write at sign-out must never drop previously synced pins")

        // Part 2: free one pin slot (~911 bytes free), enroll ana3, and queue a leftover pin add
        // (older than every synced pin) alongside unrelated settings that fit only without the pin
        // add. Flushing leftovers drops only the pin add, writes the unrelated settings, and keeps
        // every previously synced pin intact.
        let (freedChat, freedItems) = try #require(syncedBefore.first)
        let freedKey = try #require(freedItems.first)
        #expect(await ana1.engine.noteSettings([.galleryPin(freedChat, freedKey, false)]))
        try await eventually("one pin slot freed on server", seconds: 30) {
            let pending = await settingsPending(ana1)
            let syncing = await ana1.engine.settingsSyncing
            return !pending && !syncing
        }
        let jsonBefore2 = try #require(try await settingsRecordData(ana1, account: "ana"))
        let recordBefore2 = MessagesEngine.settingsJSON(jsonBefore2)
        let pinsBefore2 = ((recordBefore2["gallery_pins"] as? [String: Any]) ?? [:]).compactMapValues { $0 as? [String] }
        let timesBefore2 = MessagesEngine.galleryPinTimes(in: recordBefore2)
        let expectedCount2 = Set(pinsBefore2.values.joined()).count
        #expect(expectedCount2 == syncedKeysBefore.count - 1)

        let ana3 = try await phone(of: ana1, name: "ana")
        try await eventually("ana3 synced the remaining pins", seconds: 30) {
            await galleryPins(ana3).count == expectedCount2
        }
        let ana3Device = try #require(await ana3.engine.own?.device)
        try await ana3.engine.closeForTest()

        await failOffline(1000)
        let leftoverPinChat = ID16.random().uuidString
        let leftoverPinKey = "\(ID16.random().uuidString)/l\(suffix)"
        let smallTrustOps: [MessagesEngine.SettingsOp] = (0..<5).map { _ in
            .trust(ID16.random().uuidString, key: String(repeating: "k", count: 22), verified: true)
        }
        let failedBefore3 = await server.count("GET /v1/account/settings")
        #expect(await ana3.engine.noteSettings(
            [.galleryPin(leftoverPinChat, leftoverPinKey, true, at: baseMs - 1)] + smallTrustOps + [.readReceipts(false)]
        ))
        try await eventually("ana3's offline settings sync ended") {
            let tried = await server.count("GET /v1/account/settings") > failedBefore3
            let syncing = await ana3.engine.settingsSyncing
            return tried && !syncing
        }

        try await ana3.engine.signOut()
        await ana3.engine.leavingTask?.value
        try await eventually("ana3 signed out") { await ana3.probe.account == .signedOut }
        #expect(await ana3.engine.store == nil)

        await failOffline(0)
        let readsBefore2 = await server.count("GET /v1/account/settings")
        await ana3.engine.retryPendingSignOut()
        #expect(try await ana3.engine.readPendingSignOutIDs().isEmpty)
        #expect(await server.signedOut.contains(ana3Device))
        #expect(await server.count("GET /v1/account/settings") > readsBefore2, "second leftover flush read settings")

        let jsonAfter2 = try #require(try await settingsRecordData(ana1, account: "ana"))
        let recordAfter2 = MessagesEngine.settingsJSON(jsonAfter2)
        let pinsAfter2 = ((recordAfter2["gallery_pins"] as? [String: Any]) ?? [:]).compactMapValues { $0 as? [String] }
        let timesAfter2 = MessagesEngine.galleryPinTimes(in: recordAfter2)
        #expect(pinsAfter2 == pinsBefore2, "every previously synced pin stays and the leftover pin add was dropped to fit")
        #expect(timesAfter2 == timesBefore2, "synced pin timestamps remain intact and dropped leftover pin left no time entry")
        #expect(recordAfter2["read_receipts"] as? Bool == false, "unrelated leftover settings wrote after dropping the pin add")
        await stop(ana1, ana2, ana3)
    }

    /// An attachment pin is refused when the message has no matching media or file attachment at
    /// that position (plain text, card message, out-of-range position, malformed suffix; review
    /// round 1, 3.7).
    @Test func anAttachmentPinOfAMissingAttachmentIsRefused() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        let plain = await ana1.send("just words", in: chat)
        let cardID = Identifiers.makeClientID(nowMs: await ana1.engine.nowMs).uuidString
        #expect(await ana1.engine.send(
            OutgoingMessage(text: "", card: MessageCard(url: URL(string: "https://example.com/post")!, title: "Post")),
            id: cardID, sentAt: Date(), conversationID: chat
        ))
        let fileMsg = try await sendFile("note.txt", from: ana1, in: chat)
        let fileID = try #require(ID16(uuidString: fileMsg))

        let plainKey = try galleryKey(plain)
        let cardKey = try galleryKey(cardID)
        #expect(await ana1.engine.setGalleryPinned(true, key: plainKey, conversationID: chat) == false)
        #expect(await ana1.engine.setGalleryPinned(true, key: cardKey, conversationID: chat) == false)
        #expect(await ana1.engine.setGalleryPinned(true, key: MessagesEngine.galleryKey(message: fileID, attachment: 1), conversationID: chat) == false)
        #expect(await ana1.engine.setGalleryPinned(true, key: fileID.uuidString + "/a00", conversationID: chat) == false)
        #expect(await ana1.engine.setGalleryPinned(true, key: fileID.uuidString + "/x0", conversationID: chat) == false)
        #expect(await galleryPins(ana1).isEmpty)
        #expect(await settingsPending(ana1) == false)

        // The real attachment at position 0 is accepted.
        let validKey = try galleryKey(fileMsg)
        #expect(await ana1.engine.setGalleryPinned(true, key: validKey, conversationID: chat) == true)
        try await eventually("valid pin settled") {
            let pending = await settingsPending(ana1)
            let pins = await galleryPins(ana1)
            return !pending && pins == [validKey: 0]
        }
        await stop(ana1, ben)
    }

    /// After reaching the cap, a newer synced pin made after freeing a slot sorts ahead of an
    /// older local-only pin in the gallery's pinned order across sync rounds (review round 1, 3.8).
    @Test func aNewerSyncedPinSortsAheadOfAnOlderLocalOnlyPin() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        let older = try await sendFile("older.txt", from: ana1, in: chat)
        let newer = try await sendFile("newer.txt", from: ana1, in: chat)
        try await eventually("ben has both files", seconds: 30) {
            await ben.engine.galleryPage(.files, conversationID: chat, after: nil, includeHidden: true).items.count == 2
        }

        // Fill the synced cap.
        let full = (0..<FixedChoices.messagesGalleryPinsSynced).map {
            MessagesEngine.galleryKey(message: .random(), attachment: Int64($0 % 3))
        }
        #expect(await ana1.engine.noteSettings(full.map { MessagesEngine.SettingsOp.galleryPin(chat, $0, true) }))
        try await eventually("cap synced") {
            let pending = await settingsPending(ana1)
            let pins = await galleryPins(ana1)
            return !pending && pins.count == full.count
        }

        // Pin `older` at cap: becomes local-only.
        let kOlder = try galleryKey(older), kNewer = try galleryKey(newer)
        #expect(await ana1.engine.setGalleryPinned(true, key: kOlder, conversationID: chat))
        try await eventually("older settled local-only") {
            let pending = await settingsPending(ana1)
            let pins = await galleryPins(ana1)
            return !pending && pins[kOlder] == 1
        }

        // Free one slot and pin `newer`: becomes synced.
        #expect(await ana1.engine.setGalleryPinned(false, key: full[0], conversationID: chat))
        try await eventually("slot freed") {
            let pending = await settingsPending(ana1)
            let pins = await galleryPins(ana1)
            return !pending && pins[full[0]] == nil
        }
        #expect(await ana1.engine.setGalleryPinned(true, key: kNewer, conversationID: chat))
        try await eventually("newer settled synced") {
            let pending = await settingsPending(ana1)
            let pins = await galleryPins(ana1)
            return !pending && pins[kNewer] == 0
        }
        #expect(await galleryPins(ana1)[kOlder] == 1)

        // Gallery's pinned order is newest first (`ORDER BY pinned_at DESC, pinned_order DESC`): newer ahead of older.
        let pinned = await ana1.engine.galleryPinned(.files, conversationID: chat, includeHidden: true).map(\.key)
        #expect(pinned == [kNewer, kOlder], "newer synced pin sorts ahead of older local-only pin")
        // Order survives another sync round cleanly.
        await ana1.engine.syncSettings()
        let pinnedAfter = await ana1.engine.galleryPinned(.files, conversationID: chat, includeHidden: true).map(\.key)
        #expect(pinnedAfter == [kNewer, kOlder])
        await stop(ana1, ben)
    }

    /// Cross-device chronology (review round 2, 3.4): phone A at the cap pins X (local-only);
    /// phone B frees a slot and pins Y (synced, newer than X); after A syncs, A's pinned order
    /// shows Y before X.
    @Test func aNewerRemoteSyncedPinSortsAheadOfAnOlderLocalOnlyPin() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        let x = try await sendFile("x.txt", from: ana1, in: chat)
        let y = try await sendFile("y.txt", from: ana1, in: chat)
        try await eventually("ben has both files", seconds: 30) {
            await ben.engine.galleryPage(.files, conversationID: chat, after: nil, includeHidden: true).items.count == 2
        }
        let clockB = TestClock()
        let ana2 = try await phone(of: ana1, name: "ana", now: { clockB.now })
        try await eventually("ana2 has both files", seconds: 30) {
            await ana2.engine.galleryPage(.files, conversationID: chat, after: nil, includeHidden: true).items.count == 2
        }

        // Fill the synced cap across both phones.
        let fillBase = await ana1.engine.nowMs - 10_000
        let full = (0..<FixedChoices.messagesGalleryPinsSynced).map {
            MessagesEngine.galleryKey(message: .random(), attachment: Int64($0 % 3))
        }
        #expect(await ana1.engine.noteSettings(full.enumerated().map {
            MessagesEngine.SettingsOp.galleryPin(chat, $0.element, true, at: fillBase + UInt64($0.offset))
        }))
        try await eventually("both phones at the cap", seconds: 30) {
            let pending1 = await settingsPending(ana1)
            let pins1 = await galleryPins(ana1)
            let pins2 = await galleryPins(ana2)
            return !pending1 && pins1.count == full.count && pins2.count == full.count
        }
        let kx = try galleryKey(x), ky = try galleryKey(y)

        // Phone A at the cap pins X: stays local-only on A.
        #expect(await ana1.engine.setGalleryPinned(true, key: kx, conversationID: chat))
        try await eventually("A settled X as local-only") {
            let pending = await settingsPending(ana1)
            let pins = await galleryPins(ana1)
            return !pending && pins[kx] == 1
        }
        #expect(await galleryPins(ana2)[kx] == nil)

        // Advance B's clock so B's pin Y is strictly newer in milliseconds than A's pin X.
        clockB.advance(1)

        // Phone B unpins one slot and pins Y (synced, newer than X).
        #expect(await ana2.engine.setGalleryPinned(false, key: full[0], conversationID: chat))
        try await eventually("B freed a slot") {
            let pending = await settingsPending(ana2)
            let pins = await galleryPins(ana2)
            return !pending && pins[full[0]] == nil
        }
        #expect(await ana2.engine.setGalleryPinned(true, key: ky, conversationID: chat))
        try await eventually("B settled Y as synced") {
            let pending = await settingsPending(ana2)
            let pins = await galleryPins(ana2)
            return !pending && pins[ky] == 0
        }

        // After A syncs, A holds synced Y and local-only X, with Y ahead of X.
        try await eventually("A synced Y and unpin from B") {
            let pins = await galleryPins(ana1)
            return pins[ky] == 0 && pins[full[0]] == nil && pins[kx] == 1
        }
        let json = try #require(try await settingsRecordData(ana1, account: "ana"))
        let times = MessagesEngine.galleryPinTimes(in: MessagesEngine.settingsJSON(json))
        #expect(times[ky] != nil && times[full[0]] == nil)

        let pinnedA = await ana1.engine.galleryPinned(.files, conversationID: chat, includeHidden: true).map(\.key)
        #expect(pinnedA == [ky, kx], "newer remote synced pin Y sorts ahead of older local-only pin X")
        await ana1.engine.syncSettings()
        let pinnedAfter = await ana1.engine.galleryPinned(.files, conversationID: chat, includeHidden: true).map(\.key)
        #expect(pinnedAfter == [ky, kx])
        let pinnedB = await ana2.engine.galleryPinned(.files, conversationID: chat, includeHidden: true).map(\.key)
        #expect(pinnedB == [ky])
        await stop(ana1, ana2, ben)
    }

    private actor GalleryPinHookGate {
        private var entered: CheckedContinuation<Void, Never>?
        private var hasEntered = false
        private var release: CheckedContinuation<Void, Never>?
        private var released = false

        func arrive() async {
            hasEntered = true
            entered?.resume()
            entered = nil
            guard !released else { return }
            await withCheckedContinuation { release = $0 }
        }

        func waitUntilEntered() async {
            guard !hasEntered else { return }
            await withCheckedContinuation { entered = $0 }
        }

        func open() {
            released = true
            release?.resume()
            release = nil
        }
    }

    /// Account A pins an item, starts unpinning it, and pauses right after its local-only lookup;
    /// while paused, A signs out and account B signs in on the same engine. When A's unpin
    /// resumes, the session fence rejects it (`false`) and leaves B's pending settings and
    /// settings record free of any gallery pin op or key for A's chat.
    @Test func galleryUnpinPausedAcrossAccountSwitchDoesNotLeakIntoNextAccount() async throws {
        let phone = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(phone, with: "ben")
        let fileMsg = try await sendFile("pinned.txt", from: phone, in: chat)
        let key = try galleryKey(fileMsg)
        #expect(await phone.engine.setGalleryPinned(true, key: key, conversationID: chat))
        try await eventually("ana pinned it") {
            let pending = await settingsPending(phone)
            let pins = await galleryPins(phone)
            return !pending && pins == [key: 0]
        }

        let gate = GalleryPinHookGate()
        await phone.engine.setGalleryPinAfterLookupForTest { await gate.arrive() }
        let unpin = Task { await phone.engine.setGalleryPinned(false, key: key, conversationID: chat) }
        await gate.waitUntilEntered()
        await phone.engine.setGalleryPinAfterLookupForTest(nil)

        try await phone.engine.signOut()
        await phone.engine.leavingTask?.value
        try await eventually("ana signed out") { await phone.probe.account == .signedOut }
        await phone.engine.setActive(false)
        try await phone.signUp(name: "zoe", handle: "zoe")
        try await online(phone)
        try await eventually("zoe settings settled") {
            let syncing = await phone.engine.settingsSyncing
            let pending = await settingsPending(phone)
            return !syncing && !pending
        }

        await server.hold("/v1/account/settings")
        await gate.open()
        let unpinned = await unpin.value
        let pendingForB = await phone.engine.pendingSettings()
        await server.release("/v1/account/settings")

        #expect(unpinned == false)
        #expect(!pendingForB.contains { op in
            if case .galleryPin = op { return true } else { return false }
        }, "B's pending settings must not hold a gallery pin op from A: \(pendingForB)")

        try await eventually("zoe settings idle") { await phone.engine.settingsSyncing == false }
        await phone.engine.syncSettings()
        let pendingAfter = await phone.engine.pendingSettings()
        #expect(!pendingAfter.contains { op in
            if case .galleryPin = op { return true } else { return false }
        }, "B's pending settings must stay free of gallery pin ops: \(pendingAfter)")

        let recordPinsB = try await recordGalleryPins(phone, account: "zoe")
        #expect(recordPinsB[chat] == nil, "B's settings record must not contain A's chat")
        #expect(!recordPinsB.values.joined().contains(key), "B's settings record must not contain A's key")
        if let json = try await settingsRecordData(phone, account: "zoe") {
            let recordB = MessagesEngine.settingsJSON(json)
            #expect(MessagesEngine.galleryPinTimes(in: recordB)[key] == nil)
        }
        #expect(await galleryPins(phone).isEmpty)
        await stop(phone, ben)
    }

    /// Account A's pin pauses just before it takes its time; meanwhile A signs out and B signs in
    /// on the same engine. When A's pin resumes it is refused, and B's pin clock has not moved
    /// (the clock is the account session's, not the engine's).
    @Test func galleryPinPausedAcrossAccountSwitchLeavesTheNextAccountsClock() async throws {
        let phone = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(phone, with: "ben")
        let fileMsg = try await sendFile("pinned.txt", from: phone, in: chat)
        let key = try galleryKey(fileMsg)

        let gate = GalleryPinHookGate()
        await phone.engine.setGalleryPinBeforeClockForTest { await gate.arrive() }
        let pin = Task { await phone.engine.setGalleryPinned(true, key: key, conversationID: chat) }
        await gate.waitUntilEntered()
        await phone.engine.setGalleryPinBeforeClockForTest(nil)

        try await phone.engine.signOut()
        await phone.engine.leavingTask?.value
        try await eventually("ana signed out") { await phone.probe.account == .signedOut }
        await phone.engine.setActive(false)
        try await phone.signUp(name: "zoe", handle: "zoe")
        try await online(phone)
        let clockBefore = await phone.engine.lastGalleryPinMs

        await gate.open()
        let pinned = await pin.value

        #expect(pinned == false)
        #expect(await phone.engine.lastGalleryPinMs == clockBefore, "A's pin must not move B's pin clock")
        #expect(await galleryPins(phone).isEmpty)
        await stop(phone, ben)
    }

    @Test func aDeleteThatArrivesBeforeTheRecordHidesTheChat() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("hello", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["hello"] }
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 has it") { await ana2.texts(in: chat) == ["hello"] }

        await server.hold("/v1/account/settings")
        try await ana2.engine.deleteConversation(conversationID: chat)
        try await eventually("cleared on ana1") { await ana1.texts(in: chat).isEmpty }
        try await eventually("gone from ana1's list") { await ana1.probe.conversations.contains { $0.id == chat } == false }
        await server.release("/v1/account/settings")
        try await eventually("the record went up") {
            let store = await ana2.engine.store
            return ((try? await store?.read { db in try db.engineValue("settings.pending") }) ?? nil) == nil
        }
        try await eventually("ana1 read it") {
            let store = await ana1.engine.store
            let record = (try? await store?.read { db in try db.engineValue("settings.record") }) ?? nil
            return record.map { String(decoding: $0, as: UTF8.self).contains("\"cleared\":{\"\(chat)\"") } ?? false
        }
        #expect(await ana1.probe.conversations.contains { $0.id == chat } == false)
        await stop(ana1, ana2, ben)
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

        // Ana read the chat on her first phone: the account's read position covers it.
        await ana1.engine.markRead(conversationID: chat)
        let chatID = try #require(ID16(uuidString: chat))
        try await eventually("the read position is on the server") { await server.accountRead("ana", chatID) > 0 }

        let ana2 = try await phone(of: ana1, name: "ana")
        do {
            try await eventually("ana2 backfilled", seconds: 20) { await same(ana2, ana1, chat) }
        } catch {
            Issue.record("ana1: \(await transcript(ana1, chat))\nana2: \(await transcript(ana2, chat))")
            throw error
        }
        #expect(await ana2.texts(in: chat) == settled)
        // Backfilled history the account read is read here too: no badge for old messages.
        try await eventually("no badge") { await ana2.probe.conversations.first { $0.id == chat }?.unreadCount == 0 }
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
        // The log goes first: a flush already running takes the seeds as soon as they are
        // written, and a snapshot it sent before the drop would be dropped with the rest.
        await server.dropHistory("ana")
        let store = try #require(await ana1.engine.store)
        _ = try await store.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO history_seed (message_id) SELECT id FROM message WHERE seq IS NOT NULL")
        }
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

    // MARK: History completeness (review round 2, package 3)

    /// N8: a friend deleted her account and the server removed her keys. Her records in the log
    /// can never be checked: a new phone skips them and reads on, instead of stopping there.
    @Test func aDeletedAccountsRecordsNeverStopTheLog() async throws {
        let ana1 = try await signUp("ana")
        let cy = try await signUp("cy")
        let ben = try await signUp("ben")
        let cyChat = try await dm(ana1, with: "cy")
        _ = await ana1.send("to cy", in: cyChat)
        try await eventually("cy has it") { await cy.texts(in: cyChat).count == 1 }
        _ = await cy.send("from cy", in: cyChat)
        try await eventually("ana1 has cy's") { await ana1.texts(in: cyChat).count == 2 }
        try await cy.engine.deleteAccount()
        await stop(cy)
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("after cy left", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat).count == 1 }
        _ = await ben.send("still here", in: chat)
        try await eventually("ana1 has ben's") { await ana1.texts(in: chat).count == 2 }
        try await eventually("uploaded") { await unsent(ana1) == 0 }

        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 read past cy's records", seconds: 20) { await same(ana2, ana1, chat) }
        #expect(await ana2.texts(in: cyChat).contains("to cy"))
        await stop(ana1, ana2, ben)
    }

    /// N7: a friend added a phone while this one was away past the queue's 30 days. Its records
    /// are from a device this phone never heard of: it fetches the friend's list and applies
    /// them. A record from the log never moves the queue's own `ingest_seq`.
    @Test func recordsFromADeviceLearnedLaterArrive() async throws {
        let ana1 = try await signUp("ana")
        let ben1 = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("hello", in: chat)
        try await eventually("ben1 has it") { await ben1.texts(in: chat).count == 1 }
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 has it") { await ana2.texts(in: chat).count == 1 }
        let away = try #require(await ana2.engine.own?.device)
        await ana2.engine.setActive(false)

        let ben2 = try await phone(of: ben1, name: "ben")
        try await eventually("ben2 knows the chat") { await ben2.probe.conversations.contains { $0.id == chat } }
        _ = await ben2.send("from ben's second phone", in: chat)
        try await eventually("ana1 has it") { await ana1.texts(in: chat).count == 2 }
        try await eventually("uploaded") { await unsent(ana1) == 0 }
        await server.expireQueue(of: away)
        try await online(ana2)
        try await eventually("ana2 has ben2's message", seconds: 20) { await same(ana2, ana1, chat) }
        #expect(await parked(ana2) == 0)
        let store = try #require(await ana2.engine.store)
        let seqs = try await store.read { db in
            try Row.fetchOne(db, sql: "SELECT ingest_seq, last_seq FROM conversation WHERE server_id = ?", arguments: [chat])
                .map { (ingest: $0["ingest_seq"] as Int64, last: $0["last_seq"] as Int64) }
        }
        #expect((seqs?.ingest ?? 0) < (seqs?.last ?? 0), "\(String(describing: seqs))")
        await stop(ana1, ana2, ben1, ben2)
    }

    /// Storage S13.3: an effect parked for a message that never comes is dropped 61 days after it
    /// was parked (a receipt from the log whose message was unsent, say).
    @Test func parkedEffectsExpire() async throws {
        let ana = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana, with: "ben")
        _ = await ana.send("hello", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat).count == 1 }
        let store = try #require(await ana.engine.store)
        let now = Int64(await ana.engine.nowMs)
        let old = now - Int64(62 * 86_400_000)
        _ = try await store.write { db in
            let c = try #require(try db.int("SELECT id FROM conversation WHERE server_id = ?", [chat]))
            let me = try #require(try db.int("SELECT self_contact_id FROM account WHERE id = 1"))
            for (parked, sent) in [(old, now), (now, old)] {
                try db.execute(
                    sql: """
                        INSERT INTO pending_effect (conversation_id, target_author_id, target_client_id, seq, sent_at, effect, parked_at)
                        VALUES (?, ?, ?, 1, ?, x'00', ?)
                        """,
                    arguments: [c, me, ID16.random().bytes, sent, parked]
                )
            }
        }
        await ana.engine.readHistory()
        let left = try await store.read { db in try Int64.fetchAll(db, sql: "SELECT parked_at FROM pending_effect") }
        // The one parked long ago goes; the one parked now stays, however old its message.
        #expect(left == [now])

        // An unsent message's place is its own record kind, under an id the unsend never forgot.
        let keys = try #require(await ana.engine.accountDataKeys())
        let chatID = try #require(ID16(uuidString: chat))
        let author = ID16.random(), client = ID16.random()
        let place = HistoryRecord.unsent(.init(conversation: chatID, seq: 7, at: 9, author: author, client: client))
        let sealed = try keys.sealRecord(place)
        #expect(sealed.id != keys.snapshotRecordID(conversation: chatID, author: author, client: client))
        guard case .record(let opened) = keys.openRecord(id: sealed.id, blob: sealed.blob) else {
            Issue.record("the place did not open")
            return
        }
        #expect(opened == place)
        await stop(ana, ben)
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
        do {
            try await eventually("ana1 and ana2 have five") {
                let a = await ana1.texts(in: chat).count, b = await ana2.texts(in: chat).count
                return a == 5 && b == 5
            }
        } catch {
            // Timed out once in 12 full runs under load (2026-12-15), cause not found: say what
            // each phone had.
            Issue.record("ana1: \(await ana1.texts(in: chat)), ana2: \(await ana2.texts(in: chat)), ben: \(await ben.texts(in: chat))")
            throw error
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

    /// A receipt that reaches a new phone through its queue before the history log brought the
    /// message it names waits for that message, as one from the log does. The new phone ends on
    /// Delivered like the others, never on Sent for good (flaky b50: ana2's a1 in
    /// `convergesThroughOutagesKeyChangesDeletionAndRestore`). Ordered by the fake server, no sleeps.
    @Test func aQueueReceiptBeforeItsMessageFromTheLogWaitsForIt() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        try await eventually("ben knows the chat") { await ben.probe.conversations.contains { $0.id == chat } }
        // Ben is away: his Delivered goes only after Ana's new phone is in her list.
        await ben.engine.setActive(false)
        // Two messages, so one receipt names both and each parked copy must land on its own.
        _ = await ana1.send("a1: hi Ben", in: chat)
        _ = await ana1.send("a2: still there?", in: chat)
        try await eventually("a1 and a2 are in the log") {
            let left = await unsent(ana1), logged = await server.historyCount("ana")
            return left == 0 && logged >= 2
        }
        // The new phone cannot read the log yet, and a1 reaches it only from there.
        await server.hold("/v1/history/records", of: "ana")
        let ana2 = try await phone(of: ana1, name: "ana")
        let device1 = try #require(await ana1.engine.own?.device)
        let device2 = try #require(await ana2.engine.own?.device)
        let before = Set(await server.envelopeClients(to: device1, from: "ben"))
        // Ben's queue holds a1, then Ana's new list: one batch, so his receipt is sealed to ana2.
        try await online(ben)
        try await eventually("ana1 shows Delivered") {
            let a1 = await ana1.item("a1: hi Ben", in: chat)?.delivery, a2 = await ana1.item("a2: still there?", in: chat)?.delivery
            return a1 == .delivered && a2 == .delivered
        }
        // The precondition, for Ben's receipt itself (his profile goes to ana2 too): what Ben sent
        // ana1 since a1, the receipt among it, also went to ana2, and ana2 took all of it from
        // its queue while a1 was not there.
        let sinceA1 = Set(await server.envelopeClients(to: device1, from: "ben")).subtracting(before)
        #expect(!sinceA1.isEmpty)
        #expect(sinceA1.isSubset(of: Set(await server.envelopeClients(to: device2, from: "ben"))), "Ben's receipt was sealed to ana2")
        let benID = try #require(ID16(uuidString: await ben.accountID)).uuidString
        let store2 = try #require(await ana2.engine.store)
        try await eventually("ana2 took Ben's receipt") {
            let taken = (try? await store2.read { db in
                try Data.fetchAll(db, sql: "SELECT client_id FROM replay WHERE sender_account = ?", arguments: [benID])
            }) ?? []
            return sinceA1.isSubset(of: Set(taken.compactMap { ID16($0)?.uuidString }))
        }
        #expect(await ana2.texts(in: chat).isEmpty)
        // One receipt, parked once for each message it names.
        let store1 = try #require(await ana1.engine.store)
        let sent = try await store1.read { db in
            try Data.fetchAll(db, sql: "SELECT client_id FROM message WHERE body IN (?, ?)", arguments: ["a1: hi Ben", "a2: still there?"])
        }
        let parkedTargets = try await store2.read { db in try Data.fetchAll(db, sql: "SELECT target_client_id FROM pending_effect") }
        #expect(sent.count == 2 && parkedTargets.count == 2 && Set(parkedTargets) == Set(sent))

        // The log opens: a1 comes, and the log's copy of the receipt (ana1's upload) after it.
        await server.release("/v1/history/records")
        try await eventually("the receipt is in the log") { await unsent(ana1) == 0 }
        await ana2.engine.readHistory()
        #expect(await ana2.texts(in: chat) == ["a1: hi Ben", "a2: still there?"])
        #expect(await ana2.item("a1: hi Ben", in: chat)?.delivery == .delivered)
        #expect(await ana2.item("a2: still there?", in: chat)?.delivery == .delivered)
        #expect(try await store2.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM pending_effect") } == 0)
        await stop(ana1, ana2, ben)
    }

    /// The owner's rule under the hard cases (review round 2, package 3): one of Ana's phones is
    /// offline past the queue's 30 days while Ben changes his key and Ana adds a phone; a friend
    /// deletes her account and the server drops her keys; the server is restored to an earlier
    /// point; a new phone joins after all of it. Every phone of Ana ends with the same transcript,
    /// in the server's order, with the same edits, reactions, unsends, receipts and unread count.
    @Test func convergesThroughOutagesKeyChangesDeletionAndRestore() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let cy = try await signUp("cy")
        let anaID = await ana1.accountID
        // Cy: a chat Ana started, then Cy deletes her account and the server removes her keys
        // (the fake does at once what the server does 90 days later). Her records stay early in
        // Ana's log, where a new phone meets them first (review N8).
        let cyChat = try await dm(ana1, with: "cy")
        _ = await ana1.send("a1: hi Cy", in: cyChat)
        try await eventually("cy has it") { await cy.texts(in: cyChat).count == 1 }
        _ = await cy.send("c1: hi Ana, bye soon", in: cyChat)
        try await eventually("ana1 has cy's") { await ana1.texts(in: cyChat).count == 2 }
        try await eventually("cy's words are in the log") {
            let left = await unsent(ana1), logged = await server.historyCount("ana")
            return left == 0 && logged >= 2
        }
        try await cy.engine.deleteAccount()
        await stop(cy)

        let chat = try await dm(ana1, with: "ben")
        var ids = [String]()
        ids.append(await ana1.send("a1: hi Ben", in: chat))
        try await eventually("ben has a1") { await ben.texts(in: chat).count == 1 }
        ids.append(await ben.send("b1: hi Ana", in: chat))
        let ana2 = try await phone(of: ana1, name: "ana")
        ids.append(await ana2.send("a2: from my other phone", in: chat))
        try await eventually("ben has three") { await ben.texts(in: chat).count == 3 }
        try await eventually("ana2 has three") { await ana2.texts(in: chat).count == 3 }
        try await ana2.engine.react(emoji: "😀", messageID: ids[1], conversationID: chat)
        try await ana1.engine.edit(messageID: ids[2], conversationID: chat, text: "a2: edited on the first")
        try await eventually("ana2 settled before going") {
            await ana2.texts(in: chat).contains("a2: edited on the first")
        }
        // Ana has checked Ben's code, so his key change holds for her Accept on every phone (the
        // owner's policy, 2026-12-06: only verified friends hold); the hold is what parks records.
        let benAccount0 = try #require(ID16(uuidString: await ben.accountID))
        let benKey = try #require(try ben.secrets.accountKey(benAccount0)).publicKey
        let scan = try await ana1.engine.check(handle: "ben", k: SafetyNumber.codeFingerprint(accountKey: benKey), scanned: true)
        #expect(scan.verified)
        _ = try await ana1.engine.add(scan, n: nil)
        for d in [ana1, ana2] {
            try await eventually("Ben verified on every phone") { await d.engine.accountTrust(benAccount0)?.verified == true }
        }

        // ana2 goes away for longer than the queue keeps rows. Meanwhile Ben writes, then moves
        // to a new phone with a new key; Ana adds a third phone; everyone keeps writing.
        let ana2Device = try #require(await ana2.engine.own?.device)
        await ana2.engine.setActive(false)
        ids.append(await ben.send("b2: before my new phone", in: chat))
        try await eventually("ana1 has b2") { await ana1.texts(in: chat).contains("b2: before my new phone") }
        let ana3 = try await phone(of: ana1, name: "ana")
        ids.append(await ana3.send("a3: the third phone", in: chat))
        try await eventually("ben has a3") { await ben.texts(in: chat).contains("a3: the third phone") }
        await stop(ben)
        let benNew = try await Pair.replaceKey(of: "ben", on: server)
        let benID = await benNew.accountID
        let benAccount = try #require(ID16(uuidString: benID))
        // Both phones hold the change before either accepts: an Accept on one reaches the other
        // through the account's settings and accepts there too, which clears its candidate before
        // the wait could see it (flaky on loaded Macs, 2026-12-11).
        for (name, d) in [("ana1", ana1), ("ana3", ana3)] {
            try await eventually("\(name) sees Ben's new key") { await d.engine.pin(of: benAccount)?.candidate != nil }
        }
        for d in [ana1, ana3] { await d.engine.acceptKeyChange(accountID: benID, devicesOnly: false) }
        try await eventually("benNew can write") { await benNew.probe.conversations.contains { $0.id == chat } }
        ids.append(await benNew.send("b3: from my new phone", in: chat))
        try await eventually("ana1 has b3") { await ana1.texts(in: chat).contains("b3: from my new phone") }
        let oops = await ana1.send("a1: oops", in: chat)
        try await eventually("ana3 has oops") { await ana3.texts(in: chat).contains("a1: oops") }
        try await ana3.engine.unsend(messageID: oops, conversationID: chat)
        ids.append(await ana1.send("a1: welcome back Ben", in: chat))
        try await eventually("benNew has it") { await benNew.texts(in: chat).contains("a1: welcome back Ben") }
        // Ana reads the chat on her third phone: the account's read position moves.
        try await eventually("ana3 has everything so far") { await ana3.texts(in: chat).contains("a1: welcome back Ben") }
        await ana3.engine.markRead(conversationID: chat)
        let chatID = try #require(ID16(uuidString: chat))
        try await eventually("the read position is on the server") { await server.accountRead("ana", chatID) > 0 }
        ids.append(await benNew.send("b4: unread after your read", in: chat))
        try await eventually("the log has it all") {
            let a = await unsent(ana1), c = await unsent(ana3)
            let all = await ana1.texts(in: chat).contains("b4: unread after your read")
            return a == 0 && c == 0 && all
        }

        // ana2 returns past the window: its queue is gone. Everything comes from the log: Ana's
        // third phone (a device it never heard of), Ben's old phone, and Ben's new phone, which
        // waits for Ana's Accept on this phone too.
        await server.expireQueue(of: ana2Device)
        try await online(ana2)
        // Ana accepted Ben's new key on her other phones, and that choice is the account's
        // (settings `trust`): ana2 follows it once it reads the settings. If it meets Ben's new
        // phone's records before that, it parks them (review N7) and its own Accept releases them.
        // Either way it ends with everything.
        try await eventually("ana2 has the old and third phones' records", seconds: 20) {
            let t = await ana2.texts(in: chat)
            return t.contains("a3: the third phone") && t.contains("b2: before my new phone")
        }
        let deadline = ContinuousClock.now + .seconds(30)
        while !(await ana2.texts(in: chat).contains("b4: unread after your read")), ContinuousClock.now < deadline {
            if await parked(ana2) > 0 { await ana2.engine.acceptKeyChange(accountID: benID, devicesOnly: false) }
            try await Task.sleep(for: .milliseconds(200))
        }
        #expect(await ana2.texts(in: chat).contains("b4: unread after your read"), "ana2 caught up")

        let phones = [("ana1", ana1), ("ana2", ana2), ("ana3", ana3)]
        try await agree(phones, chat, count: 9, "before the restore")

        // The server is restored to an earlier point: the log loses its last records, and every
        // phone signs in again under a new device id. Ana and Ben keep writing; a fourth phone
        // joins after it all and must get everything, Cy's chat included.
        try await eventually("uploads settled") {
            var n = 0
            for (_, d) in phones { n += await unsent(d) }
            return n == 0
        }
        let logged = await server.historyCount("ana")
        await server.restore("ana", keepHistory: max(1, logged - 8))
        for (name, d) in phones {
            try await eventually("\(name) asks to sign in again") { await d.probe.account == .signInAgain }
            try await d.engine.signInForDevelopment(name: "ana")
            try await eventually("\(name) is back") { await d.probe.account.isReady }
            try await online(d)
        }
        ids.append(await benNew.send("b5: after the restore", in: chat))
        try await eventually("ana2 has b5") { await ana2.texts(in: chat).contains("b5: after the restore") }
        ids.append(await ana2.send("a2: me too", in: chat))
        try await eventually("benNew has a2") { await benNew.texts(in: chat).contains("a2: me too") }
        let ana4 = try await phone(of: ana1, name: "ana")
        let all = [("ana1", ana1), ("ana2", ana2), ("ana3", ana3), ("ana4", ana4)]
        try await agree(all, chat, count: 11, "after the restore")
        try await agree(all, cyChat, count: 2, "Cy's chat")

        // One badge for the account: Ben's messages after the read on ana3, on every phone.
        do {
            try await eventually("the same unread count everywhere", seconds: 20) {
                var counts = [Int?]()
                for (_, d) in all { counts.append(await unread(d, chat)) }
                return counts.allSatisfy { $0 == 2 }
            }
        } catch {
            var counts = [String]()
            for (name, d) in all { counts.append("\(name)=\(String(describing: await unread(d, chat)))") }
            Issue.record("unread: \(counts) read on the server \(await server.accountRead("ana", try #require(ID16(uuidString: chat))))")
            throw error
        }
        let expected = await transcript(ana4, chat)
        #expect(expected.contains { $0.contains("a2: edited on the first") && $0.contains("|e1|") })
        #expect(expected.contains { $0.hasPrefix(oops) && $0.contains("<unsent>") })
        #expect(expected.contains { $0.hasPrefix(ids[1]) && $0.contains("😀") })
        #expect(!expected.isEmpty && anaID != "")
        await stop(ana1, ana2, ana3, ana4, benNew)
    }

    // MARK: The same on every device (review round 2, package 5)

    /// A friend's name as a phone shows it.
    private func name(_ d: TestDevice, of account: String) async -> String? {
        guard let id = ID16(uuidString: account) else { return nil }
        return await d.engine.friend(id).name
    }

    /// A group's name as a phone keeps it.
    private func title(_ d: TestDevice, _ conversation: String) async -> String? {
        let store = await d.engine.store
        return (try? await store?.read { db in try String.fetchOne(db, sql: "SELECT title FROM conversation WHERE server_id = ?", arguments: [conversation]) }) ?? nil
    }

    /// The "named the group" lines a phone shows, in order.
    private func renameLines(_ d: TestDevice, _ conversation: String) async -> [String] {
        await d.engine.messages(conversationID: conversation, limit: 500).items.compactMap { item in
            if case .notice(.renamed(let name)) = item.content { name ?? "" } else { nil }
        }
    }

    private func reaction(_ d: TestDevice, _ message: String, _ conversation: String) async -> String? {
        await d.engine.messages(conversationID: conversation, limit: 500).items.first { $0.id == message }?.reactions.map(\.emoji).sorted().joined()
    }

    /// N9: a rename on one phone reaches the account's other phone at once (the server's
    /// `profile` event), at its next activation when it was away, and, against a server without
    /// the event, through the rename's own `profile` message. That phone then sends the new
    /// name to friends, never the old one.
    @Test func aRenameReachesTheAccountsOtherPhones() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let cy = try await signUp("cy")
        let anaID = await ana1.accountID
        try await ana1.engine.setProfile(MessagesProfile(name: "Ana"))
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("hi", in: chat)
        try await eventually("ben knows Ana") { await name(ben, of: anaID) == "Ana" }
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 has the name") { await ana2.probe.profile.name == "Ana" }

        // Online: the event.
        try await ana1.engine.setProfile(MessagesProfile(name: "Ana Two"))
        try await eventually("ana2 renamed by the event") { await ana2.probe.profile.name == "Ana Two" }

        // Away: the next activation reads it.
        await ana2.engine.setActive(false)
        try await ana1.engine.setProfile(MessagesProfile(name: "Ana Three"))
        try await online(ana2)
        try await eventually("ana2 renamed at activation") { await ana2.probe.profile.name == "Ana Three" }

        // No event (an older server), no activation: ana1's `profile` message to the chat
        // reaches ana2 too, and is its cue to read the profile.
        await server.sendProfileEvents(false)
        try await ana1.engine.setProfile(MessagesProfile(name: "Ana Four"))
        try await eventually("ana2 renamed by the message") { await ana2.probe.profile.name == "Ana Four" }

        // ana2 writes to someone new: they hear the new name, never an old one.
        let cyChat = try await dm(ana2, with: "cy")
        _ = await ana2.send("hi Cy", in: cyChat)
        try await eventually("cy has it") { await cy.texts(in: cyChat) == ["hi Cy"] }
        try await eventually("cy knows the new name") { await name(cy, of: anaID) == "Ana Four" }
        try await eventually("ben knows the new name") { await name(ben, of: anaID) == "Ana Four" }
        await stop(ana1, ana2, ben, cy)
    }

    /// Friends' names and group names take the newest, not the one applied last: a new phone
    /// gets the newest from its queue while the history log still brings older ones. Saying the
    /// group's name again to someone just added is not a new "named the group" line.
    @Test func namesAndGroupNamesKeepTheNewest() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let cy = try await signUp("cy")
        let benID = await ben.accountID
        let cyID = await cy.accountID
        try await ben.engine.setProfile(MessagesProfile(name: "Ben 1"))
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("hi", in: chat)
        // Ben answers: the request is accepted, and his name goes with it.
        try await eventually("ben has it") { await ben.texts(in: chat) == ["hi"] }
        _ = await ben.send("hi Ana", in: chat)
        try await eventually("ana1 knows Ben 1") { await name(ana1, of: benID) == "Ben 1" }
        try await ben.engine.setProfile(MessagesProfile(name: "Ben 2"))
        try await eventually("ana1 knows Ben 2") { await name(ana1, of: benID) == "Ben 2" }
        let group = try await ana1.engine.createGroup(name: "Trip", memberAccountIDs: [benID])
        try await eventually("ben has the group") { await title(ben, group) == "Trip" }
        try await ana1.engine.renameGroup(conversationID: group, name: "Trip 2")
        try await eventually("ben has the new name") { await title(ben, group) == "Trip 2" }
        try await eventually("ana1's log has it all") {
            let left = await unsent(ana1), logged = await server.historyCount("ana")
            return left == 0 && logged >= 4
        }

        // A new phone whose history read waits: the newest names come first, from its queue.
        await server.hold("/v1/history/records", of: "ana")
        let ana2 = try await phone(of: ana1, name: "ana")
        try await ben.engine.setProfile(MessagesProfile(name: "Ben 3"))
        try await ana1.engine.renameGroup(conversationID: group, name: "Trip 3")
        try await eventually("ana2 has the newest from its queue") {
            let n = await name(ana2, of: benID), t = await title(ana2, group)
            return n == "Ben 3" && t == "Trip 3"
        }
        await server.release("/v1/history/records")
        try await eventually("ana2 read the log") { await renameLines(ana2, group).count >= 3 }
        try await eventually("uploads settled") { await unsent(ana2) == 0 }
        #expect(await name(ana2, of: benID) == "Ben 3")
        #expect(await title(ana2, group) == "Trip 3")
        // The same lines on every phone, in the server's order.
        try await eventually("the same name lines") {
            let a = await renameLines(ana1, group), b = await renameLines(ana2, group)
            return a == ["Trip", "Trip 2", "Trip 3"] && a == b
        }

        // Adding Cy sends her the name: no new line for anyone who had it.
        try await ana1.engine.changeGroup(conversationID: group, change: .add([cyID]))
        try await eventually("cy has the group's name") { await title(cy, group) == "Trip 3" }
        try await eventually("ben's lines settled") { await renameLines(ben, group) == ["Trip", "Trip 2", "Trip 3"] }
        #expect(await renameLines(ana1, group) == ["Trip", "Trip 2", "Trip 3"])
        #expect(await renameLines(ana2, group) == ["Trip", "Trip 2", "Trip 3"])
        await stop(ana1, ana2, ben, cy)
    }

    /// N10, the reinstall half: a chat deleted on one phone stays gone on a reinstalled phone,
    /// also when the history log refills it before the settings record is read there.
    @Test func aDeletedChatStaysGoneAfterAReinstall() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("hi", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["hi"] }
        _ = await ben.send("hello", in: chat)
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 has both") { await ana2.texts(in: chat).count == 2 }
        try await ana1.engine.deleteConversation(conversationID: chat)
        try await eventually("gone on ana2") { await ana2.probe.conversations.contains { $0.id == chat } == false }
        try await eventually("the record went up") { await server.settings["ana"] != nil }
        try await eventually("logs settled") {
            let a = await unsent(ana1), b = await unsent(ana2)
            return a == 0 && b == 0
        }

        // Reinstalled, with the record held back: the log comes first.
        await server.hold("/v1/account/settings", of: "ana")
        let again = try await reinstall(ana2, name: "ana")
        try await Task.sleep(for: .milliseconds(300))
        await server.release("/v1/account/settings")
        try await eventually("the record read") { await again.engine.readReceiptsOn() }
        try await eventually("still gone") {
            let listed = await again.probe.conversations.contains { $0.id == chat }
            let words = await again.texts(in: chat)
            return !listed && words.isEmpty
        }
        // A new message brings it back, without what was deleted.
        _ = await ben.send("still there?", in: chat)
        try await eventually("back") { await again.texts(in: chat) == ["still there?"] }
        await stop(ana1, again, ben)
    }

    /// A phone that connects while another phone of the account uploads history still gets it:
    /// it subscribes, then reads. Here ana2 signs in after the chat; it read the log while its
    /// stream was not open yet, then ana1's upload of a later message landed and was announced
    /// only to open streams. Before the fix nothing read the log again until the next connect,
    /// and ana2 lacked the message (twoPhonesReactingAndEditingAtOnceAgree, batch b59: "ana2 has
    /// both" timed out).
    @Test func aPhoneConnectingAsAnotherUploadsHistoryGetsIt() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("first words", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["first words"] }
        try await eventually("ana1's history went up") { await server.historyCount("ana") >= 1 }

        // ana1's next uploads wait; ben's message reaches ana1 only (ana2 is not enrolled yet).
        await server.hold("POST /v1/history/records", of: "ana")
        _ = await ben.send("hello", in: chat)
        try await eventually("ana1 has both") { await ana1.texts(in: chat).count == 2 }
        try await eventually("ana1's upload waits") { await server.waitingCount("POST /v1/history/records") >= 1 }

        // ana2 signs in; its stream waits. It reads the log as far as it goes before that.
        await server.hold("GET /v1/events", of: "ana")
        let secrets = InMemorySecretStore()
        let account = try #require(ID16(uuidString: await ana1.accountID))
        try secrets.store(try #require(try ana1.secrets.accountKey(account)), account: account)
        let ana2 = await device(secrets)
        try await ana2.engine.signInForDevelopment(name: "ana")
        try await eventually("ready") { await ana2.probe.account.isReady }
        await ana2.engine.setActive(true)
        try await eventually("ana2's stream waits") { await server.waitingCount("GET /v1/events") == 1 }
        try await eventually("ana2 read the log so far") {
            let texts = await ana2.texts(in: chat), reading = await ana2.engine.historyReading
            return texts == ["first words"] && !reading
        }

        // ana1's upload of "hello" lands; its notice reaches only open streams, not ana2's.
        let keys = try #require(await ana1.engine.accountDataKeys())
        await server.release("POST /v1/history/records")
        try await eventually("ana1's uploads landed, hello's too") {
            let landed = await logHolds("hello", of: "ana", keys: keys), left = await unsent(ana1)
            return landed && left == 0
        }

        await server.release("GET /v1/events")
        try await eventually("ana2 connected") { await ana2.probe.connection == .connected }
        try await eventually("ana2 has both", seconds: 10) { await ana2.texts(in: chat) == ["first words", "hello"] }

        // A reconnect reads the log again (ana2's own passes): nothing shows twice.
        await ana2.engine.setActive(false)
        try await eventually("ana2 offline") { await ana2.probe.connection != .connected }
        let passes = await ana2.engine.historyReadPasses
        try await online(ana2)
        try await eventually("ana2 read the log again") {
            let started = await ana2.engine.historyReadPasses, reading = await ana2.engine.historyReading
            return started >= passes + 2 && !reading
        }
        #expect(await ana2.texts(in: chat) == ["first words", "hello"], "no duplicates after a reconnect")
        await stop(ana1, ana2, ben)
    }

    /// A phone whose event stream the server refuses (busy: 503) still reads the history
    /// log at each queue catch-up: what only the log has (here, past its expired queue) comes.
    @Test func aPhoneWhoseStreamIsRefusedStillReadsTheLog() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("first words", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["first words"] }
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 has it") { await ana2.texts(in: chat) == ["first words"] }
        let away = try #require(await ana2.engine.own?.device)
        await ana2.engine.setActive(false)
        try await eventually("ana2 offline") { await ana2.probe.connection != .connected }

        // Ben writes while ana2 is away; ana2's queue expires, so only the log has it.
        _ = await ben.send("hello", in: chat)
        try await eventually("ana1 has it") { await ana1.texts(in: chat).count == 2 }
        try await eventually("uploaded") { await unsent(ana1) == 0 }
        await server.expireQueue(of: away)

        await server.refuse("GET /v1/events", times: 1_000_000, status: 503, code: "unavailable")
        await ana2.engine.setActive(true)
        try await eventually("ana2 has it from the log", seconds: 10) { await ana2.texts(in: chat) == ["first words", "hello"] }
        #expect(await ana2.probe.connection != .connected)
        await server.refuse("GET /v1/events", times: 0, status: 503, code: "unavailable")
        await stop(ana1, ana2, ben)
    }

    /// Two phones of one account react to the same message, and edit the same message, at once:
    /// every phone ends with the newer one by the server's order (sync minors).
    @Test func twoPhonesReactingAndEditingAtOnceAgree() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        let mine = await ana1.send("first words", in: chat)
        let his = try await {
            try await eventually("ben has it") { await ben.texts(in: chat) == ["first words"] }
            return await ben.send("hello", in: chat)
        }()
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 has both") { await ana2.texts(in: chat).count == 2 }

        // Two rounds: four edits, inside the five a message allows.
        for round in 0..<2 {
            // Both phones act while their sends wait, then the server takes them in some order.
            await server.holdBundles(of: "ana", true)
            let one = ["👍", "🎉", "🔥"][round], two = ["❤️", "😂", "👀"][round]
            try await ana1.engine.react(emoji: one, messageID: his, conversationID: chat)
            try await ana2.engine.react(emoji: two, messageID: his, conversationID: chat)
            try await ana1.engine.edit(messageID: mine, conversationID: chat, text: "from one \(round)")
            try await ana2.engine.edit(messageID: mine, conversationID: chat, text: "from two \(round)")
            await server.holdBundles(of: "ana", false)
            do {
                try await eventually("round \(round): everyone agrees", seconds: 20) {
                    let a = await transcript(ana1, chat), b = await transcript(ana2, chat), c = await transcript(ben, chat)
                    let r = await reaction(ana1, his, chat)
                    return a == b && b == c && (r == one || r == two) && a.contains { $0.contains("|e\(2 * round + 2)|") }
                }
            } catch {
                @Sendable func outbox(_ d: TestDevice) async -> String {
                    let store = await d.engine.store
                    return ((try? await store?.read { db in
                        try Row.fetchAll(db, sql: "SELECT kind, state, attempts, next_attempt_at, last_error FROM outbox").map { "\($0)" }
                    }) ?? []).joined(separator: "; ")
                }
                Issue.record("""
                    ana1: \(await transcript(ana1, chat)) outbox \(await outbox(ana1))
                    ana2: \(await transcript(ana2, chat)) outbox \(await outbox(ana2))
                    ben: \(await transcript(ben, chat)) bundles \(await server.count("POST /v1/bundles")) now \(await ana1.engine.nowMs)
                    """)
                throw error
            }
        }
        await stop(ana1, ana2, ben)
    }

    /// The server's block list is the account's: a phone that returns under a new session takes
    /// an unblock made elsewhere, and never blocks the person again. After a server restore, a
    /// block the server lost goes back up from the phone that holds it (operations 7.5).
    @Test func blocksFollowTheServersList() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let cy = try await signUp("cy")
        let benID = await ben.accountID
        let cyID = await cy.accountID
        let ana2 = try await phone(of: ana1, name: "ana")
        try await ana1.engine.setBlocked(true, accountID: benID)
        try await eventually("blocked on ana2") { await ana2.probe.blocked.contains(benID) }

        // ana2 is away and its session ends; meanwhile ana1 unblocks Ben.
        let ana2Device = try #require(await ana2.engine.own?.device)
        await ana2.engine.setActive(false)
        try await ana1.engine.setBlocked(false, accountID: benID)
        await server.endSessions(of: [ana2Device], except: nil, reason: "device_removed")
        await ana2.engine.setActive(true)
        try await eventually("ana2 asks to sign in again") { await ana2.probe.account == .signInAgain }
        try await ana2.engine.signInForDevelopment(name: "ana")
        try await eventually("ana2 is back") { await ana2.probe.account.isReady }
        try await online(ana2)
        try await eventually("the unblock holds on ana2") { await ana2.probe.blocked.isEmpty }
        let benAccount = try #require(ID16(uuidString: benID))
        #expect(await server.blocks["ana"]?.contains(benAccount) != true, "ana2 blocked Ben again")

        // A restore loses a block made after its point: the phone holding it puts it back.
        try await ana1.engine.setBlocked(true, accountID: cyID)
        try await eventually("cy blocked on ana2") { await ana2.probe.blocked.contains(cyID) }
        await server.restore("ana", keepHistory: await server.historyCount("ana"), keepBlocks: [])
        for d in [ana1, ana2] {
            try await eventually("asks to sign in again") { await d.probe.account == .signInAgain }
            try await d.engine.signInForDevelopment(name: "ana")
            try await eventually("back") { await d.probe.account.isReady }
            try await online(d)
        }
        let cyAccount = try #require(ID16(uuidString: cyID))
        try await eventually("cy blocked on the server again") { await server.blocks["ana"]?.contains(cyAccount) == true }
        #expect(await ana1.probe.blocked == [cyID])
        #expect(await ana2.probe.blocked == [cyID])
        await stop(ana1, ana2, ben, cy)
    }

    /// A failed read of this phone's blocks as it comes back from a server restore never costs a
    /// block: that sync pushes, deletes and marks nothing, and the next one puts the block the
    /// restore lost back up (operations 7.5). Read as empty, the restore was marked seen and the
    /// next sync deleted the block here: the blocked person came back unblocked.
    @Test func aFailedBlocksReadAfterARestoreKeepsTheBlock() async throws {
        let ana = try await signUp("ana")
        let cy = try await signUp("cy")
        let cyID = await cy.accountID
        let cyAccount = try #require(ID16(uuidString: cyID))
        try await ana.engine.setBlocked(true, accountID: cyID)
        try await eventually("cy blocked on the server") { await server.blocks["ana"]?.contains(cyAccount) == true }

        // The restore loses the block; the phone's read of its blocks fails as it signs in again.
        await server.restore("ana", keepHistory: await server.historyCount("ana"), keepBlocks: [])
        try await eventually("asks to sign in again") { await ana.probe.account == .signInAgain }
        try await ana.failReads(of: "block")
        let reads = await server.count("GET /v1/blocks")
        try await ana.engine.signInForDevelopment(name: "ana")
        try await eventually("back") { await ana.probe.account.isReady }
        // Online only once the block list was taken (api §8).
        try await online(ana)
        #expect(await server.count("GET /v1/blocks") > reads, "the list was read")
        #expect(await server.blocks["ana"]?.contains(cyAccount) != true, "nothing pushed on a failed read")

        // Reads work again; the sync's own retry puts the block back up and keeps it here.
        try await ana.healReads(of: "block")
        try await eventually("cy blocked on the server again") { await server.blocks["ana"]?.contains(cyAccount) == true }
        try await eventually("the block holds on the phone, the restore seen") { await blocksHeld(ana, are: [cyID]) }
        await stop(ana, cy)
    }

    /// A block sync that could not finish is kept across a relaunch: the restore's lost block goes
    /// back up at the next launch's first connect, not only at the next sign-in.
    @Test func anOwedBlocksSyncGoesAgainAfterARelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-blocks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let secrets = InMemorySecretStore()
        let ana = await device(secrets, directory: directory)
        try await ana.signUp(name: "ana", handle: "ana")
        try await online(ana)
        let cy = try await signUp("cy")
        let cyID = await cy.accountID
        let cyAccount = try #require(ID16(uuidString: cyID))
        try await ana.engine.setBlocked(true, accountID: cyID)
        try await eventually("cy blocked on the server") { await server.blocks["ana"]?.contains(cyAccount) == true }

        // The restore loses the block; every read of the phone's blocks fails from then on (the
        // file's table is away, so the pool's readers fail too).
        await server.restore("ana", keepHistory: await server.historyCount("ana"), keepBlocks: [])
        try await eventually("asks to sign in again") { await ana.probe.account == .signInAgain }
        let store = try #require(await ana.engine.store)
        let folder = try #require(store.directory)
        try await store.write { db in try db.execute(sql: "ALTER TABLE block RENAME TO block_away") }
        try await ana.engine.signInForDevelopment(name: "ana")
        try await eventually("back") { await ana.probe.account.isReady }
        try await online(ana)
        #expect(await server.blocks["ana"]?.contains(cyAccount) != true, "nothing pushed on a failed read")

        // Plain is killed before a read works: its store closes, so it can neither read nor push.
        await ana.engine.setActive(false)
        await ana.probe.stop()
        try #require(await ana.engine.store).close()
        // The file is whole again before the next launch.
        let healer = try MessagesStore.open(directory: folder)
        try await healer.write { db in try db.execute(sql: "ALTER TABLE block_away RENAME TO block") }
        healer.close()

        let back = await device(secrets, directory: directory)
        try await eventually("back after the relaunch") { await back.probe.account.isReady }
        try await online(back)
        try await eventually("cy blocked on the server again") { await server.blocks["ana"]?.contains(cyAccount) == true }
        try await eventually("the block holds on the phone, the restore seen") { await blocksHeld(back, are: [cyID]) }
        await stop(back, cy)
    }

    /// The phone's database holds exactly these blocks, and has seen the server's restores so far.
    private func blocksHeld(_ d: TestDevice, are ids: [String]) async -> Bool {
        let restores = String(await server.restores)
        guard let store = await d.engine.store else { return false }
        let held = try? await store.read { db in
            let seen = try db.engineValue("blocks.restores").map { String(decoding: $0, as: UTF8.self) }
            return try String.fetchAll(db, sql: "SELECT account_id FROM block ORDER BY account_id") == ids.sorted() && seen == restores
        }
        return held == true
    }

    /// An owed block sync whose first write to the session file failed is written again, also
    /// while Plain is away, so a relaunch still sends it.
    @Test func anOwedBlocksSyncIsWrittenAgainAfterASessionWriteFails() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-blocks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let ana = await device(directory: directory)
        try await ana.signUp(name: "ana", handle: "ana")
        try await online(ana)
        let sessionFile = directory.appending(path: "session.json")
        let owedInFile: @Sendable () -> Bool = {
            guard let data = try? Data(contentsOf: sessionFile) else { return false }
            return (try? JSONDecoder().decode(StoredSession.self, from: data))?.blocksSyncOwed == true
        }

        // The session file cannot be written (a folder stands in its place), and the blocks
        // cannot be read.
        try FileManager.default.removeItem(at: sessionFile)
        try FileManager.default.createDirectory(at: sessionFile.appending(path: "held"), withIntermediateDirectories: true)
        let store = try #require(await ana.engine.store)
        try await store.write { db in try db.execute(sql: "ALTER TABLE block RENAME TO block_away") }
        let token = try #require(await ana.engine.token)
        await ana.engine.syncBlocks(token: token)
        #expect(await ana.engine.blocksSyncOwed, "owed")
        #expect(!owedInFile(), "not in the file yet")

        // Plain goes away; the file can be written again.
        await ana.engine.setActive(false)
        try FileManager.default.removeItem(at: sessionFile)
        try await eventually("the owed sync is in the session file") { owedInFile() }
        try await store.write { db in try db.execute(sql: "ALTER TABLE block_away RENAME TO block") }
        await stop(ana)
    }

    /// An owed block sync whose session-file write failed while the network was down too is
    /// written again: the failed list read leaves a retry waiting, not only a failed read here.
    @Test func anOwedBlocksSyncIsWrittenAgainWhenTheNetworkIsDownToo() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-blocks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let ana = await device(directory: directory)
        try await ana.signUp(name: "ana", handle: "ana")
        try await online(ana)
        let sessionFile = directory.appending(path: "session.json")
        let owedInFile: @Sendable () -> Bool = {
            guard let data = try? Data(contentsOf: sessionFile) else { return false }
            return (try? JSONDecoder().decode(StoredSession.self, from: data))?.blocksSyncOwed == true
        }

        // The session file cannot be written, and the block list cannot be fetched.
        try FileManager.default.removeItem(at: sessionFile)
        try FileManager.default.createDirectory(at: sessionFile.appending(path: "held"), withIntermediateDirectories: true)
        await server.fail("/v1/blocks", times: Int.max, of: "ana")
        let token = try #require(await ana.engine.token)
        await ana.engine.syncBlocks(token: token)
        #expect(await ana.engine.blocksSyncOwed, "owed")
        #expect(!owedInFile(), "not in the file yet")

        // The file can be written again; the network is still down.
        try FileManager.default.removeItem(at: sessionFile)
        try await eventually("the owed sync is in the session file") { owedInFile() }
        await server.fail("/v1/blocks", times: 0, of: "ana")
        await stop(ana)
    }

    /// While the session file cannot be written and the list read hangs, the retries that keep
    /// writing the flag never queue behind the running sync: once its answer comes, it ends.
    @Test func blocksRetriesNeverPileUpBehindASlowList() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-blocks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let sleeps = Sleeps()
        let ana = await device(directory: directory, sleeps: sleeps)
        try await ana.signUp(name: "ana", handle: "ana")
        try await online(ana)
        let sessionFile = directory.appending(path: "session.json")

        // The session file cannot be written; the list read fails (the sync is owed, its flag
        // not written, retries keep coming), then hangs.
        try FileManager.default.removeItem(at: sessionFile)
        try FileManager.default.createDirectory(at: sessionFile.appending(path: "held"), withIntermediateDirectories: true)
        await server.fail("/v1/blocks", times: Int.max, of: "ana")
        let token = try #require(await ana.engine.token)
        await ana.engine.syncBlocks(token: token)
        #expect(await ana.engine.blocksSyncOwed, "owed")
        await server.hold("/v1/blocks", of: "ana")
        await server.fail("/v1/blocks", times: 0, of: "ana")
        try await eventually("a retry's list read hangs") { await server.waitingCount("/v1/blocks") == 1 }
        let reads = await server.count("GET /v1/blocks")
        let waited = sleeps.all.count
        try await eventually("ten more retries came while it hangs") { sleeps.all.count >= waited + 10 }

        // The answer comes: that sync ends, with no pass queued behind it.
        await server.release("/v1/blocks")
        try await eventually("the sync ended") { await ana.engine.blocksSync == nil }
        #expect(await server.count("GET /v1/blocks") == reads, "no pass after it")
        #expect(await !ana.engine.blocksSyncOwed, "nothing owed")
        try FileManager.default.removeItem(at: sessionFile)
        await stop(ana)
    }

    /// A block sync's answer is its own: a sync that starts and fails after it ended, before its
    /// caller resumed, never turns its applied list into a failure (review round 42; a mention
    /// tap would otherwise open the chat instead of the comment).
    @Test func aBlocksSyncAnswersForItsOwnPassNotALaterOne() async throws {
        let ana = await device()
        try await ana.signUp(name: "ana", handle: "ana")
        try await online(ana)
        let token = try #require(await ana.engine.token)
        let engine = ana.engine
        let server = server
        let later = LaterAnswer()
        // After the first sync ended and before its caller resumes, another starts and fails.
        await engine.setBlocksSyncAfterWait {
            await engine.setBlocksSyncAfterWait(nil)
            await server.fail("/v1/blocks", times: Int.max, of: "ana")
            await later.set(await engine.syncBlocks(token: token))
            await server.fail("/v1/blocks", times: 0, of: "ana")
        }
        let applied = await engine.syncBlocks(token: token)
        #expect(await later.value == false, "the later sync failed")
        #expect(applied, "the first sync's own answer")
        await stop(ana)
    }

    private actor LaterAnswer {
        var value: Bool?
        func set(_ answer: Bool) { value = answer }
    }

    /// A settings write and a history upload that failed go again with the next connection, not
    /// only with the next change (sync minors).
    @Test func failedWritesGoAgainOnReconnect() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("hi", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["hi"] }
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 has it") { await ana2.texts(in: chat) == ["hi"] }
        try await eventually("ana1 settled") { await unsent(ana1) == 0 }
        // ana2 is away, so each failure below is ana1's.
        await ana2.engine.setActive(false)

        await server.fail("/v1/account/settings", times: 1, of: "ana")
        await ana1.engine.setPinned(true, conversationID: chat)
        try await eventually("the write failed") { await server.accountFailures["ana"]?["/v1/account/settings"] == 0 }
        await server.fail("/v1/history/records", times: 1, of: "ana")
        _ = await ben.send("while it failed", in: chat)
        try await eventually("ana1 has it") { await ana1.texts(in: chat).contains("while it failed") }
        try await eventually("the upload failed") { await server.accountFailures["ana"]?["/v1/history/records"] == 0 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await unsent(ana1) > 0)
        // ana1's connection drops and comes back: both go.
        await server.dropStreams()
        try await eventually("uploaded") { await unsent(ana1) == 0 }
        try await online(ana2)
        try await eventually("pinned on ana2") { await ana2.probe.conversations.first { $0.id == chat }?.isPinned == true }
        await stop(ana1, ana2, ben)
    }

    /// Sign Out with changes the account has not taken yet (offline): they go up with the
    /// pending sign-out's session before it ends, so the account's other phones and a new phone
    /// see them (sync minors).
    @Test func anOfflineSignOutKeepsWhatWasNotSent() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("hi", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["hi"] }
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 has it") { await ana2.texts(in: chat) == ["hi"] }
        try await eventually("ana1 settled") { await unsent(ana1) == 0 }
        let ana2Device = try #require(await ana2.engine.own?.device)

        // ana2 goes offline, pins the chat and signs out.
        await server.fail("/v1/account/settings", times: 1000)
        await server.fail("/v1/history", times: 1000)
        await server.fail("/v1/devices", times: 1000)
        await server.fail("/v1/auth", times: 1000)
        await ana2.engine.setPinned(true, conversationID: chat)
        try await ana2.engine.signOut()
        try await eventually("signed out") { await ana2.probe.account == .signedOut }
        #expect(await ana1.probe.conversations.first { $0.id == chat }?.isPinned != true)

        // Back online: the next start sends them, then ends the session.
        await server.fail("/v1/account/settings", times: 0)
        await server.fail("/v1/history", times: 0)
        await server.fail("/v1/devices", times: 0)
        await server.fail("/v1/auth", times: 0)
        await ana2.engine.retryPendingSignOut()
        try await eventually("pinned on ana1") { await ana1.probe.conversations.first { $0.id == chat }?.isPinned == true }
        #expect(await server.signedOut.contains(ana2Device))
        let pending = try await ana2.engine.readPendingSignOutIDs()
        #expect(pending.isEmpty)
        await stop(ana1, ana2, ben)
    }

    /// Sign Out on a network that hangs: the flush waits at most `messagesSignOutFlushWait`, the
    /// phone is signed out, and what did not go up is sent with the pending sign-out's session
    /// once the network answers.
    @Test func aSignOutNeverHangsOnItsFlush() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("hi", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["hi"] }
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 has it") { await ana2.texts(in: chat) == ["hi"] }
        await server.hold("/v1/account/settings", of: "ana")
        await ana2.engine.setPinned(true, conversationID: chat)
        let started = ContinuousClock.now
        try await ana2.engine.signOut()
        #expect(ContinuousClock.now - started < .seconds(5), "the flush is bounded (3 s)")
        try await eventually("signed out") { await ana2.probe.account == .signedOut }
        await server.release("/v1/account/settings")
        await ana2.engine.retryPendingSignOut()
        try await eventually("pinned on ana1") { await ana1.probe.conversations.first { $0.id == chat }?.isPinned == true }
        await stop(ana1, ana2, ben)
    }

    /// Messages waiting to be seeded go up with Sign Out's last flush even after a busy spell stopped history: otherwise Sign Out erases them and a new phone never gets them.
    @Test func signOutSeedsHistoryAfterHistoryStopped() async throws {
        let ana = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana, with: "ben")
        _ = await ana.send("seeded words", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["seeded words"] }
        try await eventually("uploaded") { await server.historyCount("ana") >= 1 }
        await ana.engine.stopHistoryRetriesForTest()
        #expect(await ana.engine.historyRetryStoppedForTest())
        try await eventually("ana's flush settled") { await ana.engine.historyFlushing == false }
        await server.dropHistory("ana")
        let keys = try #require(await ana.engine.accountDataKeys())
        let store = try #require(await ana.engine.store)
        _ = try await store.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO history_seed (message_id) SELECT id FROM message WHERE seq IS NOT NULL")
        }
        #expect(await logHolds("seeded words", of: "ana", keys: keys) == false)
        try await ana.engine.signOut()
        try await eventually("signed out") { await ana.probe.account == .signedOut }
        try await eventually("Sign Out's last flush seeded it") { await logHolds("seeded words", of: "ana", keys: keys) }
        await stop(ana, ben)
    }

    /// Restored messages count as unread only against the account's read position: while the
    /// position cannot be read, a new phone shows none of its history as unread, and once it is
    /// read, the same count as the account's other phones (review round 2, r2-history's rule).
    @Test func restoredUnreadWaitsForTheReadPosition() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("hi", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["hi"] }
        for i in 0..<3 { _ = await ben.send("old \(i)", in: chat) }
        try await eventually("ana1 has them") { await ana1.texts(in: chat).count == 4 }
        await ana1.engine.markRead(conversationID: chat)
        let chatID = try #require(ID16(uuidString: chat))
        try await eventually("read on the server") { await server.accountRead("ana", chatID) > 0 }
        _ = await ben.send("new", in: chat)
        try await eventually("one unread on ana1") { await unread(ana1, chat) == 1 }
        try await eventually("ana1's log has it all") { await unsent(ana1) == 0 }

        await server.fail("/v1/unread", times: 1000)
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 restored the chat") { await ana2.texts(in: chat).count == 5 }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await unread(ana2, chat) == 0, "old history shown as unread")
        await server.fail("/v1/unread", times: 0)
        await server.dropStreams()
        try await eventually("the account's count") { await unread(ana2, chat) == 1 }
        await stop(ana1, ana2, ben)
    }

    /// The Read Receipts row shows what is in force: Off on a new phone until it has read the
    /// account's choice, On at once when the person turns it on there (sync minors).
    @Test func theReadReceiptsRowShowsWhatIsInForce() async throws {
        let ana1 = try await signUp("ana")
        await server.hold("/v1/account/settings", of: "ana")
        let ana2 = try await phone(of: ana1, name: "ana")
        #expect(await ana2.engine.readReceipts() == false)
        #expect(await ana2.engine.readReceipts() == (await ana2.engine.readReceiptsOn()))
        try await ana2.engine.setReadReceipts(true)
        #expect(await ana2.engine.readReceipts() == true)
        #expect(await ana2.engine.readReceiptsOn() == true)
        await server.release("/v1/account/settings")
        await stop(ana1, ana2)
    }

    /// A late answer for a session this phone no longer holds never ends the new one (account
    /// minors: `token:` on every session error).
    @Test func aLateErrorFromAnOldSessionLeavesTheNewOne() async throws {
        let ana1 = try await signUp("ana")
        let device = try #require(await ana1.engine.own?.device)
        await server.hold("/v1/unread", of: "ana")
        Task { await ana1.engine.refreshUnread() }
        try await eventually("the read waits") { await server.waitingCount("/v1/unread") > 0 }
        await server.endSessions(of: [device], except: nil, reason: "device_removed")
        try await eventually("asks to sign in again") { await ana1.probe.account == .signInAgain }
        try await ana1.engine.signInForDevelopment(name: "ana")
        try await eventually("back") { await ana1.probe.account.isReady }
        try await online(ana1)
        await server.release("/v1/unread")
        try await Task.sleep(for: .milliseconds(300))
        #expect(await ana1.probe.account.isReady, "the old session's answer ended the new one")
        await stop(ana1)
    }

    // MARK: Delete for me (MS-212)

    /// Whether the server's copy of the log still holds `words` in any record a phone can open.
    private func logHolds(_ words: String, of name: String, keys: AccountData.Keys) async -> Bool {
        (await server.history[name] ?? []).contains { r in
            switch keys.openRecord(id: r.id, blob: r.blob) {
            case .record(.envelope(let e)):
                guard case .text(let t, _)? = try? Body.parse(e.body) else { return false }
                return t == words
            case .record(.snapshot(let s)):
                return String(decoding: s.json, as: UTF8.self).contains(words)
            default:
                return false
            }
        }
    }

    /// The ids of records in the server's copy of `name`'s log whose opened envelope text is
    /// `words` or whose opened snapshot contains `words`.
    private func logRecordIDs(_ words: String, of name: String, keys: AccountData.Keys) async -> [Data] {
        (await server.history[name] ?? []).compactMap { r in
            switch keys.openRecord(id: r.id, blob: r.blob) {
            case .record(.envelope(let e)):
                guard case .text(let t, _)? = try? Body.parse(e.body), t == words else { return nil }
                return r.id
            case .record(.snapshot(let s)):
                return String(decoding: s.json, as: UTF8.self).contains(words) ? r.id : nil
            default:
                return nil
            }
        }
    }

    /// How many records in the server's copy of `name`'s log open to `words` (as an envelope's
    /// text or inside a snapshot).
    private func logCount(_ words: String, of name: String, keys: AccountData.Keys) async -> Int {
        await logRecordIDs(words, of: name, keys: keys).count
    }

    /// The deletion records (kind 4) in the server's copy of the log.
    private func deletions(of name: String, keys: AccountData.Keys) async -> Int {
        (await server.history[name] ?? []).filter { r in
            if case .record(.deleted) = keys.openRecord(id: r.id, blob: r.blob) { return true }
            return false
        }.count
    }

    /// A message deleted for me on one phone goes from the account's other phones, stays gone on
    /// a phone that signs in later and restores the history log, and leaves the server's copy.
    /// The deletion record carries no words.
    @Test func aMessageDeletedForMeStaysGoneOnEveryPhone() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("keep this", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["keep this"] }
        let secret = await ben.send("delete this", in: chat)
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana1 has both") { await ana1.texts(in: chat) == ["keep this", "delete this"] }
        try await eventually("ana2 has both") { await ana2.texts(in: chat) == ["keep this", "delete this"] }
        let keys = try #require(await ana1.engine.accountDataKeys())
        try await eventually("the log has it") { await logHolds("delete this", of: "ana", keys: keys) }

        await ana1.engine.deleteLocally(messageID: secret, conversationID: chat)
        #expect(await ana1.texts(in: chat) == ["keep this"])
        try await eventually("gone on ana2") { await ana2.texts(in: chat) == ["keep this"] }
        try await eventually("the log forgot it") { await logHolds("delete this", of: "ana", keys: keys) == false }
        try await eventually("the deletion is in the log") { await deletions(of: "ana", keys: keys) == 1 }

        // A phone that signs in later restores the history and never shows it.
        let ana3 = try await phone(of: ana1, name: "ana")
        try await eventually("ana3 restored") { await ana3.texts(in: chat) == ["keep this"] }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await ana3.texts(in: chat) == ["keep this"])
        for r in await server.history["ana"] ?? [] { #expect(r.blob.range(of: Data("delete this".utf8)) == nil) }
        // Ben keeps his copy: delete for me is this account's alone.
        #expect(await ben.texts(in: chat) == ["keep this", "delete this"])
        await stop(ana1, ana2, ana3, ben)
    }

    /// Deleted for me on two phones at once while the log cannot be reached (as if offline):
    /// each phone hides its own at once, and once the log is back both deletions hold on every
    /// phone, a new one too.
    @Test func deletionsWhileOfflineOnTwoPhonesAtOnceBothHold() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("one", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["one"] }
        let two = await ben.send("two", in: chat)
        try await eventually("ana1 has two") { await ana1.texts(in: chat) == ["one", "two"] }
        let three = await ben.send("three", in: chat)
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 has all") { await ana2.texts(in: chat) == ["one", "two", "three"] }
        try await eventually("ana1 has all") { await ana1.texts(in: chat) == ["one", "two", "three"] }
        let keys = try #require(await ana1.engine.accountDataKeys())

        await server.hold("/v1/history", of: "ana")
        await ana1.engine.deleteLocally(messageID: two, conversationID: chat)
        await ana2.engine.deleteLocally(messageID: three, conversationID: chat)
        // Both delete the same one too: one record.
        await ana2.engine.deleteLocally(messageID: two, conversationID: chat)
        #expect(await ana1.texts(in: chat) == ["one", "three"])
        #expect(await ana2.texts(in: chat) == ["one"])
        await server.release("/v1/history")
        try await eventually("both gone on ana1") { await ana1.texts(in: chat) == ["one"] }
        try await eventually("the log has both") { await deletions(of: "ana", keys: keys) == 2 }
        let ana3 = try await phone(of: ana1, name: "ana")
        try await eventually("ana3 restored") { await ana3.texts(in: chat) == ["one"] }
        #expect(await ben.texts(in: chat) == ["one", "two", "three"])
        await stop(ana1, ana2, ana3, ben)
    }

    /// The deletion comes before the message: the log lost the message's records after the
    /// deletion was written, and a restored server brings them back behind it. A new phone reads
    /// the deletion first, never shows the message, and forgets the returned copy again.
    @Test func aDeletionBeforeTheMessageIsRestoredWins() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("keep", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["keep"] }
        let gone = await ben.send("gone", in: chat)
        try await eventually("ana1 has both") { await ana1.texts(in: chat) == ["keep", "gone"] }
        let keys = try #require(await ana1.engine.accountDataKeys())
        try await eventually("the log has it") { await logHolds("gone", of: "ana", keys: keys) }
        let before = await server.history["ana"] ?? []

        await ana1.engine.deleteLocally(messageID: gone, conversationID: chat)
        try await eventually("the log forgot it") { await logHolds("gone", of: "ana", keys: keys) == false }
        try await eventually("the deletion is in the log") { await deletions(of: "ana", keys: keys) == 1 }
        await server.restoreHistory("ana", before.map { ($0.id, $0.blob) })
        #expect(await logHolds("gone", of: "ana", keys: keys))

        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 restored") { await ana2.texts(in: chat) == ["keep"] }
        try await eventually("the log forgot it again") { await logHolds("gone", of: "ana", keys: keys) == false }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await ana2.texts(in: chat) == ["keep"])
        await stop(ana1, ana2, ben)
    }

    /// A message the log holds as a snapshot (history from before the log): deleting it forgets
    /// the snapshot too, and a copy that returns (a server restored to before the forget) neither
    /// shows on a new phone nor stays in the log.
    @Test func aDeletedSnapshotStaysGoneAfterARestore() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("old", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["old"] }
        let gone = await ben.send("old secret", in: chat)
        try await eventually("ana1 has both") { await ana1.texts(in: chat) == ["old", "old secret"] }
        try await eventually("uploaded") { await server.historyCount("ana") >= 2 }
        await server.dropHistory("ana")
        let store = try #require(await ana1.engine.store)
        _ = try await store.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO history_seed (message_id) SELECT id FROM message WHERE seq IS NOT NULL")
        }
        await ana1.engine.flushHistory()
        let keys = try #require(await ana1.engine.accountDataKeys())
        try await eventually("snapshots uploaded") { await logHolds("old secret", of: "ana", keys: keys) }
        let before = await server.history["ana"] ?? []

        await ana1.engine.deleteLocally(messageID: gone, conversationID: chat)
        try await eventually("the log forgot the snapshot") { await logHolds("old secret", of: "ana", keys: keys) == false }
        try await eventually("the deletion is in the log") { await deletions(of: "ana", keys: keys) == 1 }

        await server.restoreHistory("ana", before.map { ($0.id, $0.blob) })
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 restored") { await ana2.texts(in: chat) == ["old"] }
        try await eventually("the log forgot it again") { await logHolds("old secret", of: "ana", keys: keys) == false }
        #expect(await ana2.texts(in: chat) == ["old"])
        await stop(ana1, ana2, ben)
    }

    /// A server restored to before the deletion lost its record: the phone that holds the
    /// deletion sees the log behind its cursor and sends it up again, so a new phone still never
    /// shows the message, even though the restore brought its words back.
    @Test func aRestoredLogGetsItsDeletionsBack() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("keep", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["keep"] }
        let gone = await ben.send("gone", in: chat)
        try await eventually("ana1 has both") { await ana1.texts(in: chat) == ["keep", "gone"] }
        let keys = try #require(await ana1.engine.accountDataKeys())
        try await eventually("the log has it") { await logHolds("gone", of: "ana", keys: keys) }
        try await eventually("ana1 uploaded all") { await unsent(ana1) == 0 }
        let restorePoint = await server.history["ana"] ?? []

        await ana1.engine.deleteLocally(messageID: gone, conversationID: chat)
        try await eventually("the deletion is in the log") { await deletions(of: "ana", keys: keys) == 1 }
        // A later message moves ana1's cursor past the restore point.
        _ = await ben.send("after", in: chat)
        try await eventually("ana1 has after") { await ana1.texts(in: chat) == ["keep", "after"] }
        await ana1.engine.readHistory()

        // A trim before the restore: this phone learned a floor. `readHistory` returns at once
        // when a read is already running (that read then runs once more), so the test waits for
        // what the phone must have learned, and for its reads to end, before the server changes
        // again: a read that held a page from before the restore would else write its floor
        // after the restore, and be seen here before the next read sets it right.
        let store = try #require(await ana1.engine.store)
        let floor: @Sendable () async -> Data? = { (try? await store.read { db in try db.engineValue("history.floor") }) ?? nil }
        await server.trimHistory("ana", through: 1)
        await ana1.engine.readHistory()
        try await eventually("ana1 learned the floor") { await floor() == Data("1".utf8) }
        try await eventually("ana1's reads ended") { await ana1.engine.loopsWorkEnded }
        // Closed while the server is rolled back and checked: an upload or forget of the open
        // phone landed between the roll-back and the check (1 of 8 full runs under load,
        // 2026-12-15). Open again, it reads the restored log.
        try await ana1.engine.closeForTest()
        await server.rollBackHistory("ana", to: restorePoint)
        #expect(await deletions(of: "ana", keys: keys) == 0)
        #expect(await logHolds("gone", of: "ana", keys: keys))
        await ana1.engine.setActive(true)
        await ana1.engine.readHistory()
        try await eventually("the deletion went up again") { await deletions(of: "ana", keys: keys) == 1 }
        // The restored log's floor is learned again: a trim there sends it up once more.
        try await eventually("the restored log's floor is learned again") {
            let now = await floor()
            return now == nil || now == Data("0".utf8)
        }

        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 restored") { await ana2.texts(in: chat).contains("keep") }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await ana2.texts(in: chat).contains("gone") == false)
        try await eventually("the log forgot it again") { await logHolds("gone", of: "ana", keys: keys) == false }
        await stop(ana1, ana2, ben)
    }

    /// A server before migration 0027 whose forgotten-id budget is spent answers every forget
    /// 507 `history_full`. The deletion still holds on every phone, a new one too (the deletion
    /// record carries it, not the forget), and the refused batch is dropped, so it never holds
    /// back later forgets: an unsend after it still takes its words off the log.
    @Test func aFullForgetBudgetNeverBlocksDeletionsOrLaterForgets() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("keep", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["keep"] }
        let gone = await ben.send("gone", in: chat)
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 has both") { await ana2.texts(in: chat) == ["keep", "gone"] }
        try await eventually("ana1 has both") { await ana1.texts(in: chat) == ["keep", "gone"] }
        let keys = try #require(await ana1.engine.accountDataKeys())
        try await eventually("the log has it") { await logHolds("gone", of: "ana", keys: keys) }

        await server.setForgetFull(true)
        await ana1.engine.deleteLocally(messageID: gone, conversationID: chat)
        try await eventually("gone on ana2") { await ana2.texts(in: chat) == ["keep"] }
        try await eventually("forgets were refused") { await server.count("POST /v1/history/forget") > 0 }
        try await eventually("nothing waits to be forgotten") {
            let store = await ana1.engine.store
            return ((try? await store?.read { db in try db.int("SELECT count(*) FROM history_forget") }) ?? nil) == 0
        }
        #expect(await logHolds("gone", of: "ana", keys: keys))
        let ana3 = try await phone(of: ana1, name: "ana")
        try await eventually("ana3 restored") { await ana3.texts(in: chat) == ["keep"] }

        // The budget works again: a later unsend is not held back behind the refused batch.
        await server.setForgetFull(false)
        let oops = await ana1.send("oops", in: chat)
        try await eventually("the log has oops") { await logHolds("oops", of: "ana", keys: keys) }
        try await ana1.engine.unsend(messageID: oops, conversationID: chat)
        try await eventually("the unsend's words left the log") { await logHolds("oops", of: "ana", keys: keys) == false }
        await stop(ana1, ana2, ana3, ben)
    }

    /// A phone away when the delete happened (however long: the deletion is in the log, not in
    /// the queue) follows once it is back. What it uploads before it reads the log (its old copy,
    /// as a snapshot) is refused by the server, which does not store a forgotten id again, so a
    /// new phone cannot get it back.
    @Test func aPhoneAwayDuringTheDeleteFollowsAndCannotBringItBack() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("keep", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["keep"] }
        let gone = await ben.send("gone", in: chat)
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 has both") { await ana2.texts(in: chat) == ["keep", "gone"] }
        try await eventually("ana1 has both") { await ana1.texts(in: chat) == ["keep", "gone"] }
        let keys = try #require(await ana1.engine.accountDataKeys())

        // Away: closed, with a read or upload it had begun ended, so nothing of it reads the
        // deletion before it is back.
        try await ana2.engine.closeForTest()
        await ana1.engine.deleteLocally(messageID: gone, conversationID: chat)
        try await eventually("the log forgot it") { await logHolds("gone", of: "ana", keys: keys) == false }
        try await eventually("the deletion is in the log") { await deletions(of: "ana", keys: keys) == 1 }
        #expect(await ana2.texts(in: chat) == ["keep", "gone"])

        // Its old copy goes up again before it reads the log: refused while the server remembers
        // the forgotten id.
        let store = try #require(await ana2.engine.store)
        @Sendable func seed() async throws {
            _ = try await store.write { db in
                try db.execute(sql: "INSERT OR IGNORE INTO history_seed (message_id) SELECT id FROM message WHERE seq IS NOT NULL")
            }
        }
        try await seed()
        await ana2.engine.flushHistory()
        #expect(await logHolds("gone", of: "ana", keys: keys) == false)
        // Past the server's memory of it (90 days, or not kept at the bound): stored again, and
        // the phone that sent it forgets it once it reads the deletion. The phone that deleted it
        // forgets it too as soon as it reads the log (the server tells it of the upload): its
        // reads wait while the stored copy is checked.
        let reads = "GET /v1/history/records"
        await server.hold(reads, of: "ana")
        await server.expireForgotten("ana")
        try await seed()
        await ana2.engine.flushHistory()
        #expect(await logHolds("gone", of: "ana", keys: keys))
        await server.release(reads)
        try await online(ana2)
        try await eventually("ana2 follows") { await ana2.texts(in: chat) == ["keep"] }
        try await eventually("the late copy is forgotten") { await logHolds("gone", of: "ana", keys: keys) == false }

        let ana3 = try await phone(of: ana1, name: "ana")
        try await eventually("ana3 restored") { await ana3.texts(in: chat) == ["keep"] }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await ana3.texts(in: chat) == ["keep"])
        await stop(ana1, ana2, ana3, ben)
    }

    /// A flush asked while another one waits on the server returns only once a pass that began
    /// after it ended: what was waiting when it was asked is on the server, not still on its way.
    /// (It returned at once before: Sign Out then read as left over what that pass was sending.)
    @Test func aFlushAskedDuringAnotherReturnsOnlyOnceItsOwnPassSent() async throws {
        let ana = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana, with: "ben")
        _ = await ana.send("one", in: chat)
        _ = await ana.send("two", in: chat)
        let keys = try #require(await ana.engine.accountDataKeys())
        try await eventually("the log has one") { await logHolds("one", of: "ana", keys: keys) }
        try await eventually("the log has two") { await logHolds("two", of: "ana", keys: keys) }
        // Closed, with its own work ended: the only flushes are the two below, and no read runs.
        try await ana.engine.closeForTest()
        let store = try #require(await ana.engine.store)
        @Sendable func seed(_ body: String) async throws {
            _ = try await store.write { db in
                try db.execute(sql: "INSERT OR IGNORE INTO history_seed (message_id) SELECT id FROM message WHERE body = ?", arguments: [body])
            }
        }
        @Sendable func waiting() async -> Int {
            Int((try? await store.read { db in
                try db.int("SELECT (SELECT count(*) FROM history_seed) + (SELECT count(*) FROM history_out)")
            }) ?? -1)
        }

        // A pass held on its upload.
        #expect(await ana.engine.historyFlushWaiters.isEmpty)
        await server.hold("/v1/history/records", of: "ana")
        try await seed("one")
        let first = Task { await ana.engine.flushHistory() }
        try await eventually("the pass waits on the server") { await server.waitingCount("/v1/history/records") == 1 }
        // Asked meanwhile: what waits is read the moment the call returns.
        try await seed("two")
        let second = Task { () -> Int in
            await ana.engine.flushHistory()
            return await waiting()
        }
        try await eventually("the second call waits for its pass") { await ana.engine.historyFlushWaiters.count == 1 }
        await server.release("/v1/history/records")
        #expect(await second.value == 0)
        await first.value
        await stop(ana, ben)
    }

    /// Sign Out while a history upload hangs: it still goes on after `messagesSignOutFlushWait`.
    /// Its flush joins the pass that hangs (`flushHistory` waits for its own pass), and the wait
    /// for the flush ends at the deadline, not with the flush.
    @Test func aSignOutNeverHangsOnARunningHistoryUpload() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("hi", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["hi"] }
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 has it") { await ana2.texts(in: chat) == ["hi"] }
        let store = try #require(await ana2.engine.store)
        await server.hold("/v1/history/records", of: "ana")
        _ = try await store.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO history_seed (message_id) SELECT id FROM message WHERE seq IS NOT NULL")
        }
        let running = Task { await ana2.engine.flushHistory() }
        try await eventually("an upload hangs") {
            let flushing = await ana2.engine.historyFlushing
            let held = await server.waitingCount("/v1/history/records")
            return flushing && held > 0
        }
        // Watched from outside, so a Sign Out that hangs fails here instead of holding the test.
        let ended = Flag()
        let leaving = Task {
            do { try await ana2.engine.signOut() } catch { Issue.record(error) }
            ended.set()
        }
        let bounded = (try? await eventually("Sign Out ended", seconds: 5) { ended.isSet }) != nil
        await server.release("/v1/history/records")
        #expect(bounded, "the flush is bounded (3 s)")
        await leaving.value
        try await eventually("signed out") { await ana2.probe.account == .signedOut }
        await running.value
        await ana2.engine.retryPendingSignOut()
        try await eventually("the sign-out completed") {
            let pending = try? await ana2.engine.readPendingSignOutIDs()
            return pending?.isEmpty == true
        }
        await stop(ana1, ana2, ben)
    }

    private final class SeedFailureCounter: Sendable {
        private let count = Mutex(0)
        var value: Int { count.withLock { $0 } }
        func increment() { count.withLock { $0 += 1 } }
    }

    private struct UnseededSignOutSetup: Sendable {
        let ana1: TestDevice
        let ben: TestDevice
        let ana2: TestDevice
        let chat: String
        let keys: AccountData.Keys
        let account: ID16
        let accountKey: AccountKey
        let directory: URL
        let seedFailures: SeedFailureCounter
    }

    /// Sets up `ana1`, `ben`, their DM, and `ana2` on a persistent temp folder with `"unseeded"`
    /// present only on `ana2` (ana's server log dropped, the row queued in `history_seed`, and a
    /// temp SQLite trigger failing every `DELETE` on `history_seed`).
    private func makeUnseededSignOutSetup() async throws -> UnseededSignOutSetup {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("unseeded", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["unseeded"] }
        let keys = try #require(await ana1.engine.accountDataKeys())
        let account = try #require(ID16(uuidString: await ana1.accountID))
        let accountKey = try #require(try ana1.secrets.accountKey(account))

        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-seed-signout-\(UUID().uuidString)")
        var keepDirectory = false
        defer { if !keepDirectory { try? FileManager.default.removeItem(at: directory) } }
        let secrets = InMemorySecretStore()
        try secrets.store(accountKey, account: account)
        let ana2 = await device(secrets, directory: directory)
        try await ana2.engine.signInForDevelopment(name: "ana")
        try await eventually("ana2 ready") { await ana2.probe.account.isReady }
        try await online(ana2)
        try await eventually("ana2 has the message") { await ana2.texts(in: chat) == ["unseeded"] }

        // Stop ana1 and ben from writing to ana's log, then drop the log so the message only
        // exists on ana2 as if it came before the log existed.
        try await eventually("in the log") {
            let logged = await logHolds("unseeded", of: "ana", keys: keys)
            let count = await server.historyCount("ana")
            let a1 = await unsent(ana1), a2 = await unsent(ana2)
            let f1 = await ana1.engine.historyFlushing, f2 = await ana2.engine.historyFlushing
            return logged && count >= 1 && a1 == 0 && a2 == 0 && !f1 && !f2
        }
        await ana1.engine.setActive(false)
        await ben.engine.setActive(false)
        await server.dropHistory("ana")
        #expect(await logHolds("unseeded", of: "ana", keys: keys) == false)

        // Queue the message for seeding and fail its seed delete atomically, so no flush can seed
        // it before Sign Out runs.
        let store = try #require(await ana2.engine.store)
        let seedFailures = SeedFailureCounter()
        let seeded = try await store.write { db -> Int64 in
            db.add(function: DatabaseFunction("plain_test_seed_fails", argumentCount: 0) { _ -> (any DatabaseValueConvertible)? in
                seedFailures.increment()
                throw DatabaseError(resultCode: SQLITE_ABORT)
            })
            try db.execute(sql: "INSERT OR IGNORE INTO history_seed (message_id) SELECT id FROM message WHERE seq IS NOT NULL")
            try db.execute(
                sql: "CREATE TEMP TRIGGER fail_seed BEFORE DELETE ON main.history_seed BEGIN SELECT plain_test_seed_fails(); END"
            )
            return try db.int(
                "SELECT count(*) FROM history_seed WHERE message_id IN (SELECT id FROM message WHERE body = ?)",
                ["unseeded"]
            ) ?? 0
        }
        #expect(seeded == 1)

        keepDirectory = true
        return UnseededSignOutSetup(
            ana1: ana1, ben: ben, ana2: ana2, chat: chat, keys: keys,
            account: account, accountKey: accountKey, directory: directory, seedFailures: seedFailures
        )
    }

    /// A message stored before the history log existed must not be lost if seeding it fails during
    /// Sign Out: if Sign Out erases local messages after `seedHistory` fails quietly and
    /// `accountDataLeftovers` skips `history_seed`, those messages never reach the log and vanish
    /// on every new phone.
    @Test func aFailedSeedWriteAtSignOutNeverLosesUnseededMessages() async throws {
        let setup = try await makeUnseededSignOutSetup()
        defer { try? FileManager.default.removeItem(at: setup.directory) }
        let ana1 = setup.ana1, ben = setup.ben, ana2 = setup.ana2
        let chat = setup.chat, keys = setup.keys, account = setup.account, accountKey = setup.accountKey

        var signOutError: (any Error)?
        do { try await ana2.engine.signOut() } catch { signOutError = error }
        #expect(setup.seedFailures.value >= 1, "the injected seed failure never fired: this run proves nothing")
        if let openStore = await ana2.engine.store {
            try? await openStore.write { db in
                try db.execute(sql: "DROP TRIGGER IF EXISTS temp.fail_seed")
            }
        }

        if await ana2.engine.session != nil {
            if await ana2.engine.signOutQuarantined {
                let openStore = await ana2.engine.store
                let kept = (try? await openStore?.read { db in
                    try db.int("SELECT count(*) FROM message WHERE body = ?", ["unseeded"]) ?? 0
                }) ?? 0
                #expect(kept > 0, "Sign Out deferred but lost the message")
                await ana2.engine.setActive(true)
            } else {
                #expect(signOutError != nil, "Sign Out stayed signed in without reporting an error")
                #expect(await ana2.texts(in: chat).contains("unseeded"), "Sign Out stopped but lost the message")
                await ana2.engine.flushHistory(evenIfStopped: true)
            }
            try await eventually("the message reaches the log") { await logHolds("unseeded", of: "ana", keys: keys) }
        } else {
            #expect(signOutError == nil, "Sign Out erased the session after reporting an error: \(String(describing: signOutError))")
            try await eventually("signed out") { await ana2.probe.account == .signedOut }
            if (try? ana2.secrets.accountKey(account)) == nil {
                try ana2.secrets.store(accountKey, account: account)
            }
            try await ana2.engine.signInForDevelopment(name: "ana")
            try await eventually("ana2 ready again") { await ana2.probe.account.isReady }
            try await online(ana2)
            await ana2.engine.flushHistory()
            try await eventually("the unseeded message reaches the log after the next sign-in", seconds: 30) {
                await logHolds("unseeded", of: "ana", keys: keys)
            }
        }

        #expect(await logHolds("unseeded", of: "ana", keys: keys), "an unseeded message was lost at Sign Out")
        await stop(ana1, ana2, ben)
    }

    /// Unseeded rows kept in a sign-out's leftovers stay bound to the account that signed out:
    /// when another account signs in on the same phone before uploads work again, the pending
    /// sign-out sends those sealed rows only to the first account's log and never to the new
    /// account's log.
    @Test func keptSeedRowsNeverReachAnotherAccountOnThePhone() async throws {
        let setup = try await makeUnseededSignOutSetup()
        defer { try? FileManager.default.removeItem(at: setup.directory) }
        let ana1 = setup.ana1, ben = setup.ben, ana2 = setup.ana2
        let keys = setup.keys

        await server.refuse("POST /v1/history/records", times: 1_000_000, status: 503, code: "unavailable")
        try await ana2.engine.signOut()
        #expect(setup.seedFailures.value >= 1, "the injected seed failure never fired: this run proves nothing")
        try await eventually("signed out") { await ana2.probe.account == .signedOut }
        if let openStore = await ana2.engine.store {
            try? await openStore.write { db in
                try db.execute(sql: "DROP TRIGGER IF EXISTS temp.fail_seed")
            }
        }

        let pending = try await ana2.engine.readPendingSignOutIDs()
        #expect(!pending.isEmpty)
        let signOutID = try #require(pending.first)
        let leftovers = try #require(try await ana2.engine.readLeftovers(signOutID))
        #expect(leftovers.records.count >= 1)

        try await ana2.signUp(name: "cat", handle: "cat")
        try await online(ana2)

        await server.refuse("POST /v1/history/records", times: 0, status: 503, code: "unavailable")
        let catChat = try await dm(ana2, with: "ben")
        _ = await ana2.send("from cat", in: catChat)
        try await eventually("cat's log has its own message") { await server.historyCount("cat") >= 1 }
        await ana2.engine.retryPendingSignOut()
        try await eventually("pending sign-out completed") {
            (try? await ana2.engine.readPendingSignOutIDs())?.isEmpty == true
        }

        #expect(await logHolds("unseeded", of: "ana", keys: keys))
        let anaRecordIDs = Set(await logRecordIDs("unseeded", of: "ana", keys: keys))
        #expect(!anaRecordIDs.isEmpty)
        let catRecords = await server.history["cat"] ?? []
        #expect(!catRecords.isEmpty)
        #expect(catRecords.allSatisfy { !anaRecordIDs.contains($0.id) })
        let catKeys = try #require(await ana2.engine.accountDataKeys())
        #expect(await logHolds("unseeded", of: "cat", keys: catKeys) == false)
        await stop(ana1, ana2, ben)
    }

    /// When an account signs back in on the same phone after Sign Out kept unseeded rows as
    /// leftovers, the pending sign-out uploads the unseeded message to the account's log exactly
    /// once and the returning phone restores it in the chat.
    @Test func keptSeedRowsGoUpOnceWhenTheAccountSignsBackIn() async throws {
        let setup = try await makeUnseededSignOutSetup()
        defer { try? FileManager.default.removeItem(at: setup.directory) }
        let ana1 = setup.ana1, ben = setup.ben, ana2 = setup.ana2
        let chat = setup.chat, keys = setup.keys, account = setup.account, accountKey = setup.accountKey

        await server.refuse("POST /v1/history/records", times: 1_000_000, status: 503, code: "unavailable")
        try await ana2.engine.signOut()
        #expect(setup.seedFailures.value >= 1, "the injected seed failure never fired: this run proves nothing")
        try await eventually("signed out") { await ana2.probe.account == .signedOut }
        if let openStore = await ana2.engine.store {
            try? await openStore.write { db in
                try db.execute(sql: "DROP TRIGGER IF EXISTS temp.fail_seed")
            }
        }

        let pending = try await ana2.engine.readPendingSignOutIDs()
        #expect(!pending.isEmpty)
        let signOutID = try #require(pending.first)
        let signOutToken = Base64URL.encode(try #require(try ana2.secrets.read(.signOutToken(signOutID))))
        let leftovers = try #require(try await ana2.engine.readLeftovers(signOutID))
        #expect(leftovers.records.count >= 1)

        if (try? ana2.secrets.accountKey(account)) == nil {
            try ana2.secrets.store(accountKey, account: account)
        }
        try await ana2.engine.signInForDevelopment(name: "ana")
        try await eventually("ana2 ready again") { await ana2.probe.account.isReady }
        try await online(ana2)
        let newSessionToken = try #require(await ana2.engine.token)

        await server.refuse("POST /v1/history/records", times: 0, status: 503, code: "unavailable")
        await ana2.engine.retryPendingSignOut()
        try await eventually("pending sign-out completed") {
            (try? await ana2.engine.readPendingSignOutIDs())?.isEmpty == true
        }
        await ana2.engine.flushHistory()

        try await eventually("ana's log holds unseeded once") {
            await logCount("unseeded", of: "ana", keys: keys) == 1
        }
        let recordIDs = await logRecordIDs("unseeded", of: "ana", keys: keys)
        #expect(!recordIDs.isEmpty)
        let uploaders = await server.historyUploader
        for id in recordIDs {
            #expect(uploaders[id] == signOutToken)
            #expect(uploaders[id] != newSessionToken)
        }
        await ana2.engine.readHistory()
        try await eventually("ana2 shows unseeded in the chat again") {
            await ana2.texts(in: chat) == ["unseeded"]
        }
        await stop(ana1, ana2, ben)
    }

    /// When the account is deleted from another phone before a pending sign-out can upload its
    /// kept `history_seed` leftovers, retrying the pending sign-out clears the pending entry and
    /// removes its leftover file on disk, and the deleted account's server log never gets the
    /// unseeded message back.
    @Test func deletingTheAccountRemovesKeptSeedRows() async throws {
        let setup = try await makeUnseededSignOutSetup()
        defer { try? FileManager.default.removeItem(at: setup.directory) }
        let ana1 = setup.ana1, ben = setup.ben, ana2 = setup.ana2
        let keys = setup.keys
        let directory = setup.directory

        await server.refuse("POST /v1/history/records", times: 1_000_000, status: 503, code: "unavailable")
        try await ana2.engine.signOut()
        #expect(setup.seedFailures.value >= 1, "the injected seed failure never fired: this run proves nothing")
        try await eventually("signed out") { await ana2.probe.account == .signedOut }
        let leaving = await ana2.engine.leavingTask
        await leaving?.value

        let pending = try await ana2.engine.readPendingSignOutIDs()
        #expect(!pending.isEmpty)
        let signOutID = try #require(pending.first)
        let leftovers = try #require(try await ana2.engine.readLeftovers(signOutID))
        #expect(leftovers.records.count >= 1)

        // Bring ana1 back online (the setup deactivated it) and delete the account from there.
        try await online(ana1)
        try await ana1.engine.deleteAccount()

        await server.refuse("POST /v1/history/records", times: 0, status: 503, code: "unavailable")
        await ana2.engine.retryPendingSignOut()

        try await eventually("pending sign-out list and leftover files are cleared") {
            let pendingEmpty = (try? await ana2.engine.readPendingSignOutIDs())?.isEmpty == true
            let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
            let noLeftoverFiles = names.map { list in
                !list.contains { $0.hasPrefix("signout-") && $0.hasSuffix(".json") }
            } ?? !FileManager.default.fileExists(atPath: directory.path)
            return pendingEmpty && noLeftoverFiles
        }
        #expect(await logHolds("unseeded", of: "ana", keys: keys) == false)
        await stop(ana1, ana2, ben)
    }

    /// When reading `history_seed` fails during Sign Out, Sign Out defers instead of erasing:
    /// the local store stays intact with the unseeded message and the phone stays quarantined in
    /// `.loading` rather than `.signedOut`. Once `history_seed` is readable again, foreground
    /// activation retries the deferred Sign Out, finishes signing out, and uploads the unseeded
    /// message to the account's log.
    @Test func aFailedSeedReadAtSignOutDefersAndKeepsTheRows() async throws {
        let setup = try await makeUnseededSignOutSetup()
        defer { try? FileManager.default.removeItem(at: setup.directory) }
        let ana1 = setup.ana1, ben = setup.ben, ana2 = setup.ana2
        let keys = setup.keys

        // Drop the delete trigger and rename `history_seed` in one write so both `seedHistory`
        // and `accountDataLeftovers` fail when reading `history_seed`.
        let store = try #require(await ana2.engine.store)
        try await store.write { db in
            try db.execute(sql: "DROP TRIGGER IF EXISTS temp.fail_seed")
            try db.execute(sql: "ALTER TABLE history_seed RENAME TO history_seed_held")
        }

        var signOutError: (any Error)?
        do { try await ana2.engine.signOut() } catch { signOutError = error }

        #expect(signOutError == nil, "deferred Sign Out threw an unexpected error: \(String(describing: signOutError))")
        let openStore = try #require(await ana2.engine.store)
        let kept = try await openStore.read { db in
            try db.int("SELECT count(*) FROM message WHERE body = ?", ["unseeded"]) ?? 0
        }
        #expect(kept == 1)
        #expect(await ana2.engine.signOutQuarantined == true)
        #expect(await ana2.engine.accountState == .loading)
        try await eventually("ana2 shows loading while Sign Out is deferred") {
            await ana2.probe.account == .loading
        }
        #expect(await ana2.probe.account != .signedOut)

        try await openStore.write { db in
            try db.execute(sql: "ALTER TABLE history_seed_held RENAME TO history_seed")
        }
        // Foreground activation (`setActive(true)`) reconciles with `finishPendingSignOut: true`
        // and retries the remembered deferred explicit Sign Out via `finishPendingSignOutIntent()`.
        await ana2.engine.setActive(true)

        try await eventually("ana2 shows signed out") {
            let engineState = await ana2.engine.accountState
            let probeState = await ana2.probe.account
            return engineState == .signedOut && probeState == .signedOut
        }
        try await eventually("ana's log holds unseeded") {
            await logHolds("unseeded", of: "ana", keys: keys)
        }
        let leaving = await ana2.engine.leavingTask
        await leaving?.value
        try await eventually("pending sign-out completed") {
            (try? await ana2.engine.readPendingSignOutIDs())?.isEmpty == true
        }
        await stop(ana1, ana2, ben)
    }

    /// Sign-out leftovers with 100 largest-bucket history records exceed the server's 4 MiB upload
    /// body limit if sent in one request; `flushLeftovers` splits them into batches the server
    /// accepts so none are dropped.
    @Test func largeLeftoversGoUpInBatchesTheServerTakes() async throws {
        let ana = try await signUp("ana")
        let account = try #require(ID16(uuidString: await ana.accountID))
        let accountKey = try #require(try ana.secrets.accountKey(account))
        let token = try #require(await ana.engine.token)
        let keys = try #require(await ana.engine.accountDataKeys())

        let conversation = ID16.random()
        let largeJSON = Data(("{\"body\":\"" + String(repeating: "x", count: 20_000) + "\"}").utf8)
        var left = MessagesEngine.SignOutLeftovers(account: account.uuidString)
        left.accountKey = accountKey.publicKey.raw
        var expectedIDs = Set<Data>()
        for i in 0..<100 {
            let record = HistoryRecord.snapshot(.init(
                conversation: conversation, seq: UInt64(i + 1), at: 1_796_000_000_000,
                author: account, client: .random(), json: largeJSON
            ))
            let sealed = try keys.sealRecord(record)
            #expect(sealed.blob.count == AccountData.historyMaxBlobBytes)
            left.records.append(.init(id: sealed.id, blob: sealed.blob))
            expectedIDs.insert(sealed.id)
        }
        #expect(expectedIDs.count == 100)

        let postsBefore = await server.count("POST /v1/history/records")
        let sent = await ana.engine.flushLeftovers(&left, token: token)
        let postsAfter = await server.count("POST /v1/history/records")

        #expect(sent)
        #expect(left.records.isEmpty)
        let storedIDs = Set((await server.history["ana"] ?? []).map { $0.id })
        #expect(expectedIDs.isSubset(of: storedIDs))
        #expect(postsAfter - postsBefore >= 2)
        await stop(ana)
    }

    /// When the phone cannot write the sign-out leftovers file (for example on a full disk),
    /// Sign Out must stop before committing a pending sign-out token or erasing local messages;
    /// otherwise any unseeded history that failed to upload during Sign Out is deleted locally
    /// with no leftovers file and lost permanently.
    @Test func aLeftoversFileThatCannotBeWrittenStopsSignOut() async throws {
        let setup = try await makeUnseededSignOutSetup()
        defer { try? FileManager.default.removeItem(at: setup.directory) }
        let ana1 = setup.ana1, ben = setup.ben, ana2 = setup.ana2
        let keys = setup.keys

        await ana2.engine.setLeftoversWriteFailuresRemaining(1_000)
        await server.refuse("POST /v1/history/records", times: 1_000_000, status: 503, code: "unavailable")

        var signOutError: (any Error)?
        do { try await ana2.engine.signOut() } catch { signOutError = error }
        #expect(setup.seedFailures.value >= 1, "the injected seed failure never fired: this run proves nothing")

        #expect(await ana2.engine.session != nil, "Sign Out erased the session even though leftovers could not be written")
        let pending = try await ana2.engine.readPendingSignOutIDs()
        #expect(pending.isEmpty, "Sign Out committed a pending sign-out even though leftovers could not be written")
        let quarantined = await ana2.engine.signOutQuarantined
        #expect(signOutError != nil || quarantined, "Sign Out neither reported an error nor quarantined after failing to write leftovers")

        let openStore = try #require(await ana2.engine.store)
        let kept = try await openStore.read { db in
            try db.int("SELECT count(*) FROM message WHERE body = ?", ["unseeded"]) ?? 0
        }
        #expect(kept > 0, "Sign Out lost the unseeded message when leftovers could not be written")

        await ana2.engine.setLeftoversWriteFailuresRemaining(0)
        try await openStore.write { db in
            try db.execute(sql: "DROP TRIGGER IF EXISTS temp.fail_seed")
        }
        await server.refuse("POST /v1/history/records", times: 0, status: 503, code: "unavailable")
        if quarantined {
            await ana2.engine.setActive(true)
        } else {
            await ana2.engine.flushHistory(evenIfStopped: true)
        }
        try await eventually("the unseeded message reaches the log", seconds: 30) {
            await logHolds("unseeded", of: "ana", keys: keys)
        }
        await stop(ana1, ana2, ben)
    }

    /// If the phone stops or the Keychain refuses to commit the pending sign-out token after
    /// leftovers are captured, the next launch must not lose unseeded messages: either the phone
    /// stays signed in with the message still in its local store, or it is signed out with a
    /// pending sign-out whose leftovers file still holds the record so retrying uploads it.
    @Test func aStopBetweenTheLeftoversAndTheTokenLosesNothing() async throws {
        let setup = try await makeUnseededSignOutSetup()
        defer { try? FileManager.default.removeItem(at: setup.directory) }
        let ana1 = setup.ana1, ben = setup.ben, ana2 = setup.ana2
        let keys = setup.keys
        let rawSession = try #require(try ana2.secrets.read(.session))
        let sessionTokenID = try #require(AccountLifecycle.tokenID(of: rawSession))

        await server.refuse("POST /v1/history/records", times: 1_000_000, status: 503, code: "unavailable")
        ana2.secrets.refusesWrite = { item in
            if case .signOutToken = item { true } else { false }
        }
        try? await ana2.engine.signOut()
        #expect(setup.seedFailures.value >= 1, "the injected seed failure never fired: this run proves nothing")
        ana2.secrets.refusesWrite = nil
        let leaving = await ana2.engine.leavingTask
        await leaving?.value
        let savedLeftovers = try #require(try await ana2.engine.readLeftovers(sessionTokenID))
        #expect(savedLeftovers.records.count >= 1, "leftovers file was not written before the pending sign-out token commit failed")
        if let openStore = await ana2.engine.store {
            try? await openStore.write { db in
                try db.execute(sql: "DROP TRIGGER IF EXISTS temp.fail_seed")
            }
        }

        // Simulate the next launch on the same directory and Keychain.
        try await ana2.engine.closeForTest()
        await ana2.probe.stop()
        await ana2.engine.closeStore()

        let relaunched = await device(ana2.secrets, directory: setup.directory)
        await relaunched.engine.boot()
        await relaunched.engine.checkEndedAccount()

        if await relaunched.engine.session != nil {
            let openStore = try #require(await relaunched.engine.store)
            let kept = try await openStore.read { db in
                try db.int("SELECT count(*) FROM message WHERE body = ?", ["unseeded"]) ?? 0
            }
            #expect(kept > 0, "relaunch kept the session but lost the unseeded message")
            await server.refuse("POST /v1/history/records", times: 0, status: 503, code: "unavailable")
            await relaunched.engine.flushHistory(evenIfStopped: true)
            try await eventually("the unseeded message reaches the log", seconds: 30) {
                await logHolds("unseeded", of: "ana", keys: keys)
            }
        } else {
            let pending = try await relaunched.engine.readPendingSignOutIDs()
            #expect(!pending.isEmpty, "Sign Out erased the session without keeping a pending sign-out")
            let signOutID = try #require(pending.first)
            let leftovers = try #require(try await relaunched.engine.readLeftovers(signOutID))
            #expect(leftovers.records.count >= 1, "pending sign-out leftovers lost the unseeded record")
            await server.refuse("POST /v1/history/records", times: 0, status: 503, code: "unavailable")
            await relaunched.engine.retryPendingSignOut()
            try await eventually("pending sign-out completed", seconds: 30) {
                (try? await relaunched.engine.readPendingSignOutIDs())?.isEmpty == true
            }
        }

        #expect(await logHolds("unseeded", of: "ana", keys: keys))
        await stop(ana1, relaunched, ben)
    }

    /// A leftovers file left behind by a crashed earlier Sign Out must never push old settings
    /// over newer ones when the session later signs out with nothing left to send.
    @Test func aStaleLeftoversFileNeverSendsOldSettings() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-stale-leftovers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let ana = await device(directory: directory)
        try await ana.signUp(name: "ana", handle: "ana")
        try await online(ana)
        let ben = try await signUp("ben")
        let chat = try await dm(ana, with: "ben")
        _ = await ana.send("hello", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["hello"] }
        try await eventually("delivered") { await ana.item("hello", in: chat)?.delivery == .delivered }
        await ben.engine.setActive(false)

        let keys = try #require(await ana.engine.accountDataKeys())
        let account = try #require(ID16(uuidString: await ana.accountID))
        let accountKey = try #require(try ana.secrets.accountKey(account))

        await ana.engine.flushHistory()
        try await eventually("history uploaded") {
            let logged = await logHolds("hello", of: "ana", keys: keys)
            let left = await unsent(ana)
            let flushing = await ana.engine.historyFlushing
            return logged && left == 0 && !flushing
        }
        #expect(try await ana.engine.readPendingSettings().isEmpty)

        let rawSession = try #require(try ana.secrets.read(.session))
        let sessionTokenID = try #require(AccountLifecycle.tokenID(of: rawSession))
        var stale = MessagesEngine.SignOutLeftovers(account: account.uuidString)
        stale.accountKey = accountKey.publicKey.raw
        stale.settings = [.pin(chat, true)]
        let orphanURL = directory.appending(path: "signout-\(sessionTokenID.hex).json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(stale).write(to: orphanURL, options: [.atomic])
        #expect(try await ana.engine.readLeftovers(sessionTokenID)?.settings == [.pin(chat, true)])

        // A newer, opposite choice reaches the server the normal way before Sign Out.
        await ana.engine.setPinned(false, conversationID: chat)
        await ana.engine.syncSettings()
        try await eventually("unpin reached the server") {
            let pendingEmpty = (try? await ana.engine.readPendingSettings().isEmpty) == true
            guard pendingEmpty, let blob = await server.settings["ana"]?.blob,
                  case .plaintext(let json) = keys.openSettings(blob)
            else { return false }
            let pins = (MessagesEngine.settingsJSON(json)["pins"] as? [String]) ?? []
            return !pins.contains(chat)
        }
        #expect(try await ana.engine.readPendingSettings().isEmpty)

        let settingsWritesBefore = await server.requests(forAccount: "ana").filter { $0 == "PUT /v1/account/settings" }.count

        // Run the live-session leftovers sender on the stale file before Sign Out.
        await ana.engine.flushHistory()
        try await eventually("live history flush settled") {
            let flushing = await ana.engine.historyFlushing
            let flushingLeftovers = await ana.engine.flushingSessionLeftovers
            return !flushing && !flushingLeftovers
        }

        try await ana.engine.signOut()
        try await eventually("signed out", seconds: 30) { await ana.probe.account == .signedOut }
        let leaving = await ana.engine.leavingTask
        await leaving?.value
        await ana.engine.retryPendingSignOut()
        try await eventually("pending sign-out completed", seconds: 30) {
            (try? await ana.engine.readPendingSignOutIDs())?.isEmpty == true
        }

        let settingsWritesAfter = await server.requests(forAccount: "ana").filter { $0 == "PUT /v1/account/settings" }.count
        #expect(settingsWritesAfter == settingsWritesBefore, "stale settings from an orphan leftovers file were written to the server")
        let blob = try #require(await server.settings["ana"]?.blob)
        guard case .plaintext(let json) = keys.openSettings(blob) else {
            Issue.record("ana's settings blob on the server could not be opened")
            await stop(ana, ben)
            return
        }
        let record = MessagesEngine.settingsJSON(json)
        let pins = (record["pins"] as? [String]) ?? []
        #expect(!pins.contains(chat), "stale pin from an orphan leftovers file overwrote the account's settings on the server")
        await stop(ana, ben)
    }

    private func makeRecoveryEngine(secrets: InMemorySecretStore, directory: URL) -> MessagesEngine {
        var config = MessagesEngineConfiguration(
            server: .dev,
            directory: directory,
            clientHeader: "ios/1/1",
            secrets: secrets,
            transport: server,
            devAuthSecret: "x"
        )
        config.baseURL = Self.base
        config.accountKeyWait = 0.1
        config.accountKeyPoll = 0.05
        config.enrollRetryDelay = nil
        config.historyUploadDelay = 0.02
        return MessagesEngine(config)
    }

    /// Damaged-ledger recovery on a phone with a deferred, quarantined Sign Out must capture unsent
    /// history (`history_out` / `history_seed`) into the pending sign-out's leftovers before erasing
    /// `messages.sqlite`, so once uploads work again the pending sign-out uploads those rows with
    /// its own token instead of losing them permanently.
    @Test(.timeLimit(.minutes(2)))
    func aDamagedLedgerNeverErasesADeferredSignOutsUnsentHistory() async throws {
        struct RawPendingDeleteRecord: Encodable {
            var account: String
            var wholeVault: Bool
            var localErased: Bool
            var secretsDeleted: Bool
        }
        struct PreEraseState: Sendable {
            var called = false
            var storeExists = false
            var intentExists = false
            var damagedExists = false
            var historyCount = 0
        }

        let setup = try await makeUnseededSignOutSetup()
        defer { try? FileManager.default.removeItem(at: setup.directory) }
        let ana1 = setup.ana1, ben = setup.ben, ana2 = setup.ana2
        let keys = setup.keys, directory = setup.directory
        let secrets = ana2.secrets
        let rawSession = try #require(try secrets.read(.session))
        let signOutTokenID = try #require(AccountLifecycle.tokenID(of: rawSession))
        let signOutToken = Base64URL.encode(rawSession)

        // Defer and quarantine Sign Out by making `history_seed` unreadable, as in
        // `aFailedSeedReadAtSignOutDefersAndKeepsTheRows`.
        let store = try #require(await ana2.engine.store)
        try await store.write { db in
            try db.execute(sql: "DROP TRIGGER IF EXISTS temp.fail_seed")
            try db.execute(sql: "ALTER TABLE history_seed RENAME TO history_seed_held")
        }

        var signOutError: (any Error)?
        do { try await ana2.engine.signOut() } catch { signOutError = error }
        #expect(signOutError == nil, "deferred Sign Out threw an unexpected error: \(String(describing: signOutError))")
        #expect(await ana2.engine.signOutQuarantined == true)
        #expect(await ana2.engine.accountState == .loading)

        let openStore = try #require(await ana2.engine.store)
        let kept = try await openStore.read { db in
            try db.int("SELECT count(*) FROM message WHERE body = ?", ["unseeded"]) ?? 0
        }
        #expect(kept == 1)

        // Refuse history uploads before making `history_seed` readable again so nothing goes up
        // before or during damaged-ledger recovery.
        await server.refuse("POST /v1/history/records", times: 1_000_000, status: 503, code: "unavailable")
        try await openStore.write { db in
            try db.execute(sql: "ALTER TABLE history_seed_held RENAME TO history_seed")
        }
        try await ana2.engine.closeForTest()
        await ana2.probe.stop()
        await ana2.engine.closeStore()

        let pendingDeletesURL = directory.appending(path: "pending-deletes.json")
        let damagedURL = directory.appending(path: "pending-deletes.json.damaged")
        let storeURL = directory.appending(path: "messages.sqlite")
        let pendingSignOutIntentURL = directory.appending(path: "pending-signout-intent")
        let readableAccount = ID16.random()
        let damagedBytes = try JSONEncoder().encode([
            RawPendingDeleteRecord(account: readableAccount.hex, wholeVault: false, localErased: false, secretsDeleted: false),
            RawPendingDeleteRecord(account: "zz", wholeVault: true, localErased: false, secretsDeleted: false),
        ])
        try damagedBytes.write(to: pendingDeletesURL, options: [.atomic])
        #expect(FileManager.default.fileExists(atPath: pendingSignOutIntentURL.path))
        #expect(FileManager.default.fileExists(atPath: storeURL.path))

        // Boots 1 and 2: damaged ledger stays unreadable and the deferred Sign Out must not finish
        // on its own before recovery runs.
        for attempt in 1...2 {
            let boot = makeRecoveryEngine(secrets: secrets, directory: directory)
            await boot.boot()
            let unreadable = await boot.pendingDeletesUnreadable
            let quarantined = await boot.signOutQuarantined
            let hasSession = await boot.session != nil
            let storeStillPresent = FileManager.default.fileExists(atPath: storeURL.path)
            let intentStillPresent = FileManager.default.fileExists(atPath: pendingSignOutIntentURL.path)
            let damagedExists = FileManager.default.fileExists(atPath: damagedURL.path)
            let signOuts = await server.exact("POST /v1/auth/sign-out")
            if !quarantined || !hasSession || !storeStillPresent || !intentStillPresent || signOuts > 0 {
                let message: String = "deferred Sign Out finished by itself before damaged-ledger recovery ran (boot \(attempt)): quarantined=\(quarantined) hasSession=\(hasSession) store=\(storeStillPresent) intent=\(intentStillPresent) signOuts=\(signOuts)"
                Issue.record(Comment(rawValue: message))
            }
            #expect(unreadable == true)
            #expect(!damagedExists)
            try await boot.closeForTest()
        }

        // Boot 3: recovery runs while history uploads are still refused (503).
        let server = self.server
        let preEraseBox = Mutex(PreEraseState())
        let boot3 = makeRecoveryEngine(secrets: secrets, directory: directory)
        await boot3.setLedgerRecoveryBeforeEraseForTest {
            let storeExists = FileManager.default.fileExists(atPath: storeURL.path)
            let intentExists = FileManager.default.fileExists(atPath: pendingSignOutIntentURL.path)
            let damagedExists = FileManager.default.fileExists(atPath: damagedURL.path)
            let historyCount = await server.historyCount("ana")
            preEraseBox.withLock {
                $0.called = true
                $0.storeExists = storeExists
                $0.intentExists = intentExists
                $0.damagedExists = damagedExists
                $0.historyCount = historyCount
            }
        }
        await boot3.boot()

        let preErase = preEraseBox.withLock { $0 }
        if !preErase.called || !preErase.storeExists || !preErase.intentExists {
            let message: String = "deferred Sign Out finished before damaged-ledger recovery erased the store: hookCalled=\(preErase.called) storeExists=\(preErase.storeExists) intentExists=\(preErase.intentExists)"
            Issue.record(Comment(rawValue: message))
        }
        #expect(preErase.damagedExists == true)
        #expect(preErase.historyCount == 0)
        #expect(await boot3.pendingDeletesUnreadable == false)
        #expect(FileManager.default.fileExists(atPath: damagedURL.path))
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
        #expect(try secrets.read(.signOutToken(signOutTokenID)) == rawSession)
        #expect(await logHolds("unseeded", of: "ana", keys: keys) == false)

        // Allow uploads again and let the pending sign-out run.
        await server.refuse("POST /v1/history/records", times: 0, status: 503, code: "unavailable")
        let probe3 = Probe()
        await probe3.attach(boot3)
        await boot3.setActive(true)
        await boot3.retryPendingSignOut()

        try await eventually("unseeded reaches ana's log via pending sign-out", seconds: 30) {
            await logHolds("unseeded", of: "ana", keys: keys)
        }
        let recordIDs = await logRecordIDs("unseeded", of: "ana", keys: keys)
        #expect(!recordIDs.isEmpty)
        let uploaders = await server.historyUploader
        for id in recordIDs {
            #expect(uploaders[id] == signOutToken)
        }
        try await eventually("pending sign-out completed", seconds: 30) {
            let pendingEmpty = (try? await boot3.readPendingSignOutIDs())?.isEmpty == true
            let signOuts = await server.exact("POST /v1/auth/sign-out")
            return pendingEmpty && signOuts == 1
        }

        try await boot3.closeForTest()
        await probe3.stop()
        await stop(ana1, ben)
    }

    /// A confirmed account switch must capture the previous account's unsent history
    /// (`history_seed` and `history_out`) into durable leftovers under the old session's token id
    /// before erasing the old store, so the pending sign-out of the old token later uploads those
    /// records with the old token and never leaks them to the new account's log.
    @Test func aConfirmedSwitchCarriesTheOldAccountsUnsentHistory() async throws {
        let setup = try await makeUnseededSignOutSetup()
        defer { try? FileManager.default.removeItem(at: setup.directory) }
        let ana1 = setup.ana1, ben = setup.ben, ana2 = setup.ana2
        let keys = setup.keys
        let chatID = try #require(ID16(uuidString: setup.chat))

        let cat1 = try await signUp("cat")
        let catAccountID = await cat1.accountID
        let catAccount = try #require(ID16(uuidString: catAccountID))
        let catAccountKey = try #require(try cat1.secrets.accountKey(catAccount))
        await cat1.engine.setActive(false)
        try ana2.secrets.store(catAccountKey, account: catAccount)

        let outText = "unsent-out"
        let nowMs = await ana2.engine.nowMs
        let outSnapshot = HistorySnapshot(
            kind: 0, sentAt: Int64(nowMs), body: outText,
            cardURL: nil, cardTitle: nil, cardCaption: nil, cardAuthor: nil, cardData: nil,
            replyClient: nil, replyAuthor: nil, editCount: 0, editedAt: nil, lastEffectSeq: 0,
            delivered: false, read: false, reactions: [], mentionRanges: nil
        )
        let outRecord = HistoryRecord.snapshot(.init(
            conversation: chatID, seq: 99, at: nowMs,
            author: setup.account, client: .random(), json: try JSONEncoder().encode(outSnapshot)
        ))
        let outPlain = try outRecord.plaintext()
        let outID = keys.recordID(of: outRecord)

        await server.refuse("POST /v1/history/records", times: 1_000_000, status: 503, code: "unavailable")
        let store = try #require(await ana2.engine.store)
        let queued = try await store.write { db -> (seed: Int64, out: Int64) in
            try db.execute(sql: "DROP TRIGGER IF EXISTS temp.fail_seed")
            try db.execute(
                sql: "INSERT OR IGNORE INTO history_out (record_id, record, created_at) VALUES (?, ?, ?)",
                arguments: [outID, outPlain, Int64(nowMs)]
            )
            let seed = try db.int(
                "SELECT count(*) FROM history_seed WHERE message_id IN (SELECT id FROM message WHERE body = ?)",
                ["unseeded"]
            ) ?? 0
            let out = try db.int("SELECT count(*) FROM history_out WHERE record_id = ?", [outID]) ?? 0
            return (seed, out)
        }
        #expect(queued.seed == 1)
        #expect(queued.out == 1)
        #expect(await logHolds("unseeded", of: "ana", keys: keys) == false)
        #expect(await logHolds(outText, of: "ana", keys: keys) == false)

        let oldRaw = try #require(try ana2.secrets.read(.session))
        let oldTokenID = try #require(AccountLifecycle.tokenID(of: oldRaw))
        let oldToken = Base64URL.encode(oldRaw)

        await #expect(throws: MessagesError.differentAccount) {
            try await ana2.engine.signInForDevelopment(name: "cat")
        }
        try await ana2.engine.confirmAccountSwitch()
        let diagLeftovers = try? await ana2.engine.readLeftovers(oldTokenID)
        let diagPending = (try? await ana2.engine.readPendingSignOutIDs()) ?? []
        print("DIAG after confirmAccountSwitch: leftoversExists=\(diagLeftovers != nil) recordCount=\(diagLeftovers?.records.count ?? -1) inPendingSignOuts=\(diagPending.contains(oldTokenID))")
        try await eventually("ana2 is cat and ready", seconds: 30) {
            let ready = await ana2.probe.account.isReady
            let id = await ana2.accountID
            return ready && id == catAccountID
        }
        let catToken = try #require(await ana2.engine.token)
        #expect(catToken != oldToken)

        await server.refuse("POST /v1/history/records", times: 0, status: 503, code: "unavailable")
        await ana2.engine.retryPendingSignOut()
        try await eventually("pending sign-out completed", seconds: 30) {
            (try? await ana2.engine.readPendingSignOutIDs())?.isEmpty == true
        }

        #expect(await logHolds("unseeded", of: "ana", keys: keys), "confirmed account switch lost unseeded history_seed row")
        #expect(await logHolds(outText, of: "ana", keys: keys), "confirmed account switch lost unsent history_out row")
        let unseededIDs = await logRecordIDs("unseeded", of: "ana", keys: keys)
        let outIDs = await logRecordIDs(outText, of: "ana", keys: keys)
        #expect(!unseededIDs.isEmpty)
        #expect(!outIDs.isEmpty)
        let uploaders = await server.historyUploader
        for id in unseededIDs + outIDs {
            #expect(uploaders[id] == oldToken, "record was not uploaded with the old account's token")
            #expect(uploaders[id] != catToken, "record was uploaded with the new account's token")
        }
        let anaRecordIDs = Set(unseededIDs + outIDs)
        let catRecords = await server.history["cat"] ?? []
        #expect(catRecords.allSatisfy { !anaRecordIDs.contains($0.id) })
        let catKeys = try #require(await ana2.engine.accountDataKeys())
        #expect(await logHolds("unseeded", of: "cat", keys: catKeys) == false)
        #expect(await logHolds(outText, of: "cat", keys: catKeys) == false)
        await stop(ana1, ana2, ben, cat1)
    }

    /// When the leftovers file cannot be written during a confirmed account switch, the switch
    /// must abort before erasing the previous account's store: the old account stays signed in
    /// with its unsent messages intact, and once the write fault clears the normal flush uploads
    /// them to the old account's log.
    @Test func aSwitchWhoseLeftoversCannotBeSavedKeepsTheOldAccount() async throws {
        let setup = try await makeUnseededSignOutSetup()
        defer { try? FileManager.default.removeItem(at: setup.directory) }
        let ana1 = setup.ana1, ben = setup.ben, ana2 = setup.ana2
        let keys = setup.keys
        let anaAccountID = await ana1.accountID
        let chatID = try #require(ID16(uuidString: setup.chat))

        let cat1 = try await signUp("cat")
        let catAccountID = await cat1.accountID
        let catAccount = try #require(ID16(uuidString: catAccountID))
        let catAccountKey = try #require(try cat1.secrets.accountKey(catAccount))
        await cat1.engine.setActive(false)
        try ana2.secrets.store(catAccountKey, account: catAccount)

        let outText = "unsent-out"
        let nowMs = await ana2.engine.nowMs
        let outSnapshot = HistorySnapshot(
            kind: 0, sentAt: Int64(nowMs), body: outText,
            cardURL: nil, cardTitle: nil, cardCaption: nil, cardAuthor: nil, cardData: nil,
            replyClient: nil, replyAuthor: nil, editCount: 0, editedAt: nil, lastEffectSeq: 0,
            delivered: false, read: false, reactions: [], mentionRanges: nil
        )
        let outRecord = HistoryRecord.snapshot(.init(
            conversation: chatID, seq: 99, at: nowMs,
            author: setup.account, client: .random(), json: try JSONEncoder().encode(outSnapshot)
        ))
        let outPlain = try outRecord.plaintext()
        let outID = keys.recordID(of: outRecord)

        await server.refuse("POST /v1/history/records", times: 1_000_000, status: 503, code: "unavailable")
        let store = try #require(await ana2.engine.store)
        try await store.write { db in
            try db.execute(sql: "DROP TRIGGER IF EXISTS temp.fail_seed")
            try db.execute(
                sql: "INSERT OR IGNORE INTO history_out (record_id, record, created_at) VALUES (?, ?, ?)",
                arguments: [outID, outPlain, Int64(nowMs)]
            )
        }
        await ana2.engine.setLeftoversWriteFailuresRemaining(1_000)

        await #expect(throws: MessagesError.differentAccount) {
            try await ana2.engine.signInForDevelopment(name: "cat")
        }

        var switchError: (any Error)?
        do {
            try await ana2.engine.confirmAccountSwitch()
        } catch {
            switchError = error
        }
        let sessionAccountID = await ana2.engine.session?.accountID
        #expect(switchError != nil, "confirmAccountSwitch succeeded even though leftovers could not be written")
        #expect(sessionAccountID == anaAccountID, "failed switch did not keep ana's session")
        let openStore = await ana2.engine.store
        let kept = (try? await openStore?.read { db in
            try db.int("SELECT count(*) FROM message WHERE body = ?", ["unseeded"]) ?? 0
        }) ?? 0
        #expect(kept == 1, "failed switch lost unseeded from ana2's store")
        let pending = try await ana2.engine.readPendingSignOutIDs()
        #expect(pending.isEmpty, "failed switch committed a pending sign-out even though leftovers could not be written")

        await ana2.engine.setLeftoversWriteFailuresRemaining(0)
        await server.refuse("POST /v1/history/records", times: 0, status: 503, code: "unavailable")
        if sessionAccountID != anaAccountID || kept == 0 {
            await stop(ana1, ana2, ben, cat1)
            return
        }

        await ana2.engine.flushHistory()
        try await eventually("unseeded reaches ana's log via normal flush", seconds: 30) {
            let seedLogged = await logHolds("unseeded", of: "ana", keys: keys)
            let outLogged = await logHolds(outText, of: "ana", keys: keys)
            return seedLogged && outLogged
        }
        await stop(ana1, ana2, ben, cat1)
    }

    /// If the app stops right after the erase step of a confirmed account switch (after `.erase`
    /// removed the old store and session, before `.writeSession` writes the new account), and
    /// after relaunch the user signs in to another account straight away before any status check
    /// can run, the old token stays pending with its leftovers and still uploads the old account's
    /// unsent history with the old token.
    @Test func aStopRightAfterTheSwitchEraseKeepsTheOldLeftovers() async throws {
        let setup = try await makeUnseededSignOutSetup()
        defer { try? FileManager.default.removeItem(at: setup.directory) }
        let ana1 = setup.ana1, ben = setup.ben, ana2 = setup.ana2
        defer { ana2.secrets.refusesWrite = nil }
        let keys = setup.keys

        let cat1 = try await signUp("cat")
        let catAccountID = await cat1.accountID
        let catAccount = try #require(ID16(uuidString: catAccountID))
        let catAccountKey = try #require(try cat1.secrets.accountKey(catAccount))
        await cat1.engine.setActive(false)
        try ana2.secrets.store(catAccountKey, account: catAccount)

        await server.refuse("POST /v1/history/records", times: 1_000_000, status: 503, code: "unavailable")
        let store = try #require(await ana2.engine.store)
        let queued = try await store.write { db -> Int64 in
            try db.execute(sql: "DROP TRIGGER IF EXISTS temp.fail_seed")
            return try db.int(
                "SELECT count(*) FROM history_seed WHERE message_id IN (SELECT id FROM message WHERE body = ?)",
                ["unseeded"]
            ) ?? 0
        }
        #expect(queued == 1)
        #expect(await logHolds("unseeded", of: "ana", keys: keys) == false)

        let oldRaw = try #require(try ana2.secrets.read(.session))
        let oldTokenID = try #require(AccountLifecycle.tokenID(of: oldRaw))
        let oldToken = Base64URL.encode(oldRaw)

        await #expect(throws: MessagesError.differentAccount) {
            try await ana2.engine.signInForDevelopment(name: "cat")
        }

        // Fail `.writeSession` (the Keychain `.session` write) so the switch stops AFTER `.erase`
        // removed the old store and session, and BEFORE the new account's session is written.
        ana2.secrets.refusesWrite = { item in
            if case .session = item { true } else { false }
        }
        var switchError: (any Error)?
        do { try await ana2.engine.confirmAccountSwitch() } catch { switchError = error }
        ana2.secrets.refusesWrite = nil
        #expect(switchError != nil)

        #expect(await ana2.engine.session == nil)
        #expect(!FileManager.default.fileExists(atPath: setup.directory.appending(path: "messages.sqlite").path))
        #expect(!FileManager.default.fileExists(atPath: setup.directory.appending(path: "session.json").path))
        #expect(try ana2.secrets.read(.session) == nil)
        #expect(try ana2.secrets.read(.signOutToken(oldTokenID)) == oldRaw)
        #expect(try await ana2.engine.readPendingSignOutIDs().contains(oldTokenID))
        #expect(try await ana2.engine.readLeftovers(oldTokenID)?.records.isEmpty == false)

        // Simulate the app stopping and relaunching on the same directory and Keychain.
        try await ana2.engine.closeForTest()
        await ana2.probe.stop()
        await ana2.engine.closeStore()

        // Fail status checks so signing in to another account cannot rely on `GET /v1/account/status`.
        await server.fail("/v1/account/status", times: 1_000_000)

        let relaunched = await device(ana2.secrets, directory: setup.directory)
        await relaunched.engine.boot()
        #expect(await relaunched.engine.session == nil)
        #expect(try await relaunched.engine.readLeftovers(oldTokenID)?.records.isEmpty == false)

        // Sign in to another account straight away before any status check can run.
        try await relaunched.engine.signInForDevelopment(name: "cat")
        try await eventually("relaunched is cat and ready", seconds: 30) {
            let ready = await relaunched.probe.account.isReady
            let id = await relaunched.accountID
            return ready && id == catAccountID
        }
        let catToken = try #require(await relaunched.engine.token)
        #expect(catToken != oldToken)

        await server.refuse("POST /v1/history/records", times: 0, status: 503, code: "unavailable")
        await relaunched.engine.setActive(true)
        await relaunched.engine.retryPendingSignOut()

        try await eventually("unseeded reaches ana's log", seconds: 30) {
            await logHolds("unseeded", of: "ana", keys: keys)
        }
        let unseededIDs = await logRecordIDs("unseeded", of: "ana", keys: keys)
        #expect(!unseededIDs.isEmpty)
        let uploaders = await server.historyUploader
        for id in unseededIDs {
            #expect(uploaders[id] == oldToken, "record was not uploaded with the old account's token")
            #expect(uploaders[id] != catToken, "record was uploaded with the new account's token")
        }
        let catKeys = try #require(await relaunched.engine.accountDataKeys())
        #expect(await logHolds("unseeded", of: "cat", keys: catKeys) == false)
        try await eventually("pending sign-out completed", seconds: 30) {
            let pendingEmpty = (try? await relaunched.engine.readPendingSignOutIDs())?.isEmpty == true
            let signedOut = await server.signOutTokens.contains(oldToken)
            return pendingEmpty && signedOut
        }
        await server.fail("/v1/account/status", times: 0)
        await stop(ana1, relaunched, ben, cat1)
    }

    /// When reading the previous account's key fails transiently during a confirmed switch,
    /// `confirmAccountSwitch()` throws `MessagesError.server(code: "keychain")` and keeps the old
    /// account and its unsent row; once the Keychain read recovers, confirming again completes the
    /// switch and uploads the row to the old account's log with the old token.
    @Test func aSwitchWaitsForAKeyThatCanStillArrive() async throws {
        final class LogCapture: Sendable {
            private let lines = Mutex<[String]>([])
            func append(_ line: String) { lines.withLock { $0.append(line) } }
            func snapshot() -> [String] { lines.withLock { $0 } }
        }
        let capturedLogs = LogCapture()
        MessagesEngine.unsendableLeftoversLog = { line in capturedLogs.append(line) }
        defer { MessagesEngine.unsendableLeftoversLog = nil }

        let setup = try await makeUnseededSignOutSetup()
        defer { try? FileManager.default.removeItem(at: setup.directory) }
        let ana1 = setup.ana1, ben = setup.ben, ana2 = setup.ana2
        defer { ana2.secrets.refusesRead = nil }
        let keys = setup.keys
        let anaAccountID = await ana1.accountID
        let anaAccount = setup.account

        let cat1 = try await signUp("cat")
        let catAccountID = await cat1.accountID
        let catAccount = try #require(ID16(uuidString: catAccountID))
        let catAccountKey = try #require(try cat1.secrets.accountKey(catAccount))
        await cat1.engine.setActive(false)
        try ana2.secrets.store(catAccountKey, account: catAccount)

        await server.refuse("POST /v1/history/records", times: 1_000_000, status: 503, code: "unavailable")
        let store = try #require(await ana2.engine.store)
        let queued = try await store.write { db -> Int64 in
            try db.execute(sql: "DROP TRIGGER IF EXISTS temp.fail_seed")
            return try db.int(
                "SELECT count(*) FROM history_seed WHERE message_id IN (SELECT id FROM message WHERE body = ?)",
                ["unseeded"]
            ) ?? 0
        }
        #expect(queued == 1)
        #expect(await logHolds("unseeded", of: "ana", keys: keys) == false)

        let oldToken = Base64URL.encode(try #require(try ana2.secrets.read(.session)))

        ana2.secrets.refusesRead = { item in
            switch item {
            case .accountKey(anaAccount), .syncedAccountKey(anaAccount, _), .localAccountKey(anaAccount):
                true
            default:
                false
            }
        }

        await #expect(throws: MessagesError.differentAccount) {
            try await ana2.engine.signInForDevelopment(name: "cat")
        }
        await #expect(throws: MessagesError.server(code: "keychain")) {
            try await ana2.engine.confirmAccountSwitch()
        }

        #expect(await ana2.engine.session?.accountID == anaAccountID)
        let openStore = try #require(await ana2.engine.store)
        let kept = try await openStore.read { db in
            try db.int(
                "SELECT count(*) FROM history_seed WHERE message_id IN (SELECT id FROM message WHERE body = ?)",
                ["unseeded"]
            ) ?? 0
        }
        #expect(kept == 1)
        #expect(try await ana2.engine.readPendingSignOutIDs().isEmpty)
        #expect(capturedLogs.snapshot().isEmpty)

        // Clear the Keychain read failure and confirm again: the switch completes and the row
        // reaches ana's log with the old token.
        ana2.secrets.refusesRead = nil
        try await ana2.engine.confirmAccountSwitch()
        try await eventually("ana2 is cat and ready", seconds: 30) {
            let ready = await ana2.probe.account.isReady
            let id = await ana2.accountID
            return ready && id == catAccountID
        }
        let catToken = try #require(await ana2.engine.token)
        #expect(catToken != oldToken)

        await server.refuse("POST /v1/history/records", times: 0, status: 503, code: "unavailable")
        await ana2.engine.retryPendingSignOut()
        try await eventually("pending sign-out completed", seconds: 30) {
            (try? await ana2.engine.readPendingSignOutIDs())?.isEmpty == true
        }

        try await eventually("unseeded reaches ana's log", seconds: 30) {
            await logHolds("unseeded", of: "ana", keys: keys)
        }
        let unseededIDs = await logRecordIDs("unseeded", of: "ana", keys: keys)
        #expect(!unseededIDs.isEmpty)
        let uploaders = await server.historyUploader
        for id in unseededIDs {
            #expect(uploaders[id] == oldToken)
            #expect(uploaders[id] != catToken)
        }
        #expect(capturedLogs.snapshot().isEmpty)
        await stop(ana1, ana2, ben, cat1)
    }

    /// When the previous account's key is absent from the device during a confirmed switch, the
    /// key cannot arrive: `confirmAccountSwitch()` goes ahead without those rows, logs one public
    /// line with `reason=key_absent`, switches cleanly to the new account, and leaks nothing of
    /// the old account into the new account's log.
    @Test func aSwitchGoesOnWhenTheKeyIsGone() async throws {
        final class LogCapture: Sendable {
            private let lines = Mutex<[String]>([])
            func append(_ line: String) { lines.withLock { $0.append(line) } }
            func snapshot() -> [String] { lines.withLock { $0 } }
        }
        let capturedLogs = LogCapture()
        MessagesEngine.unsendableLeftoversLog = { line in capturedLogs.append(line) }
        defer { MessagesEngine.unsendableLeftoversLog = nil }

        let setup = try await makeUnseededSignOutSetup()
        defer { try? FileManager.default.removeItem(at: setup.directory) }
        let ana1 = setup.ana1, ben = setup.ben, ana2 = setup.ana2
        let keys = setup.keys
        let anaAccount = setup.account
        let anaAccountID = await ana1.accountID

        let cat1 = try await signUp("cat")
        let catAccountID = await cat1.accountID
        let catAccount = try #require(ID16(uuidString: catAccountID))
        let catAccountKey = try #require(try cat1.secrets.accountKey(catAccount))
        await cat1.engine.setActive(false)
        try ana2.secrets.store(catAccountKey, account: catAccount)

        await server.refuse("POST /v1/history/records", times: 1_000_000, status: 503, code: "unavailable")
        let store = try #require(await ana2.engine.store)
        let queued = try await store.write { db -> Int64 in
            try db.execute(sql: "DROP TRIGGER IF EXISTS temp.fail_seed")
            return try db.int(
                "SELECT count(*) FROM history_seed WHERE message_id IN (SELECT id FROM message WHERE body = ?)",
                ["unseeded"]
            ) ?? 0
        }
        #expect(queued == 1)
        #expect(await logHolds("unseeded", of: "ana", keys: keys) == false)

        // Remove ana's account key from ana2's secret store (leaving cat's key intact).
        try ana2.secrets.delete(.accountKey(anaAccount))
        for pub in try ana2.secrets.syncedAccountKeyIDs(anaAccount) {
            try ana2.secrets.delete(.syncedAccountKey(anaAccount, pub))
        }
        try ana2.secrets.deleteLocalAccountKey(anaAccount)
        for pub in try ana2.secrets.keptAccountKeyIDs(anaAccount) {
            try ana2.secrets.delete(.keptAccountKey(anaAccount, pub))
        }
        try ana2.secrets.deletePendingAccountKey(anaAccount)
        #expect(try ana2.secrets.accountKeys(anaAccount).isEmpty)
        #expect(try ana2.secrets.localAccountKey(anaAccount) == nil)

        await #expect(throws: MessagesError.differentAccount) {
            try await ana2.engine.signInForDevelopment(name: "cat")
        }
        try await ana2.engine.confirmAccountSwitch()
        try await eventually("ana2 is cat and ready", seconds: 30) {
            let ready = await ana2.probe.account.isReady
            let id = await ana2.accountID
            return ready && id == catAccountID
        }

        await server.refuse("POST /v1/history/records", times: 0, status: 503, code: "unavailable")
        await ana2.engine.retryPendingSignOut()
        try await eventually("pending sign-out completed", seconds: 30) {
            (try? await ana2.engine.readPendingSignOutIDs())?.isEmpty == true
        }

        let logs = capturedLogs.snapshot()
        #expect(logs.count == 1)
        let line = try #require(logs.first)
        #expect(line.contains("reason=key_absent"))
        #expect(line.contains("rows=1"))
        #expect(!line.contains(anaAccountID))
        #expect(!line.contains("unseeded"))

        #expect(await logHolds("unseeded", of: "ana", keys: keys) == false)
        let catRecords = await server.history["cat"] ?? []
        #expect(catRecords.isEmpty)
        let catKeys = try #require(await ana2.engine.accountDataKeys())
        #expect(await logHolds("unseeded", of: "cat", keys: catKeys) == false)
        await stop(ana1, ana2, ben, cat1)
    }

    /// When `session.json`'s `tokenID` cannot be tied to the Keychain `.session` token during a
    /// confirmed account switch (inventory row T9), the switch must not be blocked forever: it
    /// skips capturing leftovers, logs one public line (`reason=unproven_token`), switches cleanly
    /// to the new account, leaves no `signout-*.json` file for the old token, and never uploads
    /// the old store's unsent `history_out` row to any account's log.
    @Test func aSwitchWithAnUnprovenSessionFileGoesOnWithoutCapture() async throws {
        final class LogCapture: Sendable {
            private let lines = Mutex<[String]>([])
            func append(_ line: String) { lines.withLock { $0.append(line) } }
            func snapshot() -> [String] { lines.withLock { $0 } }
        }
        let capturedLogs = LogCapture()
        MessagesEngine.switchSkippedLeftoversLog = { line in capturedLogs.append(line) }
        defer { MessagesEngine.switchSkippedLeftoversLog = nil }

        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-unproven-switch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let ana = await device(directory: directory)
        try await ana.signUp(name: "ana", handle: "ana")
        try await online(ana)
        let ben = try await signUp("ben")
        let chat = try await dm(ana, with: "ben")
        _ = await ana.send("hello", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["hello"] }
        try await eventually("delivered") { await ana.item("hello", in: chat)?.delivery == .delivered }
        await ben.engine.setActive(false)

        let anaAccountID = await ana.accountID
        let anaAccount = try #require(ID16(uuidString: anaAccountID))
        let anaKeys = try #require(await ana.engine.accountDataKeys())
        let chatID = try #require(ID16(uuidString: chat))

        await ana.engine.flushHistory()
        try await eventually("initial history settled") {
            let left = await unsent(ana)
            let flushing = await ana.engine.historyFlushing
            return left == 0 && !flushing
        }

        let cat1 = try await signUp("cat")
        let catAccountID = await cat1.accountID
        let catAccount = try #require(ID16(uuidString: catAccountID))
        let catAccountKey = try #require(try cat1.secrets.accountKey(catAccount))
        await cat1.engine.setActive(false)
        try ana.secrets.store(catAccountKey, account: catAccount)

        // Queue an unsent `history_out` row while uploads are refused so it stays local.
        let outText = "unproven-switch-out"
        let nowMs = await ana.engine.nowMs
        let outSnapshot = HistorySnapshot(
            kind: 0, sentAt: Int64(nowMs), body: outText,
            cardURL: nil, cardTitle: nil, cardCaption: nil, cardAuthor: nil, cardData: nil,
            replyClient: nil, replyAuthor: nil, editCount: 0, editedAt: nil, lastEffectSeq: 0,
            delivered: false, read: false, reactions: [], mentionRanges: nil
        )
        let outRecord = HistoryRecord.snapshot(.init(
            conversation: chatID, seq: 99, at: nowMs,
            author: anaAccount, client: .random(), json: try JSONEncoder().encode(outSnapshot)
        ))
        let outPlain = try outRecord.plaintext()
        let outID = anaKeys.recordID(of: outRecord)

        await server.refuse("POST /v1/history/records", times: 1_000_000, status: 503, code: "unavailable")
        let store = try #require(await ana.engine.store)
        let queued = try await store.write { db -> Int64 in
            try db.execute(
                sql: "INSERT OR IGNORE INTO history_out (record_id, record, created_at) VALUES (?, ?, ?)",
                arguments: [outID, outPlain, Int64(nowMs)]
            )
            return try db.int("SELECT count(*) FROM history_out WHERE record_id = ?", [outID]) ?? 0
        }
        #expect(queued == 1)
        #expect(await logHolds(outText, of: "ana", keys: anaKeys) == false)

        let oldRaw = try #require(try ana.secrets.read(.session))
        let oldTokenID = try #require(AccountLifecycle.tokenID(of: oldRaw))
        let oldToken = Base64URL.encode(oldRaw)

        // Close the engine and rewrite `session.json`'s `tokenID` to a random id (as
        // ResetProofModelTests does for row T9), then relaunch on the same folder and Keychain.
        try await ana.engine.closeForTest()
        await ana.probe.stop()
        await ana.engine.closeStore()

        let sessionFile = directory.appending(path: "session.json")
        var sessionJSON = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: sessionFile)) as? [String: Any])
        let mismatchedTokenID = try #require(PendingSignOuts.id(of: Crypto.random32()))
        #expect(mismatchedTokenID != oldTokenID)
        sessionJSON["tokenID"] = mismatchedTokenID.hex
        try JSONSerialization.data(withJSONObject: sessionJSON).write(to: sessionFile, options: [.atomic])

        let relaunched = await device(ana.secrets, directory: directory)
        await relaunched.engine.boot()
        #expect(await relaunched.engine.session?.accountID == anaAccountID)
        #expect(await relaunched.engine.session?.tokenID == mismatchedTokenID.hex)
        let relaunchedStore = try #require(await relaunched.engine.store)
        let stillQueued = try await relaunchedStore.read { db in
            try db.int("SELECT count(*) FROM history_out WHERE record_id = ?", [outID]) ?? 0
        }
        #expect(stillQueued == 1)

        // Sign in to another account and confirm the switch: it must complete without capture.
        await #expect(throws: MessagesError.differentAccount) {
            try await relaunched.engine.signInForDevelopment(name: "cat")
        }
        try await relaunched.engine.confirmAccountSwitch()
        try await eventually("relaunched is cat and ready", seconds: 30) {
            let ready = await relaunched.probe.account.isReady
            let id = await relaunched.accountID
            return ready && id == catAccountID
        }
        #expect(try await relaunched.engine.readPendingSignOutIDs().isEmpty)
        #expect(await server.historyUploadAttempts.contains(outID) == false)

        // Re-enable history uploads and settle any ended-token sign-out and live flush work.
        await server.refuse("POST /v1/history/records", times: 0, status: 503, code: "unavailable")
        await relaunched.engine.checkEndedAccount()
        await relaunched.engine.retryPendingSignOut()
        try await eventually("old token signed out cleanly", seconds: 30) {
            let pendingEmpty = (try? await relaunched.engine.readPendingSignOutIDs())?.isEmpty == true
            let signedOut = await server.signOutTokens.contains(oldToken)
            return pendingEmpty && signedOut
        }
        await relaunched.engine.flushHistory()
        try await eventually("cat history flush settled", seconds: 30) {
            let flushing = await relaunched.engine.historyFlushing
            let flushingLeftovers = await relaunched.engine.flushingSessionLeftovers
            return !flushing && !flushingLeftovers
        }

        let logs = capturedLogs.snapshot()
        #expect(logs.count == 1)
        let line = try #require(logs.first)
        #expect(line.contains("reason=unproven_token"))
        #expect(!line.contains(anaAccountID))
        #expect(!line.contains(oldTokenID.hex))
        #expect(!line.contains(mismatchedTokenID.hex))

        let oldLeftoversURL = directory.appending(path: "signout-\(oldTokenID.hex).json")
        #expect(!FileManager.default.fileExists(atPath: oldLeftoversURL.path))
        #expect(try await relaunched.engine.readLeftovers(oldTokenID) == nil)
        let dirNames = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        #expect(!dirNames.contains { $0.hasPrefix("signout-") && $0.hasSuffix(".json") })

        #expect(await server.historyUploadAttempts.contains(outID) == false)
        let allHistory = await server.history
        #expect(allHistory.values.allSatisfy { records in !records.contains { $0.id == outID } })
        #expect(await logHolds(outText, of: "ana", keys: anaKeys) == false)
        let catKeys = try #require(await relaunched.engine.accountDataKeys())
        #expect(await logHolds(outText, of: "cat", keys: catKeys) == false)

        await stop(relaunched, ben, cat1)
    }

    /// When a same-account sign-in fails to enroll, its session token is unbound (the server
    /// refuses history and settings writes from it with 403 `device_required`), yet a later
    /// confirmed switch to another account must still succeed without dropping the old account's
    /// unsent history. Those sealed rows must stay on the phone, never upload under the other
    /// account's token, and go up once the original account signs back in and enrolls a bound
    /// session here.
    @Test func aSwitchAfterFailedSameAccountEnrollmentStillCarriesUnsentHistory() async throws {
        let setup = try await makeUnseededSignOutSetup()
        defer { try? FileManager.default.removeItem(at: setup.directory) }
        let ana1 = setup.ana1, ben = setup.ben, ana2 = setup.ana2
        let keys = setup.keys
        let anaAccountID = await ana1.accountID
        let anaAccount = setup.account
        let chatID = try #require(ID16(uuidString: setup.chat))

        let cat1 = try await signUp("cat")
        let catAccountID = await cat1.accountID
        let catAccount = try #require(ID16(uuidString: catAccountID))
        let catAccountKey = try #require(try cat1.secrets.accountKey(catAccount))
        await cat1.engine.setActive(false)
        try ana2.secrets.store(catAccountKey, account: catAccount)

        let outText = "unsent-out-unenrolled"
        let nowMs = await ana2.engine.nowMs
        let outSnapshot = HistorySnapshot(
            kind: 0, sentAt: Int64(nowMs), body: outText,
            cardURL: nil, cardTitle: nil, cardCaption: nil, cardAuthor: nil, cardData: nil,
            replyClient: nil, replyAuthor: nil, editCount: 0, editedAt: nil, lastEffectSeq: 0,
            delivered: false, read: false, reactions: [], mentionRanges: nil
        )
        let outRecord = HistoryRecord.snapshot(.init(
            conversation: chatID, seq: 99, at: nowMs,
            author: setup.account, client: .random(), json: try JSONEncoder().encode(outSnapshot)
        ))
        let outPlain = try outRecord.plaintext()
        let outID = keys.recordID(of: outRecord)

        await server.refuse("POST /v1/history/records", times: 1_000_000, status: 503, code: "unavailable")
        let store = try #require(await ana2.engine.store)
        try await store.write { db in
            try db.execute(sql: "DROP TRIGGER IF EXISTS temp.fail_seed")
            try db.execute(
                sql: "INSERT OR IGNORE INTO history_out (record_id, record, created_at) VALUES (?, ?, ?)",
                arguments: [outID, outPlain, Int64(nowMs)]
            )
        }

        // Same-account adoption with failing enrollment leaves `store` open and `own == nil`.
        await server.fail("/v1/devices", times: 1_000_000, of: "ana")
        try await ana2.engine.signInForDevelopment(name: "ana")
        #expect(await ana2.engine.session?.accountID == anaAccountID)
        #expect(await ana2.engine.session?.enrolled == false)
        #expect(await ana2.engine.store != nil)
        #expect(await ana2.engine.own == nil)

        let oldRaw = try #require(try ana2.secrets.read(.session))
        let oldTokenID = try #require(AccountLifecycle.tokenID(of: oldRaw))
        let oldToken = Base64URL.encode(oldRaw)

        await #expect(throws: MessagesError.differentAccount) {
            try await ana2.engine.signInForDevelopment(name: "cat")
        }
        let preSwitchStore = try #require(await ana2.engine.store)
        let seedID = try await preSwitchStore.read { db -> Data in
            let seedCount = try db.int(
                "SELECT count(*) FROM history_seed WHERE message_id IN (SELECT id FROM message WHERE body = ?)",
                ["unseeded"]
            ) ?? 0
            #expect(seedCount == 1)
            let messageID = try #require(try db.int(
                "SELECT message_id FROM history_seed WHERE message_id IN (SELECT id FROM message WHERE body = ?)",
                ["unseeded"]
            ))
            return keys.recordID(of: try #require(try MessagesEngine.seedRecord(of: messageID, in: db)))
        }
        try await ana2.engine.confirmAccountSwitch()
        try await eventually("ana2 is cat and ready", seconds: 30) {
            let ready = await ana2.probe.account.isReady
            let id = await ana2.accountID
            return ready && id == catAccountID
        }
        let catToken = try #require(await ana2.engine.token)
        #expect(catToken != oldToken)

        await server.fail("/v1/devices", times: 0, of: "ana")
        await server.refuse("POST /v1/history/records", times: 0, status: 503, code: "unavailable")
        await ana2.engine.retryPendingSignOut()
        try await eventually("pending sign-out completed", seconds: 30) {
            (try? await ana2.engine.readPendingSignOutIDs())?.isEmpty == true
        }

        await ana2.engine.flushHistory()
        #expect(await logRecordIDs("unseeded", of: "ana", keys: keys).isEmpty)
        #expect(await logRecordIDs(outText, of: "ana", keys: keys).isEmpty)
        let catHistoryBeforeReturn = await server.history["cat"] ?? []
        #expect(!catHistoryBeforeReturn.contains { $0.id == outID })

        let laterLeftovers = try #require(try await ana2.engine.readLaterLeftovers(anaAccount))
        #expect(laterLeftovers.account == anaAccountID)
        let laterRecordIDs = Set(laterLeftovers.records.map(\.id))
        #expect(laterRecordIDs == Set([outID, seedID]))
        let oldLeftoversURL = setup.directory.appending(path: "signout-\(oldTokenID.hex).json")
        #expect(!FileManager.default.fileExists(atPath: oldLeftoversURL.path))
        #expect(try await ana2.engine.readLeftovers(oldTokenID) == nil)

        // Relaunch on the same directory and secrets before switching back to ana.
        try await ana2.engine.closeForTest()
        await ana2.probe.stop()
        await ana2.engine.closeStore()

        let relaunched = await device(ana2.secrets, directory: setup.directory)
        await relaunched.engine.boot()
        #expect(await relaunched.engine.session?.accountID == catAccountID)
        let laterAfterRelaunch = try #require(try await relaunched.engine.readLaterLeftovers(anaAccount))
        #expect(laterAfterRelaunch.account == anaAccountID)
        let laterIDsAfterRelaunch = Set(laterAfterRelaunch.records.map(\.id))
        #expect(laterIDsAfterRelaunch == Set([outID, seedID]))

        await #expect(throws: MessagesError.differentAccount) {
            try await relaunched.engine.signInForDevelopment(name: "ana")
        }
        try await relaunched.engine.confirmAccountSwitch()
        try await eventually("relaunched is ana, ready, and enrolled", seconds: 30) {
            let ready = await relaunched.probe.account.isReady
            let id = await relaunched.accountID
            let enrolled = await relaunched.engine.session?.enrolled == true
            return ready && id == anaAccountID && enrolled
        }
        let anaNewToken = try #require(await relaunched.engine.token)
        #expect(anaNewToken != oldToken)
        #expect(anaNewToken != catToken)

        await relaunched.engine.flushHistory()
        try await eventually("ana's log holds both unseeded and outText", seconds: 30) {
            let hasUnseeded = await logHolds("unseeded", of: "ana", keys: keys)
            let hasOut = await logHolds(outText, of: "ana", keys: keys)
            return hasUnseeded && hasOut
        }

        let unseededIDs = await logRecordIDs("unseeded", of: "ana", keys: keys)
        let outIDs = await logRecordIDs(outText, of: "ana", keys: keys)
        #expect(!unseededIDs.isEmpty)
        #expect(unseededIDs.contains(seedID))
        #expect(!outIDs.isEmpty)
        let uploaders = await server.historyUploader
        for id in unseededIDs + outIDs {
            #expect(uploaders[id] == anaNewToken, "record was not uploaded with ana's new bound session token")
            #expect(uploaders[id] != catToken, "record was uploaded with cat's token")
            #expect(uploaders[id] != oldToken, "record was uploaded with the old unbound token")
        }
        let anaRecordIDs = Set(unseededIDs + outIDs)
        let catRecords = await server.history["cat"] ?? []
        #expect(catRecords.allSatisfy { !anaRecordIDs.contains($0.id) })
        await stop(ana1, relaunched, ben, cat1)
    }

    /// A confirmed account switch is never refused, and still carries the previous account's unsent
    /// history into per-account later leftovers so it uploads once that account signs back in and
    /// enrolls here. After a same-account re-sign-in whose enrollment failed, a relaunch boots with
    /// `session.enrolled == false` and `store == nil` while `messages.sqlite` remains on disk, so
    /// switching accounts from that closed-store state must succeed without losing either row.
    @Test func aSwitchAfterARelaunchWithTheStoreClosedStillCarriesUnsentHistory() async throws {
        let setup = try await makeUnseededSignOutSetup()
        defer { try? FileManager.default.removeItem(at: setup.directory) }
        let ana1 = setup.ana1, ben = setup.ben, ana2 = setup.ana2
        let keys = setup.keys
        let anaAccountID = await ana1.accountID
        let anaAccount = setup.account
        let chatID = try #require(ID16(uuidString: setup.chat))

        let cat1 = try await signUp("cat")
        let catAccountID = await cat1.accountID
        let catAccount = try #require(ID16(uuidString: catAccountID))
        let catAccountKey = try #require(try cat1.secrets.accountKey(catAccount))
        await cat1.engine.setActive(false)
        try ana2.secrets.store(catAccountKey, account: catAccount)

        let outText = "unsent-out-unenrolled"
        let nowMs = await ana2.engine.nowMs
        let outSnapshot = HistorySnapshot(
            kind: 0, sentAt: Int64(nowMs), body: outText,
            cardURL: nil, cardTitle: nil, cardCaption: nil, cardAuthor: nil, cardData: nil,
            replyClient: nil, replyAuthor: nil, editCount: 0, editedAt: nil, lastEffectSeq: 0,
            delivered: false, read: false, reactions: [], mentionRanges: nil
        )
        let outRecord = HistoryRecord.snapshot(.init(
            conversation: chatID, seq: 99, at: nowMs,
            author: setup.account, client: .random(), json: try JSONEncoder().encode(outSnapshot)
        ))
        let outPlain = try outRecord.plaintext()
        let outID = keys.recordID(of: outRecord)

        await server.refuse("POST /v1/history/records", times: 1_000_000, status: 503, code: "unavailable")
        let store = try #require(await ana2.engine.store)
        try await store.write { db in
            try db.execute(sql: "DROP TRIGGER IF EXISTS temp.fail_seed")
            try db.execute(
                sql: "INSERT OR IGNORE INTO history_out (record_id, record, created_at) VALUES (?, ?, ?)",
                arguments: [outID, outPlain, Int64(nowMs)]
            )
        }

        // Same-account adoption with failing enrollment leaves `store` open and `own == nil`.
        await server.fail("/v1/devices", times: 1_000_000, of: "ana")
        try await ana2.engine.signInForDevelopment(name: "ana")
        #expect(await ana2.engine.session?.accountID == anaAccountID)
        #expect(await ana2.engine.session?.enrolled == false)
        #expect(await ana2.engine.store != nil)
        #expect(await ana2.engine.own == nil)

        let oldRaw = try #require(try ana2.secrets.read(.session))
        let oldTokenID = try #require(AccountLifecycle.tokenID(of: oldRaw))
        let oldToken = Base64URL.encode(oldRaw)

        let preRelaunchStore = try #require(await ana2.engine.store)
        let seedID = try await preRelaunchStore.read { db -> Data in
            let seedCount = try db.int(
                "SELECT count(*) FROM history_seed WHERE message_id IN (SELECT id FROM message WHERE body = ?)",
                ["unseeded"]
            ) ?? 0
            #expect(seedCount == 1)
            let messageID = try #require(try db.int(
                "SELECT message_id FROM history_seed WHERE message_id IN (SELECT id FROM message WHERE body = ?)",
                ["unseeded"]
            ))
            return keys.recordID(of: try #require(try MessagesEngine.seedRecord(of: messageID, in: db)))
        }

        // Relaunch on the same directory and secrets while `/v1/devices` still fails for ana:
        // boot does not open `messages.sqlite` when `session.enrolled == false`.
        try await ana2.engine.closeForTest()
        await ana2.probe.stop()
        await ana2.engine.closeStore()

        let relaunched = await device(ana2.secrets, directory: setup.directory)
        await relaunched.engine.boot()
        #expect(await relaunched.engine.session?.accountID == anaAccountID)
        #expect(await relaunched.engine.session?.enrolled == false)
        #expect(await relaunched.engine.store == nil)
        #expect(await relaunched.engine.storeFilesExist())

        await #expect(throws: MessagesError.differentAccount) {
            try await relaunched.engine.signInForDevelopment(name: "cat")
        }
        try await relaunched.engine.confirmAccountSwitch()
        try await eventually("relaunched is cat and ready", seconds: 30) {
            let ready = await relaunched.probe.account.isReady
            let id = await relaunched.accountID
            return ready && id == catAccountID
        }
        let catToken = try #require(await relaunched.engine.token)
        #expect(catToken != oldToken)

        await server.fail("/v1/devices", times: 0, of: "ana")
        await server.refuse("POST /v1/history/records", times: 0, status: 503, code: "unavailable")
        await relaunched.engine.retryPendingSignOut()
        try await eventually("pending sign-out completed", seconds: 30) {
            (try? await relaunched.engine.readPendingSignOutIDs())?.isEmpty == true
        }

        await relaunched.engine.flushHistory()
        #expect(await logRecordIDs("unseeded", of: "ana", keys: keys).isEmpty)
        #expect(await logRecordIDs(outText, of: "ana", keys: keys).isEmpty)
        let catHistoryBeforeReturn = await server.history["cat"] ?? []
        #expect(!catHistoryBeforeReturn.contains { $0.id == outID })

        let laterLeftovers = try #require(try await relaunched.engine.readLaterLeftovers(anaAccount))
        #expect(laterLeftovers.account == anaAccountID)
        let laterRecordIDs = Set(laterLeftovers.records.map(\.id))
        #expect(laterRecordIDs == Set([outID, seedID]))
        let oldLeftoversURL = setup.directory.appending(path: "signout-\(oldTokenID.hex).json")
        #expect(!FileManager.default.fileExists(atPath: oldLeftoversURL.path))
        #expect(try await relaunched.engine.readLeftovers(oldTokenID) == nil)

        await #expect(throws: MessagesError.differentAccount) {
            try await relaunched.engine.signInForDevelopment(name: "ana")
        }
        try await relaunched.engine.confirmAccountSwitch()
        try await eventually("relaunched is ana, ready, and enrolled", seconds: 30) {
            let ready = await relaunched.probe.account.isReady
            let id = await relaunched.accountID
            let enrolled = await relaunched.engine.session?.enrolled == true
            return ready && id == anaAccountID && enrolled
        }
        let anaNewToken = try #require(await relaunched.engine.token)
        #expect(anaNewToken != oldToken)
        #expect(anaNewToken != catToken)

        await relaunched.engine.flushHistory()
        try await eventually("ana's log holds both unseeded and outText", seconds: 30) {
            let hasUnseeded = await logHolds("unseeded", of: "ana", keys: keys)
            let hasOut = await logHolds(outText, of: "ana", keys: keys)
            return hasUnseeded && hasOut
        }

        let unseededIDs = await logRecordIDs("unseeded", of: "ana", keys: keys)
        let outIDs = await logRecordIDs(outText, of: "ana", keys: keys)
        #expect(!unseededIDs.isEmpty)
        #expect(unseededIDs.contains(seedID))
        #expect(!outIDs.isEmpty)
        let uploaders = await server.historyUploader
        for id in unseededIDs + outIDs {
            #expect(uploaders[id] == anaNewToken, "record was not uploaded with ana's new bound session token")
            #expect(uploaders[id] != catToken, "record was uploaded with cat's token")
            #expect(uploaders[id] != oldToken, "record was uploaded with the old unbound token")
        }
        let anaRecordIDs = Set(unseededIDs + outIDs)
        let catRecords = await server.history["cat"] ?? []
        #expect(catRecords.allSatisfy { !anaRecordIDs.contains($0.id) })
        await stop(ana1, relaunched, ben, cat1)
    }

    /// An existing leftovers file belonging to another account under the signing-out session's
    /// token id must be dropped (logging one public line) and its records must never reach any
    /// account's history log.
    @Test func aForeignLeftoversFileUnderSignOutsTokenIsDroppedAndNeverSent() async throws {
        final class LogCapture: Sendable {
            private let lines = Mutex<[String]>([])
            func append(_ line: String) { lines.withLock { $0.append(line) } }
            func snapshot() -> [String] { lines.withLock { $0 } }
        }
        let capturedLogs = LogCapture()
        MessagesEngine.droppedForeignLeftoversLog = { line in capturedLogs.append(line) }
        defer { MessagesEngine.droppedForeignLeftoversLog = nil }

        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-foreign-leftovers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let ana = await device(directory: directory)
        try await ana.signUp(name: "ana", handle: "ana")
        try await online(ana)
        let ben = try await signUp("ben")
        await ben.engine.setActive(false)

        let benAccount = try #require(ID16(uuidString: await ben.accountID))
        let benAccountKey = try #require(try ben.secrets.accountKey(benAccount))
        let benKeys = try #require(await ben.engine.accountDataKeys())
        let benRecord = HistoryRecord.snapshot(.init(
            conversation: ID16.random(),
            seq: 1,
            at: 1_750_000_000_009,
            author: benAccount,
            client: ID16.random(),
            json: Data(#"{"body":"BEN_FOREIGN_RECORD"}"#.utf8)
        ))
        let benSealed = try benKeys.sealRecord(benRecord)

        #expect(await unsent(ana) == 0)
        #expect(try await ana.engine.readPendingSettings().isEmpty)

        let rawSession = try #require(try ana.secrets.read(.session))
        let anaTokenID = try #require(AccountLifecycle.tokenID(of: rawSession))
        var foreign = MessagesEngine.SignOutLeftovers(account: benAccount.uuidString)
        foreign.accountKey = benAccountKey.publicKey.raw
        foreign.records = [.init(id: benSealed.id, blob: benSealed.blob)]
        let leftoversURL = directory.appending(path: "signout-\(anaTokenID.hex).json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(foreign).write(to: leftoversURL, options: [.atomic])
        #expect(try await ana.engine.readLeftovers(anaTokenID)?.records.count == 1)

        try await ana.engine.signOut()
        try await eventually("signed out", seconds: 30) { await ana.probe.account == .signedOut }
        let leaving = await ana.engine.leavingTask
        await leaving?.value
        await ana.engine.retryPendingSignOut()
        try await eventually("pending sign-out completed", seconds: 30) {
            (try? await ana.engine.readPendingSignOutIDs())?.isEmpty == true
        }

        #expect(capturedLogs.snapshot() == ["messages.leftovers dropped foreign file"])
        #expect(!FileManager.default.fileExists(atPath: leftoversURL.path))
        let allHistory = await server.history
        #expect(allHistory.values.allSatisfy { records in !records.contains { $0.id == benSealed.id } })
        await stop(ana, ben)
    }

    /// When damaged-ledger recovery leaves a `liveOwned == true` leftovers file holding a pending
    /// pin and the user signs out right away before the live sender runs (while uploads and
    /// settings writes are refused until after Sign Out), `saveLeftovers(merging:)` must keep the
    /// recovery pin so the pending sign-out uploads it to the server once writes work again.
    @Test(.timeLimit(.minutes(2)))
    func aSignOutRightAfterDamagedLedgerRecoveryStillSendsKeptPin() async throws {
        struct RawPendingDeleteRecord: Encodable {
            var account: String
            var wholeVault: Bool
            var localErased: Bool
            var secretsDeleted: Bool
        }

        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-recovery-pin-signout-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let secrets = InMemorySecretStore()
        let ana = await device(secrets, directory: directory)
        try await ana.signUp(name: "ana", handle: "ana")
        try await online(ana)
        let ben = try await signUp("ben")
        let chat = try await dm(ana, with: "ben")
        _ = await ana.send("hello", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["hello"] }
        try await eventually("delivered") { await ana.item("hello", in: chat)?.delivery == .delivered }
        await ben.engine.setActive(false)

        let keys = try #require(await ana.engine.accountDataKeys())
        await ana.engine.flushHistory()
        try await eventually("initial history settled") {
            let left = await unsent(ana)
            let flushing = await ana.engine.historyFlushing
            return left == 0 && !flushing
        }
        #expect(try await ana.engine.readPendingSettings().isEmpty)

        // Refuse uploads and settings writes until after Sign Out.
        await server.refuse("POST /v1/history/records", times: 1_000_000, status: 503, code: "unavailable")
        await server.refuse("PUT /v1/account/settings", times: 1_000_000, status: 503, code: "unavailable")

        await ana.engine.setPinned(true, conversationID: chat)
        #expect(try await ana.engine.readPendingSettings().contains(.pin(chat, true)))

        let rawSession = try #require(try secrets.read(.session))
        let tokenID = try #require(AccountLifecycle.tokenID(of: rawSession))
        let signOutToken = Base64URL.encode(rawSession)

        try await ana.engine.closeForTest()
        await ana.probe.stop()
        await ana.engine.closeStore()

        let pendingDeletesURL = directory.appending(path: "pending-deletes.json")
        let damagedURL = directory.appending(path: "pending-deletes.json.damaged")
        let storeURL = directory.appending(path: "messages.sqlite")
        let readableAccount = ID16.random()
        let damagedBytes = try JSONEncoder().encode([
            RawPendingDeleteRecord(account: readableAccount.hex, wholeVault: false, localErased: false, secretsDeleted: false),
            RawPendingDeleteRecord(account: "zz", wholeVault: true, localErased: false, secretsDeleted: false),
        ])
        try damagedBytes.write(to: pendingDeletesURL, options: [.atomic])

        for _ in 1...2 {
            let boot = makeRecoveryEngine(secrets: secrets, directory: directory)
            await boot.boot()
            #expect(await boot.pendingDeletesUnreadable == true)
            #expect(!FileManager.default.fileExists(atPath: damagedURL.path))
            #expect(FileManager.default.fileExists(atPath: storeURL.path))
            try await boot.closeForTest()
        }

        // Boot 3: recovery captures the pending pin into a `liveOwned` leftovers file before erasing.
        let boot3 = makeRecoveryEngine(secrets: secrets, directory: directory)
        await boot3.boot()
        #expect(await boot3.pendingDeletesUnreadable == false)
        #expect(FileManager.default.fileExists(atPath: damagedURL.path))
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
        let liveLeftovers = try #require(try await boot3.readLeftovers(tokenID))
        #expect(liveLeftovers.liveOwned == true)
        #expect(liveLeftovers.settings.contains(.pin(chat, true)))

        // Sign Out right away before the live sender can run, with uploads and settings writes still refused.
        try await boot3.signOut()
        try await eventually("signed out", seconds: 30) { await boot3.accountState == .signedOut }
        let leaving = await boot3.leavingTask
        await leaving?.value

        #expect(try await boot3.readPendingSignOutIDs().contains(tokenID))
        let postSignOutLeftovers = try #require(try await boot3.readLeftovers(tokenID))
        #expect(postSignOutLeftovers.settings.contains(.pin(chat, true)))
        let settingsBlobBefore = await server.settings["ana"]?.blob
        let pinnedBeforeRecovery: Bool
        if let blob = settingsBlobBefore, case .plaintext(let json) = keys.openSettings(blob) {
            pinnedBeforeRecovery = ((MessagesEngine.settingsJSON(json)["pins"] as? [String]) ?? []).contains(chat)
        } else {
            pinnedBeforeRecovery = false
        }
        #expect(!pinnedBeforeRecovery)

        // Allow uploads and settings writes again, then run the pending sign-out.
        await server.refuse("POST /v1/history/records", times: 0, status: 503, code: "unavailable")
        await server.refuse("PUT /v1/account/settings", times: 0, status: 503, code: "unavailable")
        await boot3.retryPendingSignOut()
        try await eventually("pending sign-out completed", seconds: 30) {
            let pendingEmpty = (try? await boot3.readPendingSignOutIDs())?.isEmpty == true
            let signedOut = await server.signOutTokens.contains(signOutToken)
            return pendingEmpty && signedOut
        }

        let blob = try #require(await server.settings["ana"]?.blob)
        guard case .plaintext(let json) = keys.openSettings(blob) else {
            Issue.record("ana's settings blob on the server could not be opened")
            try await boot3.closeForTest()
            await stop(ben)
            return
        }
        let pins = (MessagesEngine.settingsJSON(json)["pins"] as? [String]) ?? []
        #expect(pins.contains(chat), "pending pin kept by damaged-ledger recovery never reached the server after Sign Out")

        try await boot3.closeForTest()
        await stop(ben)
    }

    /// A leftovers file under a pending sign-out token whose vault entry has no proven account
    /// (`ResetProofVault.unknownAccount`) must never send its records, forgets, settings, or
    /// profile; it logs `messages.leftovers unproven owner`, keeps the file on disk for the boot
    /// sweep's rules, and still signs out the token itself.
    @Test func aLeftoversFileWithAnUnprovenVaultOwnerIsNeverSent() async throws {
        final class LogCapture: Sendable {
            private let lines = Mutex<[String]>([])
            func append(_ line: String) { lines.withLock { $0.append(line) } }
            func snapshot() -> [String] { lines.withLock { $0 } }
        }
        let capturedLogs = LogCapture()
        MessagesEngine.unprovenOwnerLeftoversLog = { line in capturedLogs.append(line) }
        defer { MessagesEngine.unprovenOwnerLeftoversLog = nil }

        let ana = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana, with: "ben")
        await ben.engine.setActive(false)

        let anaAccount = try #require(ID16(uuidString: await ana.accountID))
        let anaAccountKey = try #require(try ana.secrets.accountKey(anaAccount))
        let anaKeys = try #require(await ana.engine.accountDataKeys())
        let anaTokenRaw = try #require(try ana.secrets.read(.session))
        let anaTokenID = try #require(AccountLifecycle.tokenID(of: anaTokenRaw))
        let anaToken = Base64URL.encode(anaTokenRaw)

        let anaRecord = HistoryRecord.snapshot(.init(
            conversation: try #require(ID16(uuidString: chat)),
            seq: 99,
            at: 1_750_000_000_019,
            author: anaAccount,
            client: ID16.random(),
            json: Data(#"{"body":"UNPROVEN_OWNER_RECORD"}"#.utf8)
        ))
        let anaSealed = try anaKeys.sealRecord(anaRecord)

        // Leave Ana's token live on the server without signing it out from `ana`.
        try await ana.engine.closeForTest()
        await ana.probe.stop()

        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-unproven-leftovers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let phoneSecrets = InMemorySecretStore()
        try phoneSecrets.store(anaAccountKey, account: anaAccount)
        try phoneSecrets.write(.signOutToken(anaTokenID), anaTokenRaw)
        try PendingSignOuts.write([anaTokenID], in: directory)
        try ResetProofVault(phoneSecrets).record(anaTokenRaw, .unknown(ResetProofVault.unknownAccount), nowMs: 1)

        var unproven = MessagesEngine.SignOutLeftovers(account: anaAccount.uuidString)
        unproven.accountKey = anaAccountKey.publicKey.raw
        unproven.records = [.init(id: anaSealed.id, blob: anaSealed.blob)]
        unproven.settings = [.pin(chat, true)]
        let leftoversURL = directory.appending(path: "signout-\(anaTokenID.hex).json")
        try JSONEncoder().encode(unproven).write(to: leftoversURL, options: [.atomic])

        let phone = await device(phoneSecrets, directory: directory)
        await phone.engine.retryPendingSignOut()
        try await eventually("pending sign-out completed", seconds: 30) {
            let pendingEmpty = (try? await phone.engine.readPendingSignOutIDs())?.isEmpty == true
            let signedOut = await server.signOutTokens.contains(anaToken)
            return pendingEmpty && signedOut
        }

        #expect(capturedLogs.snapshot() == ["messages.leftovers unproven owner"])
        #expect(FileManager.default.fileExists(atPath: leftoversURL.path))
        #expect(try await phone.engine.readLeftovers(anaTokenID)?.records.count == 1)
        #expect(try phoneSecrets.read(.signOutToken(anaTokenID)) == nil)
        let allHistory = await server.history
        #expect(allHistory.values.allSatisfy { records in !records.contains { $0.id == anaSealed.id } })
        let settingsBlob = await server.settings["ana"]?.blob
        let pinnedOnServer: Bool
        if let blob = settingsBlob, case .plaintext(let json) = anaKeys.openSettings(blob) {
            pinnedOnServer = ((MessagesEngine.settingsJSON(json)["pins"] as? [String]) ?? []).contains(chat)
        } else {
            pinnedOnServer = false
        }
        #expect(!pinnedOnServer)
        await stop(phone, ben)
    }

    /// A phone that read the log with a build before deletion records skipped them as an unknown
    /// kind and marked them seen. After the upgrade (`m10.deleted-for-me` sets the rescan) it
    /// reads the log once more for them and deletes the message.
    @Test func anUpgradedPhoneAppliesDeletionsItSkippedBefore() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("keep", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["keep"] }
        let gone = await ben.send("gone", in: chat)
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 has both") { await ana2.texts(in: chat) == ["keep", "gone"] }
        try await eventually("ana1 has both") { await ana1.texts(in: chat) == ["keep", "gone"] }
        let keys = try #require(await ana1.engine.accountDataKeys())
        let conversation = try #require(ID16(uuidString: chat))
        let author = try #require(ID16(uuidString: await ben.accountID))
        let client = try #require(ID16(uuidString: gone))

        // As the older build did: the deletion record seen, never applied.
        await ana2.engine.setActive(false)
        let store = try #require(await ana2.engine.store)
        _ = try await store.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO history_seen (record_id) VALUES (?)",
                           arguments: [keys.deletedRecordID(conversation: conversation, author: author, client: client)])
        }
        await ana1.engine.deleteLocally(messageID: gone, conversationID: chat)
        try await eventually("the deletion is in the log") { await deletions(of: "ana", keys: keys) == 1 }
        try await online(ana2)
        await ana2.engine.readHistory()
        #expect(await ana2.texts(in: chat) == ["keep", "gone"])

        // The upgrade.
        _ = try await store.write { db in try db.setEngineValue("history.rescan-deletions", Data([1])) }
        await ana2.engine.readHistory()
        try await eventually("ana2 applied it") { await ana2.texts(in: chat) == ["keep"] }
        let left = try await store.read { db in try db.engineValue("history.rescan-deletions") }
        #expect(left == nil)
        await stop(ana1, ana2, ben)
    }

    /// The log's trim drops a deletion record while a phone that still holds the message is away.
    /// A phone of the account that keeps the deletion sees the trim (`floor`) and sends it up
    /// again, so the away phone still deletes the message when it is back.
    @Test func aTrimmedDeletionGoesUpAgain() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("keep", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["keep"] }
        let gone = await ben.send("gone", in: chat)
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 has both") { await ana2.texts(in: chat) == ["keep", "gone"] }
        try await eventually("ana1 has both") { await ana1.texts(in: chat) == ["keep", "gone"] }
        let keys = try #require(await ana1.engine.accountDataKeys())

        await ana2.engine.setActive(false)
        await ana1.engine.deleteLocally(messageID: gone, conversationID: chat)
        try await eventually("the deletion is in the log") { await deletions(of: "ana", keys: keys) == 1 }
        let head = try #require(await server.history["ana"]?.last?.pos)
        await server.trimHistory("ana", through: head)
        #expect(await deletions(of: "ana", keys: keys) == 0)
        _ = await ben.send("later", in: chat)
        try await eventually("ana1 has later") { await ana1.texts(in: chat) == ["keep", "later"] }
        await ana1.engine.readHistory()
        try await eventually("the deletion went up again") { await deletions(of: "ana", keys: keys) == 1 }

        try await online(ana2)
        try await eventually("ana2 follows") { await ana2.texts(in: chat).contains("gone") == false }
        await stop(ana1, ana2, ben)
    }

    /// A server restored to before a deletion loses its record, and every phone signs in again
    /// under a new device id (its history cursor starts over, so it cannot see the log behind it).
    /// Each phone sends the deletions it keeps up again on its first read, so the message's words
    /// that the restore brought back never show on a new phone.
    @Test func aServerRestoreGetsDeletionsBackFromReturningPhones() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("keep", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["keep"] }
        let gone = await ben.send("gone", in: chat)
        try await eventually("ana1 has both") { await ana1.texts(in: chat) == ["keep", "gone"] }
        let keys = try #require(await ana1.engine.accountDataKeys())
        try await eventually("the log has it") { await logHolds("gone", of: "ana", keys: keys) }
        try await eventually("ana1 uploaded all") { await unsent(ana1) == 0 }
        let before = await server.history["ana"] ?? []

        await ana1.engine.deleteLocally(messageID: gone, conversationID: chat)
        try await eventually("the deletion is in the log") { await deletions(of: "ana", keys: keys) == 1 }
        // The restore: the log as it was before the deletion, words and all.
        await server.restore("ana", keepHistory: 0)
        await server.restoreHistory("ana", before.map { ($0.id, $0.blob) })
        #expect(await deletions(of: "ana", keys: keys) == 0)
        try await eventually("ana1 asks to sign in again") { await ana1.probe.account == .signInAgain }
        try await ana1.engine.signInForDevelopment(name: "ana")
        try await eventually("ana1 is back") { await ana1.probe.account.isReady }
        try await online(ana1)
        try await eventually("the deletion went up again") { await deletions(of: "ana", keys: keys) == 1 }

        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 restored") { await ana2.texts(in: chat).contains("keep") }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await ana2.texts(in: chat).contains("gone") == false)
        await stop(ana1, ana2, ben)
    }

    /// Older Plain skips a record kind it does not know (protocol §9C; every shipped reader:
    /// `HistoryRecord.parse` answers nil, the reader marks the id seen and reads on), so the
    /// deletion record is invisible to it. A deletion record round-trips, carries no words, fits
    /// the smallest bucket, and an unknown kind parses to nothing.
    @Test func theDeletionRecordIsSmallAndUnknownKindsAreSkipped() throws {
        let entry = HistoryRecord.deleted(.init(conversation: .random(), seq: 42, at: 1_796_000_000_000, author: .random(), client: .random()))
        let plain = try entry.plaintext()
        #expect(plain.count == 256)
        #expect(HistoryRecord.parse(plain) == entry)
        var unknown = plain
        unknown[1] = 9
        #expect(HistoryRecord.parse(unknown) == nil)
        // Kind 4 and kind 3 for the same message have different ids: neither forgets the other.
        let keys = AccountData.Keys(AccountKey(), account: .random())
        guard case .deleted(let d) = entry else { return }
        #expect(keys.recordID(of: entry) != keys.recordID(of: .unsent(d)))
    }

    /// Waits until every phone shows the same `count` lines of `conversation`, receipts included.
    private func agree(_ phones: [(String, TestDevice)], _ conversation: String, count: Int, _ what: String) async throws {
        do {
            try await eventually("Ana's phones agree \(what)", seconds: 45) {
                guard let first = phones.first else { return true }
                let a = await transcript(first.1, conversation, delivery: true)
                guard a.count == count else { return false }
                for (_, d) in phones.dropFirst() where await transcript(d, conversation, delivery: true) != a { return false }
                return true
            }
        } catch {
            var dump = ""
            for (name, d) in phones { dump += "\n\(name): \(await transcript(d, conversation, delivery: true).joined(separator: "\n  "))" }
            Issue.record("\(what): \(error)\(dump)")
            throw error
        }
    }
}
