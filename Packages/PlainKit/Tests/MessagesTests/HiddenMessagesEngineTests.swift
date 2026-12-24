import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Hidden messages in the engine (docs/state-rules.md, "Messages: hidden messages"): a mark and
/// Hide Media are this account's own, shown in the list, the items and the quotes; the other
/// person is never told.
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

        // The newest message hidden: the list says only "Hidden message".
        let second = await pair.ana.send("another secret", in: c)
        try await eventually("ben has the second") { await pair.ben.texts(in: c).last == "another secret" }
        await pair.ben.engine.setHidden(true, messageID: second, conversationID: c)
        try await eventually("the list line") { await pair.ben.probe.conversations.first { $0.id == c }?.preview == HiddenLines.message }

        // Ana's side changes in nothing.
        try await Task.sleep(for: .milliseconds(200))
        #expect(await pair.ana.engine.messages(conversationID: c, limit: 50).items.allSatisfy { !$0.isHidden })
        #expect(await pair.ana.probe.conversations.first { $0.id == c }?.preview == "another secret")

        // Unhide: the line and the quote come back.
        await pair.ben.engine.setHidden(false, messageID: second, conversationID: c)
        await pair.ben.engine.setHidden(false, messageID: secret, conversationID: c)
        try await eventually("unhidden") { await pair.ben.probe.conversations.first { $0.id == c }?.preview == "another secret" }
        // Both unhides were written when they returned: a settings sync applying its record
        // meanwhile no longer puts the first one's mark back (`anUnhideNotedWhileARecordAppliesIsKept`).
        #expect(await pair.ben.engine.messages(conversationID: c, limit: 50).items.first { $0.id == reply }?.reply?.isHidden == false)
        await pair.stop()
    }

    /// A push names its message by its place in the chat: that message's line, never another
    /// unread one's, and no line at all while it is hidden (docs/research/in-app-notices.md).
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

        // Hide Media and a hidden message hold back their own message only.
        await ben.setHidesMedia(true, conversationID: c)
        await ben.setHidden(true, messageID: second, conversationID: c)
        #expect(await ben.pushedMessage(conversationID: c, seq: three) == .message(cardID, line: nil, carriesMedia: true))
        #expect(await ben.pushedMessage(conversationID: c, seq: two) == .message(secondID, line: nil, carriesMedia: false))
        #expect(await ben.pushedMessage(conversationID: c, seq: one) == .message(firstID, line: "first", carriesMedia: false))

        let own = await pair.ben.send("mine", in: c)
        try await eventually("ana has it") { await pair.ana.texts(in: c).contains("mine") }
        #expect(await ben.pushedMessage(conversationID: c, seq: try await seq(own)) == .over, "one's own")

        // Read on any device: over.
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
        // A card in a Hide Media chat is hidden by the chat, not marked.
        #expect(await pair.ben.engine.messages(conversationID: c, limit: 50).items.first { $0.id == id }?.isHidden == false)
        await pair.ben.engine.setHidesMedia(false, conversationID: c)
        try await eventually("the line comes back") {
            let row = await pair.ben.probe.conversations.first { $0.id == c }
            return row?.hidesMedia == false && row?.preview != HiddenLines.link
        }
        #expect(await pair.ana.probe.conversations.first { $0.id == c }?.hidesMedia == false)
        await pair.stop()
    }

    /// A sync or an arriving conversation reads the pending changes, then applies the record on
    /// top. Hide Media turned on in between is not written over (it stayed off until the next
    /// sync; lane flaky-load, seen as `hideMediaNamesTheKindInTheList` failing under load).
    @Test func aRecordAppliedAfterHideMediaKeepsIt() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        try await pair.ben.engine.closeForTest()
        // The account's record can't be reached: the change stays pending on the phone.
        await pair.server.fail("/account/settings", times: 1_000)
        #expect(await pair.ben.engine.setHidesMedia(true, conversationID: c))
        // The record as a caller that read the pending list before the change would apply it.
        await pair.ben.engine.applySettings([:], pendingSeen: [])
        let store = try #require(await pair.ben.engine.store)
        let server = try #require(ID16(uuidString: c)).uuidString
        let hides = try await store.read { db in try db.int("SELECT hides_media FROM conversation WHERE server_id = ?", [server]) }
        #expect(hides == 1)
        await pair.stop()
    }

    /// A sync reads the pending list, then applies the account's record with it on top. An
    /// unhide noted in between was written over: the message showed hidden again until the next
    /// sync's round trip (`aMarkCovers…` and CommentMentions test39 read it so under load; lane
    /// ci-green-2). Only the hides and unhides noted since the caller's read go on top, once.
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
        // Another phone's mark in the record: the apply must mirror it (it ran, and not as a no-op).
        let elsewhere = ID16.random().uuidString
        // The sync's read of the pending list, then the unhide, then its record (still with the mark).
        let seen = await pair.ben.engine.pendingSettings()
        #expect(await pair.ben.engine.setHidden(false, messageID: secret, conversationID: c))
        try #require(await pair.ben.engine.applySettings(["hidden": [c: [secret, elsewhere]]], pendingSeen: seen))
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM hidden_mark WHERE message = ?", [elsewhere]) } == 1)
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM hidden_mark WHERE message = ?", [secret]) } == 0, "the unhide noted after the sync's read stays")
        // A hide noted the same way stays too.
        let seenAgain = await pair.ben.engine.pendingSettings()
        #expect(await pair.ben.engine.setHidden(true, messageID: secret, conversationID: c))
        try #require(await pair.ben.engine.applySettings(["hidden": [String: Any]()], pendingSeen: seenAgain))
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM hidden_mark WHERE message = ?", [elsewhere]) } == 0)
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM hidden_mark WHERE message = ?", [secret]) } == 1, "the hide noted after the sync's read stays")
        await pair.stop()
    }

    /// The record the sync applies is full (another phone took the last place) and a hide is
    /// noted after the sync read the pending list: the record cannot take it, so it stays on this
    /// phone (`local_only`), never dropped (Codex round 1 on ci-green-2 slice B).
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
        // Unhidden after that, before the next sync applies: gone here too.
        let seenAgain = await pair.ben.engine.pendingSettings()
        #expect(await pair.ben.engine.setHidden(false, messageID: secret, conversationID: c))
        try #require(await pair.ben.engine.applySettings(["hidden": [full: others]], pendingSeen: seenAgain))
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM hidden_mark WHERE message = ?", [secret]) } == 0)
        await pair.stop()
    }

    /// A sync whose written record could not take a hide keeps it on this phone (`keepOverflow`),
    /// from the pending list it read. An unhide noted since wins: the mark is not made again
    /// after the person took it away (Codex round 2 on ci-green-2 slice B).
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
        // The record as written by the sync that read `written`: full, without the hide.
        #expect(await pair.ben.engine.keepOverflow(written, missingFrom: ["hidden": [String: Any]()]))
        #expect(try await store.read { db in try db.int("SELECT count(*) FROM hidden_mark WHERE message = ?", [secret]) } == 0)
        await pair.stop()
    }

    /// A hide and its unhide both noted after a sync read the pending list, then the sync applies
    /// a full record: the hide is not kept (Codex round 2 on ci-green-2 slice B).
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

    /// A reapply (a conversation arrived) mirrors the last record with the pending list on top.
    /// Two hides pending where the record had room for one: the second stays on this phone, as a
    /// sync's adoption keeps it, never dropped (Codex on ci-green-2 slice B).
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

    /// A reapply asked for while a settings sync is under way runs after it, never between the
    /// sync's removal of the operations it wrote and its adoption of the record it wrote: there
    /// it mirrored the older record with nothing pending, and an unhide came undone (Codex on
    /// ci-green-2 slice B).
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

    /// A sync stores the record it wrote in the transaction that takes the written operations off
    /// the pending list: a successor session or a reapply in between read the older record with
    /// the unhide already gone from the list, and the message showed hidden again (Codex on
    /// ci-green-2 slice B).
    @Test func aSyncStoresTheRecordItWroteWithTheWrittenOperationsGone() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        let secret = await pair.ana.send("the secret", in: c)
        try await eventually("ben has it") { await pair.ben.texts(in: c) == ["the secret"] }
        #expect(await pair.ben.engine.setHidden(true, messageID: secret, conversationID: c))
        #expect(await pair.ben.engine.syncSettings())
        let store = try #require(await pair.ben.engine.store)
        // The stored record has the mark before the unhide.
        let before = try #require(try await store.read { db in try db.engineValue("settings.record") })
        #expect((((MessagesEngine.settingsJSON(before)["hidden"] as? [String: Any])?[c] as? [String]) ?? []).contains(secret))
        let seen = Captured(), acknowledged = Captured()
        await pair.ben.engine.setAfterSettingsWrittenForTests {
            // The record and the pending list in one read. A record missing or unreadable here
            // counts as wrong.
            let read = try? await store.read { db -> (Data?, Data?) in (try db.engineValue("settings.record"), try db.engineValue("settings.pending")) }
            var unhidePending = false
            if let pending = read?.1 {
                // Unreadable pending data counts as not acknowledged.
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

    /// The record stored here becomes newer while a sync builds on the older one it read: the
    /// sync's written record is older than the stored one. Nothing written leaves the pending list, nothing is adopted, the newer
    /// record and its mark stay, and the next sync builds on it (Codex rounds 2-3 on slice B2).
    @Test func anOlderWrittenRecordNeverReplacesANewerStoredOne() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        #expect(await pair.ben.engine.syncSettings())
        let store = try #require(await pair.ben.engine.store)
        let marked = ID16.random().uuidString
        let newer = MessagesEngine.settingsData(["gen": NSNumber(value: 1_000_000), "hidden": [c: [marked]]])
        // A pending pin to write, noted without the sync a change starts by itself.
        try await store.write { db in try MessagesEngine.keepSettings([.pin(c, true)], in: db) }
        // The sync has read what it builds on and waits for the account's record; the newer record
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
        // The next sync builds on the newer record: the pin is written and leaves the list.
        #expect(await pair.ben.engine.syncSettings())
        #expect(try await store.read { db in try db.engineValue("settings.pending") } == nil)
        #expect(await pair.ben.engine.knownGenerationForTests() > 1_000_000)
        await pair.stop()
    }

    /// The stored record read for an empty cache, then a sync's adoption fills the cache with a
    /// newer one before the read resumes: the read never replaces it (Codex on ci-green-2 slice B).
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

    /// Hides and unhides noted after a sync's read, before a full record applies: the cancelled
    /// one leaves no mark, the other stays on this phone (Codex on ci-green-2 slice B).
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
        // `a` was written and left the front meanwhile.
        #expect(Array(MessagesEngine.notedSince([a, b], now: [b, c, d])) == [c, d])
        // Everything read was written: all of it is new.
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
        // One more does not fit; the record is unchanged (the phone keeps it, `keepOverflow`).
        MessagesEngine.apply(.hideMessage(chat, ID16.random().uuidString, true), to: &record)
        #expect(((record["hidden"] as? [String: Any])?[chat] as? [String])?.count == ids.count)
    }

    @Test func aHideTheRecordCouldNotTakeStaysOnThisPhone() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        let first = await pair.ana.send("one", in: c)
        try await eventually("ben has it") { await pair.ben.texts(in: c) == ["one"] }
        // Another phone filled the record first: the hide that was written is not in it.
        await pair.ben.engine.keepOverflow([.hideMessage(c, first, true)], missingFrom: ["hidden": [String: Any]()])
        let store = try #require(await pair.ben.engine.store)
        #expect(try await store.read { db in try db.int("SELECT local_only FROM hidden_mark WHERE message = ?", [first]) } == 1)
        await pair.ben.engine.applySettings(["hidden": [String: Any]()], pendingSeen: [])
        #expect(await pair.ben.engine.messages(conversationID: c, limit: 50).items.first { $0.id == first }?.isHidden == true)
        // Another phone marks it too, with room: the mark is the account's now.
        await pair.ben.engine.applySettings(["hidden": [c: [first]]], pendingSeen: [])
        #expect(try await store.read { db in try db.int("SELECT local_only FROM hidden_mark WHERE message = ?", [first]) } == 0)
        await pair.stop()
    }

    @Test func pastTheRecordsLimitAMarkStaysOnThisPhone() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        let first = await pair.ana.send("one", in: c)
        try await eventually("ben has it") { await pair.ben.texts(in: c) == ["one"] }
        // The record is full: a made-up chat holds the limit's marks.
        let full = ID16.random().uuidString
        await pair.ben.engine.noteSettings((0..<FixedChoices.messagesHiddenSyncedMarks).map { _ in .hideMessage(full, ID16.random().uuidString, true) })
        await pair.ben.engine.setHidden(true, messageID: first, conversationID: c)
        try await eventually("hidden here") { await pair.ben.engine.messages(conversationID: c, limit: 50).items.first { $0.id == first }?.isHidden == true }
        let store = try #require(await pair.ben.engine.store)
        let localOnly = try await store.read { db in try db.int("SELECT local_only FROM hidden_mark WHERE message = ?", [first]) }
        #expect(localOnly == 1)
        // A record from the account keeps it.
        await pair.ben.engine.applySettings(["hidden": [String: Any]()], pendingSeen: [])
        #expect(await pair.ben.engine.messages(conversationID: c, limit: 50).items.first { $0.id == first }?.isHidden == true)
        await pair.stop()
    }

    /// A Hide the store did not take stays applied ahead: covered, however long (fail closed),
    /// never ended on time alone. An Unhide the store did not take ends at once: the store's
    /// word, covered, wins (Codex code round 5).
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

    /// A Hide set ahead ends only once the published list line and the open thread show it.
    @MainActor @Test func aHideEndsOnlyWhenTheListAndTheThreadShowIt() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        let service = MessagesService(backend: pair.ben.engine)
        let secret = await pair.ana.send("the secret", in: c)
        try await eventually("ben has it") { await MainActor.run { service.conversations.first { $0.id == c }?.preview == "the secret" } }
        let thread = service.thread(for: c)
        try await eventually("the thread has it") { await MainActor.run { thread.message(secret) != nil } }
        service.setHidden(true, messageID: secret, conversationID: c)
        // Every look until it ends: covered ahead, or covered in what is published.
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

    /// Codex code round 8 (minor): the preview backend's list carries the marks, so a Hide or
    /// Hide Media made in a fixtures run ends its ahead value instead of checking for ever.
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

    /// Merge review (write-errors-core): with no store a Hide or Hide Media is not reported as
    /// kept, so the service keeps a Hide covered and ends an Unhide at once.
    @Test func aChangeWithNoStoreIsNotKept() async throws {
        // A phone that never signed in: no store.
        let d = await TestDevice.make(transport: FakeServer(), baseURL: URL(string: "https://fake.invalid")!, secret: "x")
        let c = ID16.random().uuidString
        #expect(await d.engine.setHidesMedia(true, conversationID: c) == false)
        #expect(await d.engine.setHidden(true, messageID: ID16.random().uuidString, conversationID: c) == false)
        #expect(await d.engine.noteSettings([.pin(c, true)]) == false)
        #expect(await d.engine.noteSettings([]) == true)
    }
}

/// Values a hook saw, in order.
private actor Captured {
    private(set) var values: [Bool] = []
    func add(_ value: Bool) { values.append(value) }
}
