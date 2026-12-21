import BrowserCore
import Foundation
import PlainSQLite
@testable import Messages
import MessagesCore
import Testing

/// Sending, notifications' sends and read state (docs/research/messages-review-2026-12-05.md,
/// package 5): what reaches people, what tries again by itself, and what the counts say.
@Suite(.serialized) struct DeliveryTests {
    /// M4: a card carries only an https page. An http link goes as text, and reaches the other side.
    @Test func httpLinkGoesAsText() async throws {
        let pair = try await Pair.make()
        let id = Identifiers.makeClientID(nowMs: await pair.ana.engine.nowMs).uuidString
        let card = MessageCard(url: URL(string: "http://example.com/page")!, title: "A page")
        #expect(await pair.ana.engine.send(OutgoingMessage(text: "", card: card), id: id, sentAt: Date(), conversationID: pair.conversation))
        try await eventually("Ben gets the link") { await pair.ben.texts(in: pair.conversation) == ["http://example.com/page"] }
        // A note with it keeps the note, the link under it.
        let note = Identifiers.makeClientID(nowMs: await pair.ana.engine.nowMs).uuidString
        await pair.ana.engine.send(OutgoingMessage(text: "look", card: card), id: note, sentAt: Date(), conversationID: pair.conversation)
        try await eventually("Ben gets the note") { await pair.ben.texts(in: pair.conversation).last == "look\nhttp://example.com/page" }
        await pair.stop()
    }

    /// M5: with Plain in the background the send loop is off; an inline reply runs the outbox
    /// itself and the message leaves.
    @Test func backgroundSendDelivers() async throws {
        let pair = try await Pair.make()
        // A background launch: no loops run.
        await Self.background(pair.ana)
        let id = await pair.ana.send("from the lock screen", in: pair.conversation)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await pair.ana.item("from the lock screen", in: pair.conversation)?.delivery == .sending)
        #expect(await pair.ana.engine.sendDueNow(within: 5))
        let delivery = await pair.ana.item("from the lock screen", in: pair.conversation)?.delivery
        #expect(delivery == .sent || delivery == .delivered || delivery == .read)
        try await eventually("Ben gets it") { await pair.ben.texts(in: pair.conversation) == ["from the lock screen"] }
        _ = id
        await pair.stop()
    }

    /// M5: a reply to a conversation this device has not read from its queue yet (the push showed
    /// its first message while Plain was closed) reads the queue, then stores and sends.
    @Test func replyToAConversationNotYetStored() async throws {
        let pair = try await Pair.make()
        await Self.background(pair.ben)
        let group = try await pair.ana.engine.createGroup(name: "", memberAccountIDs: [await pair.ben.accountID])
        let store = try #require(await pair.ben.engine.store)
        #expect(((try? await store.read { db in try db.int("SELECT 1 FROM conversation WHERE server_id = ?", [group]) }) ?? nil) == nil)
        let id = Identifiers.makeClientID(nowMs: await pair.ben.engine.nowMs).uuidString
        #expect(await pair.ben.engine.send(OutgoingMessage(text: "on my way"), id: id, sentAt: Date(), conversationID: group))
        #expect(await pair.ben.engine.sendDueNow(within: 5))
        try await eventually("Ana gets the reply") { await pair.ana.texts(in: group).last == "on my way" }
        await pair.stop()
    }

    /// The stream stops with the loops: a row that reaches it after that, while it is still busy
    /// with an earlier one, waits for the queue instead of being taken in the background.
    @Test func aStoppedStreamTakesNoMoreRows() async throws {
        let pair = try await Pair.make()
        // Ben is idle first: his receipt for this one comes after his last acknowledgement.
        _ = await pair.ana.send("first", in: pair.conversation)
        try await eventually("delivered") { await pair.ana.item("first", in: pair.conversation)?.delivery == .delivered }
        await pair.server.hold("/v1/queue/ack", of: "ben")
        _ = await pair.ana.send("busy", in: pair.conversation)
        // Stored, and its batch waits on its acknowledgement (an earlier batch held there would
        // keep "busy" from being stored).
        try await eventually("Ben is busy acknowledging") {
            let held = await pair.server.waitingCount("/v1/queue/ack") > 0
            let texts = await pair.ben.texts(in: pair.conversation)
            return held && texts == ["first", "busy"]
        }
        await Self.background(pair.ben)
        _ = await pair.ana.send("after", in: pair.conversation)
        try await eventually("on the server") { await pair.ana.item("after", in: pair.conversation)?.delivery ?? .sending >= .sent }
        await pair.server.release("/v1/queue/ack")
        // The rest of Ben's batch is local; a row taken after it would be stored within this.
        try await Task.sleep(for: .milliseconds(500))
        #expect(await pair.ben.texts(in: pair.conversation) == ["first", "busy"])
        // In the foreground again, the queue brings it.
        await pair.ben.engine.setActive(true)
        try await eventually("it comes with the queue") { await pair.ben.texts(in: pair.conversation) == ["first", "busy", "after"] }
        await pair.stop()
    }

    /// Minor: a message that waited (Plain closed) past the give-up time gets its tries before it
    /// says "Not Delivered", and goes once the network answers.
    @Test func oldMessageTriesBeforeGivingUp() async throws {
        let pair = try await Pair.make()
        await Self.background(pair.ana)
        _ = await pair.ana.send("written on the train", in: pair.conversation)
        pair.clock.advance(FixedChoices.messagesOutboxGiveUpAfter + 60)
        await pair.server.fail("/v1/bundles", times: 2)
        await pair.ana.engine.setActive(true)
        try await eventually("delivered") { await pair.ben.texts(in: pair.conversation) == ["written on the train"] }
        #expect(await pair.ana.item("written on the train", in: pair.conversation)?.delivery ?? .failed != .failed)
        await pair.stop()
    }

    /// Minor: "Not Delivered" for want of an answer tries again by itself when the connection is back.
    @Test func unansweredRetriesOnConnect() async throws {
        let pair = try await Pair.make()
        await pair.server.fail("/v1/bundles", times: 100)
        _ = await pair.ana.send("no signal", in: pair.conversation)
        try await eventually("gave up", seconds: 20) {
            pair.clock.advance(60)
            await pair.ana.engine.wakeOutbox()
            return await pair.ana.item("no signal", in: pair.conversation)?.delivery == .failed
        }
        await pair.server.fail("/v1/bundles", times: 0)
        await pair.ana.engine.didConnect()
        try await eventually("delivered after the connection came back") { await pair.ben.texts(in: pair.conversation) == ["no signal"] }
        await pair.stop()
    }

    /// Bug audit D3: a reaction made offline to a message days old gives up for want of an
    /// answer, and still goes by itself when the connection is back. Its day counts from the
    /// tap, not from the old message it names.
    @Test func anOfflineReactionToAnOldMessageRetriesOnConnect() async throws {
        let pair = try await Pair.make()
        _ = await pair.ana.send("last week", in: pair.conversation)
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation) == ["last week"] }
        pair.clock.advance(7 * 24 * 60 * 60)
        let id = try #require(await pair.ben.item("last week", in: pair.conversation)?.id)
        await pair.server.fail("/v1/bundles", times: 100)
        try await pair.ben.engine.react(emoji: "👍", messageID: id, conversationID: pair.conversation)
        try await eventually("gave up", seconds: 20) {
            pair.clock.advance(60)
            await pair.ben.engine.wakeOutbox()
            return await Self.count(pair.ben, "SELECT count(*) FROM outbox WHERE kind = 3 AND state = 3 AND last_error = 'no_answer'") == 1
        }
        await pair.server.fail("/v1/bundles", times: 0)
        await pair.ben.engine.didConnect()
        try await eventually("Ana sees the reaction") { await pair.ana.item("last week", in: pair.conversation)?.reactions.count == 1 }
        await pair.stop()
    }

    /// Codex r1 on D3: a reaction that gave up for want of an answer, then replaced by a later
    /// tap that went, is never sent again on connect: it could win over the later one.
    @Test func aReactionALaterTapReplacedIsNotSentAgain() async throws {
        let pair = try await Pair.make()
        _ = await pair.ana.send("pick one", in: pair.conversation)
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation) == ["pick one"] }
        let id = try #require(await pair.ben.item("pick one", in: pair.conversation)?.id)
        await pair.server.fail("/v1/bundles", times: 100)
        try await pair.ben.engine.react(emoji: "👍", messageID: id, conversationID: pair.conversation)
        try await eventually("gave up", seconds: 20) {
            pair.clock.advance(60)
            await pair.ben.engine.wakeOutbox()
            return await Self.count(pair.ben, "SELECT count(*) FROM outbox WHERE kind = 3 AND state = 3 AND last_error = 'no_answer'") == 1
        }
        await pair.server.fail("/v1/bundles", times: 0)
        try await pair.ben.engine.react(emoji: "❤️", messageID: id, conversationID: pair.conversation)
        try await eventually("Ana sees the later tap") {
            await pair.ana.item("pick one", in: pair.conversation)?.reactions.map(\.emoji) == ["❤️"]
        }
        // Anything Ben sends from here waits at the server, so a resent tap would still be queued.
        await pair.server.holdBundles(of: "ben", true)
        await pair.ben.engine.didConnect()
        #expect(await Self.count(pair.ben, "SELECT count(*) FROM outbox WHERE kind = 3") == 0)
        await pair.server.holdBundles(of: "ben", false)
        #expect(await pair.ana.item("pick one", in: pair.conversation)?.reactions.map(\.emoji) == ["❤️"])
        await pair.stop()
    }

    /// Bug audit W9: a reaction the server refuses for good has no Retry. It goes from the
    /// message and from the outbox, never shown as sent.
    @Test func aReactionRefusedForGoodGoesFromTheMessage() async throws {
        let pair = try await Pair.make()
        _ = await pair.ana.send("hi", in: pair.conversation)
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation) == ["hi"] }
        let id = try #require(await pair.ben.item("hi", in: pair.conversation)?.id)
        await pair.server.refuse("/v1/bundles", times: 1, status: 400, code: "malformed")
        try await pair.ben.engine.react(emoji: "👍", messageID: id, conversationID: pair.conversation)
        try await eventually("refused and gone") { await Self.count(pair.ben, "SELECT count(*) FROM outbox WHERE kind = 3") == 0 }
        #expect(await Self.count(pair.ben, "SELECT count(*) FROM reaction") == 0)
        #expect(await pair.ben.item("hi", in: pair.conversation)?.reactions.isEmpty == true)
        await pair.stop()
    }

    /// W9 follow-up: a new emoji the server refuses for good puts back the one it had, not
    /// nothing; and a removal refused for good puts the emoji back.
    @Test func aChangedReactionRefusedForGoodPutsTheEarlierOneBack() async throws {
        let pair = try await Pair.make()
        _ = await pair.ana.send("hi", in: pair.conversation)
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation) == ["hi"] }
        let id = try #require(await pair.ben.item("hi", in: pair.conversation)?.id)
        try await pair.ben.engine.react(emoji: "👍", messageID: id, conversationID: pair.conversation)
        try await eventually("Ana sees 👍") { await pair.ana.item("hi", in: pair.conversation)?.reactions.map(\.emoji) == ["👍"] }
        try await eventually("Ben's 👍 confirmed") { await Self.count(pair.ben, "SELECT count(*) FROM outbox WHERE kind = 3") == 0 }

        await pair.server.refuse("/v1/bundles", times: 1, status: 400, code: "malformed")
        try await pair.ben.engine.react(emoji: "❤️", messageID: id, conversationID: pair.conversation)
        try await eventually("refused and gone") { await Self.count(pair.ben, "SELECT count(*) FROM outbox WHERE kind = 3") == 0 }
        #expect(await pair.ben.item("hi", in: pair.conversation)?.reactions.map(\.emoji) == ["👍"], "the confirmed 👍 is back")

        await pair.server.refuse("/v1/bundles", times: 1, status: 400, code: "malformed")
        try await pair.ben.engine.react(emoji: nil, messageID: id, conversationID: pair.conversation)
        try await eventually("removal refused and gone") { await Self.count(pair.ben, "SELECT count(*) FROM outbox WHERE kind = 3") == 0 }
        #expect(await pair.ben.item("hi", in: pair.conversation)?.reactions.map(\.emoji) == ["👍"], "a refused removal leaves 👍")
        #expect(await pair.ana.item("hi", in: pair.conversation)?.reactions.map(\.emoji) == ["👍"])
        await pair.stop()
    }

    /// W9 follow-up, Codex r1: two taps queued one after the other, both refused for good. The
    /// first one's refusal hands its own fallback to the second, so the confirmed 👍 comes back,
    /// not the refused ❤️.
    @Test func twoQueuedReactionsRefusedForGoodPutTheConfirmedOneBack() async throws {
        let pair = try await Pair.make()
        _ = await pair.ana.send("hi", in: pair.conversation)
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation) == ["hi"] }
        let id = try #require(await pair.ben.item("hi", in: pair.conversation)?.id)
        try await pair.ben.engine.react(emoji: "👍", messageID: id, conversationID: pair.conversation)
        try await eventually("Ben's 👍 confirmed") { await Self.count(pair.ben, "SELECT count(*) FROM outbox WHERE kind = 3") == 0 }
        await Self.background(pair.ben)
        try await pair.ben.engine.react(emoji: "❤️", messageID: id, conversationID: pair.conversation)
        try await pair.ben.engine.react(emoji: "😂", messageID: id, conversationID: pair.conversation)
        #expect(await Self.count(pair.ben, "SELECT count(*) FROM outbox WHERE kind = 3") == 2)
        await pair.server.refuse("/v1/bundles", times: 2, status: 400, code: "malformed")
        _ = await pair.ben.engine.sendDueNow(within: 5)
        try await eventually("both refused and gone") { await Self.count(pair.ben, "SELECT count(*) FROM outbox WHERE kind = 3") == 0 }
        #expect(await pair.ben.item("hi", in: pair.conversation)?.reactions.map(\.emoji) == ["👍"])
        await pair.stop()
    }

    /// Bug audit W9, an upgraded store: a reaction an earlier build kept as refused goes on the
    /// next connect, and a second connect finds nothing more to do.
    @Test func aReactionAnEarlierBuildKeptAsRefusedGoesOnConnect() async throws {
        let pair = try await Pair.make()
        _ = await pair.ana.send("hi", in: pair.conversation)
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation) == ["hi"] }
        let id = try #require(await pair.ben.item("hi", in: pair.conversation)?.id)
        await Self.background(pair.ben)
        await pair.server.fail("/v1/bundles", times: 100)
        try await pair.ben.engine.react(emoji: "👍", messageID: id, conversationID: pair.conversation)
        _ = try await pair.ben.engine.store?.write { db in
            try db.execute(sql: "UPDATE outbox SET state = 3, last_error = 'not_member' WHERE kind = 3")
        }
        #expect(await Self.count(pair.ben, "SELECT count(*) FROM reaction") == 1)
        for _ in 0..<2 { await pair.ben.engine.didConnect() }
        #expect(await Self.count(pair.ben, "SELECT count(*) FROM outbox WHERE kind = 3") == 0)
        #expect(await Self.count(pair.ben, "SELECT count(*) FROM reaction") == 0)
        await pair.stop()
    }

    private static func count(_ d: TestDevice, _ sql: String) async -> Int64 {
        (try? await d.engine.store?.read { db in try db.int(sql) ?? 0 }) ?? -1
    }

    /// M23: a push token the server did not take is sent again on the next connect.
    @Test func pushTokenRetriesOnConnect() async throws {
        let pair = try await Pair.make()
        await pair.server.refuse("PUT /v1/devices/me/push", times: 1, status: 503, code: "unavailable")
        await pair.ana.engine.registerPushToken(Data(repeating: 7, count: 32), sandbox: true)
        #expect(await pair.server.count("PUT /v1/devices/me/push") == 1)
        #expect(await pair.ana.engine.pushSentKey == nil)
        await pair.ana.engine.didConnect()
        #expect(await pair.server.count("PUT /v1/devices/me/push") == 2)
        #expect(await pair.ana.engine.pushSentKey != nil)
        // Taken: the next connect leaves it alone.
        await pair.ana.engine.didConnect()
        #expect(await pair.server.count("PUT /v1/devices/me/push") == 2)
        await pair.stop()
    }

    /// M24: a read position that did not reach the server goes again on the next connect.
    @Test func readPositionResends() async throws {
        let pair = try await Pair.make()
        _ = await pair.ana.send("one", in: pair.conversation)
        try await eventually("unread") { await pair.ben.probe.conversations.first?.unreadCount == 1 }
        await pair.server.fail("/read", times: 1)
        await pair.ben.engine.markRead(conversationID: pair.conversation)
        let sent: @Sendable () async -> Int64 = { await Self.readSent(pair.ben, pair.conversation) }
        #expect(await sent() == 0)
        await pair.ben.engine.didConnect()
        try await eventually("resent") { await sent() > 0 }
        await pair.stop()
    }

    /// M24: the unread summary moves this device's read state to the account's (read on another
    /// device while this one was away), from its counts and from the account's read positions.
    @Test func unreadSummaryMovesReadState() async throws {
        let pair = try await Pair.make()
        _ = await pair.ana.send("one", in: pair.conversation)
        _ = await pair.ana.send("two", in: pair.conversation)
        try await eventually("unread") { await pair.ben.probe.conversations.first?.unreadCount == 2 }
        // Listed: the account read the first one elsewhere.
        let latest = await pair.ben.engine.messages(conversationID: pair.conversation, limit: 10).latestSeq
        await pair.server.setUnread("ben", [
            "badge": 1,
            "conversations": [["id": pair.conversation, "unread": 1, "pings": 0, "read_seq": latest - 1, "last_seq": latest]],
        ])
        await pair.ben.engine.refreshUnread()
        try await eventually("one left") { await pair.ben.probe.conversations.first?.unreadCount == 1 }
        // Left out with no position (a muted conversation, a count that expired): nothing changes.
        await pair.server.setUnread("ben", ["badge": 0, "conversations": []])
        await pair.ben.engine.refreshUnread()
        try await Task.sleep(for: .milliseconds(100))
        #expect(await pair.ben.probe.conversations.first?.unreadCount == 1)
        // Left out, with the account's position: read through it.
        await pair.server.setUnread("ben", ["badge": 0, "conversations": [], "reads": [["id": pair.conversation, "seq": latest]]])
        await pair.ben.engine.refreshUnread()
        try await eventually("read") { await pair.ben.probe.conversations.first?.unreadCount == 0 }
        await pair.stop()
    }

    /// M24: a message at or below the read position (read on another device first) is not unread.
    @Test func unreadCounterIsGuarded() async throws {
        let pair = try await Pair.make()
        _ = await pair.ana.send("hello", in: pair.conversation)
        try await eventually("unread") { await pair.ben.probe.conversations.first?.unreadCount == 1 }
        await pair.ben.engine.markRead(conversationID: pair.conversation)
        try await eventually("read") { await pair.ben.probe.conversations.first?.unreadCount == 0 }
        // The account read past the next message before it arrived here.
        guard let id = ID16(uuidString: pair.conversation) else { return }
        await pair.ben.engine.noteAccountRead(id, seq: 1_000)
        _ = await pair.ana.send("already read", in: pair.conversation)
        try await eventually("arrived") { await pair.ben.texts(in: pair.conversation).last == "already read" }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await pair.ben.probe.conversations.first?.unreadCount == 0)
        await pair.stop()
    }

    /// Minor: a muted conversation keeps its own count but raises no badge.
    @MainActor @Test func mutedRaisesNoBadge() async throws {
        let pair = try await Pair.make()
        let service = MessagesService(backend: pair.ben.engine)
        _ = await pair.ana.send("psst", in: pair.conversation)
        try await eventually("counted") { await MainActor.run { service.unreadCount == 1 } }
        try await pair.ben.engine.setMuted(until: .distantFuture, conversationID: pair.conversation)
        try await eventually("muted, not counted") {
            await MainActor.run { service.conversations.first?.unreadCount == 1 && service.unreadCount == 0 }
        }
        await pair.stop()
    }

    /// Minor: a send the store does not take says "Not Delivered" (never "Sending" forever).
    @MainActor @Test func unsavedSendFails() async throws {
        let pair = try await Pair.make()
        let service = MessagesService(backend: pair.ana.engine)
        try await eventually("ready") { await MainActor.run { service.account.isReady } }
        let nowhere = ID16.random().uuidString
        let thread = service.thread(for: nowhere)
        let id = service.send(OutgoingMessage(text: "into the void"), in: nowhere)
        try await eventually("not delivered") { await MainActor.run { thread.message(id)?.delivery == .failed } }
        // Cancel takes it away.
        service.deleteLocally(try #require(thread.message(id)))
        try await eventually("cancelled") { await MainActor.run { thread.message(id) == nil } }
        await pair.stop()
    }

    /// M29: a group's creation and its name show as notice rows, in place.
    @Test func groupNoticesShow() async throws {
        let pair = try await Pair.make()
        let ben = await pair.ben.accountID
        let group = try await pair.ana.engine.createGroup(name: "Trip", memberAccountIDs: [ben])
        _ = await pair.ana.send("packed?", in: group)
        try await eventually("Ben sees the notices and the message") {
            let items = await pair.ben.engine.messages(conversationID: group, limit: 50).items
            let notices = items.compactMap { item -> MessageItem.Notice? in if case .notice(let n) = item.content { n } else { nil } }
            return notices.contains(.created) && notices.contains(.renamed("Trip")) && items.last?.text == "packed?"
        }
        let items = await pair.ben.engine.messages(conversationID: group, limit: 50).items
        #expect(items.first.map { if case .notice(.created) = $0.content { true } else { false } } == true)
        #expect(items.first?.sender.accountID == (await pair.ana.accountID))
        // Notices are never the list's preview, never unread.
        try await eventually("preview") { await pair.ben.probe.conversations.first { $0.id == group }?.preview == "packed?" }
        await pair.stop()
    }

    /// M29: a conversation nothing can be sent in says why.
    @Test func readOnlyReasons() async throws {
        let pair = try await Pair.make()
        // Ben's side of the DM Ana made: its one change is Ana's.
        let store = try #require(await pair.ben.engine.store)
        let reason: @Sendable () async -> ConversationSummary.ReadOnlyReason? = { await pair.ben.probe.conversations.first { $0.id == pair.conversation }?.readOnlyReason }
        try await eventually("Ben has the conversation") {
            ((try? await store.read { db in try db.int("SELECT 1 FROM conversation WHERE server_id = ?", [pair.conversation]) }) ?? nil) != nil
        }
        try await store.write { db in try db.execute(sql: "UPDATE conversation SET state = 4 WHERE server_id = ?", arguments: [pair.conversation]) }
        await pair.ben.engine.publishAll()
        try await eventually("unverifiable") { await reason() == .unverifiable }
        // Left by an admin's remove (the last change is someone else's).
        try await store.write { db in try db.execute(sql: "UPDATE conversation SET state = 2 WHERE server_id = ?", arguments: [pair.conversation]) }
        await pair.ben.engine.publishAll()
        try await eventually("removed") { await reason() == .removed }
        await pair.stop()
    }

    /// Plain in the background, as after a launch iOS made for a notification: nothing runs.
    private static func background(_ device: TestDevice) async {
        await device.engine.setActive(false)
        await device.engine.stopLoops()
    }

    private static func readSent(_ device: TestDevice, _ conversation: String) async -> Int64 {
        let store = await device.engine.store
        return ((try? await store?.read { db in
            try db.int("SELECT read_seq_sent FROM conversation WHERE server_id = ?", [conversation])
        }) ?? nil) ?? 0
    }
}
