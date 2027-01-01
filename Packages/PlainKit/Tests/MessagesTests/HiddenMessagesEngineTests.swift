import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Hidden messages in the engine (docs/state-rules.md, "Messages: hidden messages"): a mark and
/// Hide Media are this account's own; the other person is never told.
@Suite(.serialized) struct HiddenMessagesEngineTests {
    @Test func aMarkCoversTheListLineAndTheQuotesAndTheSenderIsNeverTold() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        let secret = await pair.ana.send("the secret", in: c)
        try await eventually("ben has it") { await pair.ben.texts(in: c) == ["the secret"] }
        let reply = await pair.ben.send("got it", in: c, replyTo: secret)
        try await eventually("ana has the reply") { await pair.ana.texts(in: c) == ["the secret", "got it"] }

        await pair.ben.engine.setHidden(true, messageID: secret, conversationID: c)
        try await eventually("marked") { await pair.ben.engine.messages(conversationID: c, limit: 50).items.first { $0.id == secret }?.isHidden == true }
        let items = await pair.ben.engine.messages(conversationID: c, limit: 50).items
        #expect(items.first { $0.id == reply }?.reply?.isHidden == true, "a quote of it says so")
        #expect(items.first { $0.id == reply }?.isHidden == false)

        let second = await pair.ana.send("another secret", in: c)
        try await eventually("ben has the second") { await pair.ben.texts(in: c).last == "another secret" }
        await pair.ben.engine.setHidden(true, messageID: second, conversationID: c)
        try await eventually("the list line") { await pair.ben.probe.conversations.first { $0.id == c }?.preview == HiddenLines.message }

        try await Task.sleep(for: .milliseconds(200))
        #expect(await pair.ana.engine.messages(conversationID: c, limit: 50).items.allSatisfy { !$0.isHidden })
        #expect(await pair.ana.probe.conversations.first { $0.id == c }?.preview == "another secret")

        await pair.ben.engine.setHidden(false, messageID: second, conversationID: c)
        await pair.ben.engine.setHidden(false, messageID: secret, conversationID: c)
        try await eventually("unhidden") { await pair.ben.probe.conversations.first { $0.id == c }?.preview == "another secret" }
        // Both unhides were written when they returned: a sync applying its record meanwhile does
        // not put the first one's mark back.
        #expect(await pair.ben.engine.messages(conversationID: c, limit: 50).items.first { $0.id == reply }?.reply?.isHidden == false)
        await pair.stop()
    }

    /// A push names its message by its place in the chat: that message's line, never another unread
    /// one's, and no line while it is hidden.
    @Test func aPushsMessageIsFoundByItsPlaceAndKeepsItsHide() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation, ben = pair.ben.engine
        func seq(_ id: String) async throws -> UInt64 {
            let store = try #require(await ben.store), client = try #require(ID16(uuidString: id)).bytes
            return UInt64(try #require(try await store.read { db in try db.int("SELECT seq FROM message WHERE client_id = ?", [client]) }))
        }
        let first = await pair.ana.send("first", in: c), second = await pair.ana.send("second", in: c)
        let photo = Identifiers.makeClientID(nowMs: await pair.ana.engine.nowMs).uuidString
        let card = MessageCard(url: URL(string: "https://example.com/post/1")!, title: "A post")
        #expect(await pair.ana.engine.send(OutgoingMessage(text: "", card: card), id: photo, sentAt: Date(), conversationID: c))
        try await eventually("ben has all three") { await ben.messages(conversationID: c, limit: 50).items.contains { $0.id == photo } }
        let (one, two, three) = (try await seq(first), try await seq(second), try await seq(photo))
        let firstID = try #require(ID16(uuidString: first)), secondID = try #require(ID16(uuidString: second)), cardID = try #require(ID16(uuidString: photo))

        #expect(await ben.pushedMessage(conversationID: c, seq: one) == .message(firstID, line: "first", carriesMedia: false))
        #expect(await ben.pushedMessage(conversationID: c, seq: two) == .message(secondID, line: "second", carriesMedia: false))
        #expect(await ben.pushedMessage(conversationID: c, seq: three) == .message(cardID, line: "A post", carriesMedia: true))
        #expect(await ben.pushedMessage(conversationID: c, seq: three + 1) == .missing)
        #expect(await ben.pushedMessage(conversationID: "00000000-0000-7000-8000-00000000dead", seq: one) == .missing)

        await ben.setHidesMedia(true, conversationID: c)
        await ben.setHidden(true, messageID: second, conversationID: c)
        #expect(await ben.pushedMessage(conversationID: c, seq: three) == .message(cardID, line: nil, carriesMedia: true))
        #expect(await ben.pushedMessage(conversationID: c, seq: two) == .message(secondID, line: nil, carriesMedia: false))
        #expect(await ben.pushedMessage(conversationID: c, seq: one) == .message(firstID, line: "first", carriesMedia: false))

        let own = await pair.ben.send("mine", in: c)
        try await eventually("ana has it") { await pair.ana.texts(in: c).contains("mine") }
        #expect(await ben.pushedMessage(conversationID: c, seq: try await seq(own)) == .over, "one's own")

        let store = try #require(await ben.store)
        try await store.write { db in try db.execute(sql: "UPDATE conversation SET read_seq = ?", arguments: [Int64(two)]) }
        #expect(await ben.pushedMessage(conversationID: c, seq: two) == .over)
        #expect(await ben.pushedMessage(conversationID: c, seq: three) != .over)
        await pair.stop()
    }

    @Test func hideMediaNamesTheKindInTheList() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        await pair.ben.engine.setHidesMedia(true, conversationID: c)
        let id = Identifiers.makeClientID(nowMs: await pair.ana.engine.nowMs).uuidString
        let card = MessageCard(url: URL(string: "https://example.com/post/1")!, title: "A post")
        #expect(await pair.ana.engine.send(OutgoingMessage(text: "look at this", card: card), id: id, sentAt: Date(), conversationID: c))
        try await eventually("ben has the card") {
            let row = await pair.ben.probe.conversations.first { $0.id == c }
            return row?.hidesMedia == true && row?.preview == HiddenLines.link
        }
        // Hidden by the chat, not marked.
        #expect(await pair.ben.engine.messages(conversationID: c, limit: 50).items.first { $0.id == id }?.isHidden == false)
        await pair.ben.engine.setHidesMedia(false, conversationID: c)
        try await eventually("the line comes back") {
            let row = await pair.ben.probe.conversations.first { $0.id == c }
            return row?.hidesMedia == false && row?.preview != HiddenLines.link
        }
        #expect(await pair.ana.probe.conversations.first { $0.id == c }?.hidesMedia == false)
        await pair.stop()
    }

    /// A sync reads the pending changes, then applies the record on top. A Hide Media turned on in
    /// between is not written over.
    @Test func aRecordAppliedAfterHideMediaKeepsIt() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        try await pair.ben.engine.closeForTest()
        await pair.server.fail("/account/settings", times: 1_000)
        #expect(await pair.ben.engine.setHidesMedia(true, conversationID: c))
        // As a caller that read the pending list before the change would.
        await pair.ben.engine.applySettings([:], pendingSeen: [])
        let store = try #require(await pair.ben.engine.store)
        let server = try #require(ID16(uuidString: c)).uuidString
        let hides = try await store.read { db in try db.int("SELECT hides_media FROM conversation WHERE server_id = ?", [server]) }
        #expect(hides == 1)
        await pair.stop()
    }

    /// A sync reads the pending list, then applies the record with it on top. Only the hides and
    /// unhides noted since that read go on top, once.
    @Test func anUnhideNotedWhileARecordAppliesIsKept() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        let secret = await pair.ana.send("the secret", in: c)
        try await eventually("ben has it") { await pair.ben.texts(in: c) == ["the secret"] }
        #expect(await pair.ben.engine.setHidden(true, messageID: secret, conversationID: c))
        try await pair.ben.engine.closeForTest()
        await pair.server.fail("/account/settings", times: 1_000)
        let store = try #require(await pair.ben.engine.store)
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM hidden_mark WHERE message = ?", [secret]) } == 1)
        // The apply must mirror it: proof that it ran, and not as a no-op.
        let elsewhere = ID16.random().uuidString
        let seen = await pair.ben.engine.pendingSettings()
        #expect(await pair.ben.engine.setHidden(false, messageID: secret, conversationID: c))
        try #require(await pair.ben.engine.applySettings(["hidden": [c: [secret, elsewhere]]], pendingSeen: seen))
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM hidden_mark WHERE message = ?", [elsewhere]) } == 1)
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM hidden_mark WHERE message = ?", [secret]) } == 0, "the unhide noted after the sync's read stays")
        let seenAgain = await pair.ben.engine.pendingSettings()
        #expect(await pair.ben.engine.setHidden(true, messageID: secret, conversationID: c))
        try #require(await pair.ben.engine.applySettings(["hidden": [String: Any]()], pendingSeen: seenAgain))
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM hidden_mark WHERE message = ?", [elsewhere]) } == 0)
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM hidden_mark WHERE message = ?", [secret]) } == 1, "the hide noted after the sync's read stays")
        await pair.stop()
    }

    /// The record is full (another phone took the last place): it cannot take the hide, which stays
    /// on this phone (`local_only`), never dropped.
    @Test func aHideNotedWhileAFullRecordAppliesStaysOnThisPhone() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        let secret = await pair.ana.send("the secret", in: c)
        try await eventually("ben has it") { await pair.ben.texts(in: c) == ["the secret"] }
        try await pair.ben.engine.closeForTest()
        await pair.server.fail("/account/settings", times: 1_000)
        let store = try #require(await pair.ben.engine.store)
        let full = ID16.random().uuidString
        let others = (0..<FixedChoices.messagesHiddenSyncedMarks).map { _ in ID16.random().uuidString }
        let seen = await pair.ben.engine.pendingSettings()
        #expect(await pair.ben.engine.setHidden(true, messageID: secret, conversationID: c))
        try #require(await pair.ben.engine.applySettings(["hidden": [full: others]], pendingSeen: seen))
        #expect(try await store.read { db in try db.int("SELECT local_only FROM hidden_mark WHERE message = ?", [secret]) } == 1, "kept on this phone")
        #expect(await pair.ben.engine.messages(conversationID: c, limit: 50).items.first { $0.id == secret }?.isHidden == true)
        let seenAgain = await pair.ben.engine.pendingSettings()
        #expect(await pair.ben.engine.setHidden(false, messageID: secret, conversationID: c))
        try #require(await pair.ben.engine.applySettings(["hidden": [full: others]], pendingSeen: seenAgain))
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM hidden_mark WHERE message = ?", [secret]) } == 0)
        await pair.stop()
    }

    /// The mark is not made again after the person took it away.
    @Test func anUnhideNotedBeforeTheOverflowIsKeptWins() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        let secret = await pair.ana.send("the secret", in: c)
        try await eventually("ben has it") { await pair.ben.texts(in: c) == ["the secret"] }
        try await pair.ben.engine.closeForTest()
        await pair.server.fail("/account/settings", times: 1_000)
        let store = try #require(await pair.ben.engine.store)
        #expect(await pair.ben.engine.setHidden(true, messageID: secret, conversationID: c))
        let written = await pair.ben.engine.pendingSettings()
        #expect(await pair.ben.engine.setHidden(false, messageID: secret, conversationID: c))
        // As written by the sync that read `written`: full, without the hide.
        #expect(await pair.ben.engine.keepOverflow(written, missingFrom: ["hidden": [String: Any]()]))
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM hidden_mark WHERE message = ?", [secret]) } == 0)
        await pair.stop()
    }

    /// Both noted after the sync read the pending list.
    @Test func aHideAndItsUnhideNotedWhileAFullRecordAppliesLeaveNoMark() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        let secret = await pair.ana.send("the secret", in: c)
        try await eventually("ben has it") { await pair.ben.texts(in: c) == ["the secret"] }
        try await pair.ben.engine.closeForTest()
        await pair.server.fail("/account/settings", times: 1_000)
        let store = try #require(await pair.ben.engine.store)
        let full = ID16.random().uuidString
        let others = (0..<FixedChoices.messagesHiddenSyncedMarks).map { _ in ID16.random().uuidString }
        let seen = await pair.ben.engine.pendingSettings()
        #expect(await pair.ben.engine.setHidden(true, messageID: secret, conversationID: c))
        #expect(await pair.ben.engine.setHidden(false, messageID: secret, conversationID: c))
        try #require(await pair.ben.engine.applySettings(["hidden": [full: others]], pendingSeen: seen))
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM hidden_mark WHERE message = ?", [secret]) } == 0)
        await pair.stop()
    }

    /// A reapply mirrors the last record with the pending list on top. Two hides pending where the
    /// record has room for one: the second stays on this phone.
    @Test func aReapplyKeepsAPendingHideTheRecordHasNoRoomFor() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        try await pair.ben.engine.closeForTest()
        await pair.server.fail("/account/settings", times: 1_000)
        let store = try #require(await pair.ben.engine.store)
        let full = ID16.random().uuidString
        let others = (0..<(FixedChoices.messagesHiddenSyncedMarks - 1)).map { _ in ID16.random().uuidString }
        await pair.ben.engine.setLastSettingsForTests(["hidden": [full: others]])
        let first = ID16.random().uuidString, second = ID16.random().uuidString
        // Both noted as the account's: each checked the room before the other was stored.
        #expect(await pair.ben.engine.noteSettings([.hideMessage(c, first, true), .hideMessage(c, second, true)]))
        await pair.ben.engine.reapplySettings()
        #expect(try await store.read { db in try db.int("SELECT local_only FROM hidden_mark WHERE message = ?", [first]) } == 0)
        #expect(try await store.read { db in try db.int("SELECT local_only FROM hidden_mark WHERE message = ?", [second]) } == 1, "kept on this phone")
        await pair.stop()
    }

    /// Between the sync's removal of the operations it wrote and its adoption of the record it
    /// wrote, a reapply would mirror the older record with nothing pending, and the unhide would
    /// come undone.
    @Test func aReapplyAskedDuringASyncWaitsForItAndTheUnhideStays() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        let secret = await pair.ana.send("the secret", in: c)
        try await eventually("ben has it") { await pair.ben.texts(in: c) == ["the secret"] }
        #expect(await pair.ben.engine.setHidden(true, messageID: secret, conversationID: c))
        #expect(await pair.ben.engine.syncSettings())
        let store = try #require(await pair.ben.engine.store)
        await pair.server.holdAnswers("/account/settings")
        let sync = Task { await pair.ben.engine.syncSettings() }
        try await eventually("the sync's read is held") { await pair.server.answersWaiting("/account/settings") >= 1 }
        #expect(await pair.ben.engine.setHidden(false, messageID: secret, conversationID: c))
        let reapply = Task { await pair.ben.engine.reapplySettings() }
        try await eventually("the reapply waits for the sync") { await pair.ben.engine.reapplyWaitingForTests == 1 }
        await pair.server.releaseAnswers("/account/settings")
        _ = await sync.value
        await reapply.value
        #expect(await pair.ben.engine.syncSettings())
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM hidden_mark WHERE message = ?", [secret]) } == 0)
        await pair.stop()
    }

    /// In one transaction: a reapply in between would read the older record with the unhide already
    /// off the list, and show the message hidden again.
    @Test func aSyncStoresTheRecordItWroteWithTheWrittenOperationsGone() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        let secret = await pair.ana.send("the secret", in: c)
        try await eventually("ben has it") { await pair.ben.texts(in: c) == ["the secret"] }
        #expect(await pair.ben.engine.setHidden(true, messageID: secret, conversationID: c))
        #expect(await pair.ben.engine.syncSettings())
        let store = try #require(await pair.ben.engine.store)
        let before = try #require(try await store.read { db in try db.engineValue("settings.record") })
        #expect((((MessagesEngine.settingsJSON(before)["hidden"] as? [String: Any])?[c] as? [String]) ?? []).contains(secret))
        let seen = Captured(), acknowledged = Captured()
        await pair.ben.engine.setAfterSettingsWrittenForTests {
            // In one read. A record missing or unreadable here counts as wrong.
            let read = try? await store.read { db -> (Data?, Data?) in (try db.engineValue("settings.record"), try db.engineValue("settings.pending")) }
            var unhidePending = false
            if let pending = read?.1 {
                guard let ops = try? JSONDecoder().decode([MessagesEngine.SettingsOp].self, from: pending) else { return }
                unhidePending = ops.contains(.hideMessage(c, secret, false))
            }
            guard !unhidePending else { return }
            await acknowledged.add(true)
            guard let record = read?.0, (try? JSONSerialization.jsonObject(with: record)) is [String: Any] else {
                await seen.add(true)
                return
            }
            let marks = ((MessagesEngine.settingsJSON(record)["hidden"] as? [String: Any])?[c] as? [String]) ?? []
            await seen.add(marks.contains(secret))
        }
        #expect(await pair.ben.engine.setHidden(false, messageID: secret, conversationID: c))
        #expect(await pair.ben.engine.syncSettings())
        await pair.ben.engine.setAfterSettingsWrittenForTests(nil)
        let acknowledgedPasses = await acknowledged.values, marked = await seen.values
        #expect(!acknowledgedPasses.isEmpty, "a sync wrote the unhide and took it off the list")
        #expect(!marked.contains(true), "the stored record kept the mark after its unhide left the list: \(marked)")
        await pair.stop()
    }

    /// The stored record becomes newer while a sync builds on the older one it read. Nothing
    /// written leaves the pending list, nothing is adopted, and the next sync builds on the newer
    /// record.
    @Test func anOlderWrittenRecordNeverReplacesANewerStoredOne() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        #expect(await pair.ben.engine.syncSettings())
        let store = try #require(await pair.ben.engine.store)
        let marked = ID16.random().uuidString
        let newer = MessagesEngine.settingsData(["gen": NSNumber(value: 1_000_000), "hidden": [c: [marked]]])
        // Noted without the sync a change starts by itself.
        try await store.write { db in try MessagesEngine.keepSettings([.pin(c, true)], in: db) }
        // The sync has read what it builds on and waits for the account's record; the newer one
        // lands here meanwhile.
        await pair.server.holdAnswers("/account/settings", of: "ben", true)
        let sync = Task { await pair.ben.engine.syncSettings() }
        try await eventually("the sync's read is held") { await pair.server.answersWaiting("/account/settings") >= 1 }
        try await store.write { db in
            try db.setEngineValue("settings.record", newer)
            try db.execute(sql: "INSERT OR REPLACE INTO hidden_mark (conversation, message, local_only) VALUES (?, ?, 0)", arguments: [c, marked])
        }
        await pair.server.releaseAnswers("/account/settings")
        #expect(await sync.value == false, "the older write is refused")
        let after = try #require(try await store.read { db in try db.engineValue("settings.record") })
        #expect(MessagesEngine.generation(MessagesEngine.settingsJSON(after)) >= 1_000_000, "the newer stored record stays")
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM hidden_mark WHERE message = ?", [marked]) } == 1)
        let pendingAfter = try await store.read { db in try db.engineValue("settings.pending") }
        #expect(try JSONDecoder().decode([MessagesEngine.SettingsOp].self, from: try #require(pendingAfter)) == [.pin(c, true)], "nothing written left the list")
        #expect(await pair.ben.engine.syncSettings())
        #expect(try await store.read { db in try db.engineValue("settings.pending") } == nil)
        #expect(await pair.ben.engine.knownGenerationForTests() > 1_000_000)
        await pair.stop()
    }

    /// The adoption fills the cache before the read resumes.
    @Test func aStoredRecordReadBeforeANewerAdoptionDoesNotReplaceIt() async throws {
        let pair = try await Pair.make()
        #expect(await pair.ben.engine.syncSettings())
        try await pair.ben.engine.closeForTest()
        let engine = pair.ben.engine
        await engine.setLastSettingsForTests(nil)
        await engine.setKnownSettingsReadForTests {
            await engine.setLastSettingsForTests(["gen": NSNumber(value: 1_000_000)])
        }
        #expect(await engine.knownGenerationForTests() == 1_000_000)
        await engine.setKnownSettingsReadForTests(nil)
        #expect(await engine.cachedGenerationForTests == 1_000_000)
        await pair.stop()
    }

    /// Noted after a sync's read: the cancelled one leaves no mark, the other stays on this phone.
    @Test func aCancelledHideGoesAndAnotherStaysWhenAFullRecordApplies() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        try await pair.ben.engine.closeForTest()
        await pair.server.fail("/account/settings", times: 1_000)
        let store = try #require(await pair.ben.engine.store)
        let full = ID16.random().uuidString
        let others = (0..<FixedChoices.messagesHiddenSyncedMarks).map { _ in ID16.random().uuidString }
        await pair.ben.engine.setLastSettingsForTests([:])
        let gone = ID16.random().uuidString, kept = ID16.random().uuidString
        let seen = await pair.ben.engine.pendingSettings()
        #expect(await pair.ben.engine.noteSettings([.hideMessage(c, gone, true), .hideMessage(c, kept, true), .hideMessage(c, gone, false)]))
        try #require(await pair.ben.engine.applySettings(["hidden": [full: others]], pendingSeen: seen))
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM hidden_mark WHERE message = ?", [gone]) } == 0)
        #expect(try await store.read { db in try db.int("SELECT local_only FROM hidden_mark WHERE message = ?", [kept]) } == 1)
        await pair.stop()
    }

    @Test func notedSinceTakesWhatTheListGainedAfterTheRead() {
        typealias Op = MessagesEngine.SettingsOp
        let a = Op.pin("a", true), b = Op.mark("b", true), c = Op.hideMessage("c", "m", false), d = Op.hideMessage("c", "n", true)
        #expect(Array(MessagesEngine.notedSince([a, b], now: [a, b, c])) == [c])
        #expect(Array(MessagesEngine.notedSince([a, b], now: [b, c, d])) == [c, d])
        #expect(Array(MessagesEngine.notedSince([a, b], now: [c])) == [c])
        #expect(Array(MessagesEngine.notedSince([], now: [c, d])) == [c, d])
        #expect(MessagesEngine.notedSince([a, b], now: [a, b]).isEmpty)
    }

    @Test func aHideAgainOnAFullRecordKeepsTheMark() {
        let chat = ID16.random().uuidString
        let ids = (0..<FixedChoices.messagesHiddenSyncedMarks).map { _ in ID16.random().uuidString }
        var record: [String: Any] = ["hidden": [chat: ids]]
        MessagesEngine.apply(.hideMessage(chat, ids[0], true), to: &record)
        let after = ((record["hidden"] as? [String: Any])?[chat] as? [String]) ?? []
        #expect(after.count == ids.count && after.contains(ids[0]))
        MessagesEngine.apply(.hideMessage(chat, ID16.random().uuidString, true), to: &record)
        #expect(((record["hidden"] as? [String: Any])?[chat] as? [String])?.count == ids.count)
    }

    @Test func aHideTheRecordCouldNotTakeStaysOnThisPhone() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        let first = await pair.ana.send("one", in: c)
        try await eventually("ben has it") { await pair.ben.texts(in: c) == ["one"] }
        // Another phone filled the record first.
        await pair.ben.engine.keepOverflow([.hideMessage(c, first, true)], missingFrom: ["hidden": [String: Any]()])
        let store = try #require(await pair.ben.engine.store)
        #expect(try await store.read { db in try db.int("SELECT local_only FROM hidden_mark WHERE message = ?", [first]) } == 1)
        await pair.ben.engine.applySettings(["hidden": [String: Any]()], pendingSeen: [])
        #expect(await pair.ben.engine.messages(conversationID: c, limit: 50).items.first { $0.id == first }?.isHidden == true)
        // The mark is the account's now.
        await pair.ben.engine.applySettings(["hidden": [c: [first]]], pendingSeen: [])
        #expect(try await store.read { db in try db.int("SELECT local_only FROM hidden_mark WHERE message = ?", [first]) } == 0)
        await pair.stop()
    }

    @Test func pastTheRecordsLimitAMarkStaysOnThisPhone() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        let first = await pair.ana.send("one", in: c)
        try await eventually("ben has it") { await pair.ben.texts(in: c) == ["one"] }
        // A made-up chat holds the limit's marks.
        let full = ID16.random().uuidString
        await pair.ben.engine.noteSettings((0..<FixedChoices.messagesHiddenSyncedMarks).map { _ in .hideMessage(full, ID16.random().uuidString, true) })
        await pair.ben.engine.setHidden(true, messageID: first, conversationID: c)
        try await eventually("hidden here") { await pair.ben.engine.messages(conversationID: c, limit: 50).items.first { $0.id == first }?.isHidden == true }
        let store = try #require(await pair.ben.engine.store)
        let localOnly = try await store.read { db in try db.int("SELECT local_only FROM hidden_mark WHERE message = ?", [first]) }
        #expect(localOnly == 1)
        await pair.ben.engine.applySettings(["hidden": [String: Any]()], pendingSeen: [])
        #expect(await pair.ben.engine.messages(conversationID: c, limit: 50).items.first { $0.id == first }?.isHidden == true)
        await pair.stop()
    }

    /// A Hide the store did not take stays covered, however long (fail closed). An Unhide it did
    /// not take ends at once: the store's word, covered, wins.
    @MainActor @Test func aHideTheStoreDidNotTakeStaysCovered() async throws {
        let pair = try await Pair.make()
        let service = MessagesService(backend: pair.ben.engine)
        try await eventually("ready") { await MainActor.run { service.account.isReady } }
        // Ids the engine can't take: as a write that failed.
        let chat = "not-a-chat", message = "not-a-message"
        service.setHidesMedia(true, conversationID: chat)
        service.setHidden(true, messageID: message, conversationID: chat)
        try await Task.sleep(for: .seconds(FixedChoices.messagesHiddenAheadSeconds * 6))
        #expect(service.hidesMediaAhead[chat] == true)
        #expect(service.hiddenAhead[message]?.hidden == true)
        #expect(service.hidesAhead(in: chat, published: false))
        service.setHidden(false, messageID: message, conversationID: chat)
        try await eventually("a failed unhide falls back to the store") { await MainActor.run { service.hiddenAhead[message] == nil } }
        await pair.stop()
    }

    @MainActor @Test func aHideEndsOnlyWhenTheListAndTheThreadShowIt() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        let service = MessagesService(backend: pair.ben.engine)
        let secret = await pair.ana.send("the secret", in: c)
        try await eventually("ben has it") { await MainActor.run { service.conversations.first { $0.id == c }?.preview == "the secret" } }
        let thread = service.thread(for: c)
        try await eventually("the thread has it") { await MainActor.run { thread.message(secret) != nil } }
        service.setHidden(true, messageID: secret, conversationID: c)
        var ended = false
        for _ in 0..<200 where !ended {
            let row = service.conversations.first { $0.id == c }
            if service.hiddenAhead[secret.lowercased()] == nil {
                ended = true
                #expect(row?.preview == HiddenLines.message && row?.previewIsHidden == true)
                #expect(thread.message(secret)?.isHidden == true)
            } else {
                #expect(service.hidesAhead(in: c, published: row?.hidesMedia ?? false))
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(ended)
        await pair.stop()
    }

    /// Its list carries the marks; without them the ahead value would be checked for ever.
    @MainActor @Test func aHideInThePreviewEnds() async throws {
        let service = MessagesService.preview()
        try await eventually("the list") { await MainActor.run { !service.conversations.isEmpty } }
        let c = try #require(service.conversations.first).id
        let thread = service.thread(for: c)
        try await eventually("the thread") { await MainActor.run { thread.isLoaded && !thread.messages.isEmpty } }
        let target = try #require(thread.messages.last { item in
            if case .text = item.content { return true }
            return false
        })
        service.setHidden(true, messageID: target.id, conversationID: c)
        service.setHidesMedia(true, conversationID: c)
        try await eventually("both end") {
            await MainActor.run { service.hiddenAhead.isEmpty && service.hidesMediaAhead.isEmpty }
        }
        #expect(service.conversations.first { $0.id == c }?.hiddenMessageIDs.contains(target.id) == true)
    }

    /// The service then keeps a Hide covered and ends an Unhide at once.
    @Test func aChangeWithNoStoreIsNotKept() async throws {
        let d = await TestDevice.make(transport: FakeServer(), baseURL: URL(string: "https://fake.invalid")!, secret: "x")
        let c = ID16.random().uuidString
        #expect(await d.engine.setHidesMedia(true, conversationID: c) == false)
        #expect(await d.engine.setHidden(true, messageID: ID16.random().uuidString, conversationID: c) == false)
        #expect(await d.engine.noteSettings([.pin(c, true)]) == false)
        #expect(await d.engine.noteSettings([]) == true)
    }
}

private actor Captured {
    private(set) var values: [Bool] = []
    func add(_ value: Bool) { values.append(value) }
}
