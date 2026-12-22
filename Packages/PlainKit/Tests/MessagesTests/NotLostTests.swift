import BrowserCore
import Foundation
import PlainSQLite
@testable import Messages
import MessagesCore
import Testing

/// Nothing lost without notice (docs/research/messages-review-2026-12-06.md, package 2): Read for
/// what lands on screen, replies from generic notification rows, unsends after no answer, and
/// the stream's handle, acknowledgements, "visible" signal and badge.
@Suite(.serialized) struct NotLostTests {
    /// N2: a message that lands in the conversation on screen is read there, and its sender sees
    /// Read, not Delivered.
    @Test func readWhileOpenSendsRead() async throws {
        let pair = try await Pair.make()
        _ = await pair.ana.send("first", in: pair.conversation)
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation) == ["first"] }
        await pair.ben.engine.setVisible(true, conversationID: pair.conversation)
        try await eventually("opened, read") { await pair.ana.item("first", in: pair.conversation)?.delivery == .read }
        _ = await pair.ana.send("while you look", in: pair.conversation)
        _ = await pair.ana.send("and again", in: pair.conversation)
        try await eventually("read as they land") {
            let a = await pair.ana.item("while you look", in: pair.conversation)?.delivery
            let b = await pair.ana.item("and again", in: pair.conversation)?.delivery
            return a == .read && b == .read
        }
        #expect(await pair.ben.probe.conversations.first { $0.id == pair.conversation }?.unreadCount == 0)
        await pair.stop()
    }

    /// N5: a send that gave up for want of an answer may still have reached the server. Unsent
    /// afterwards, the identical bundle goes again and the unsend follows it.
    @Test func unsendAfterGivingUpReachesThem() async throws {
        let pair = try await Pair.make()
        _ = await pair.ana.send("hi", in: pair.conversation)
        try await eventually("Ben has hi") { await pair.ben.texts(in: pair.conversation) == ["hi"] }
        await Self.background(pair.ana)
        // The server takes every bundle and every answer is lost.
        await pair.server.loseAnswer("/v1/bundles", times: 1_000)
        let id = await pair.ana.send("oops", in: pair.conversation)
        try await eventually("gave up", seconds: 30) {
            pair.clock.advance(60)
            _ = await pair.ana.engine.sendDueNow(within: 0.2)
            return await pair.ana.item("oops", in: pair.conversation)?.delivery == .failed
        }
        try await eventually("Ben has it all the same") { await pair.ben.texts(in: pair.conversation) == ["hi", "oops"] }
        try await pair.ana.engine.unsend(messageID: id, conversationID: pair.conversation)
        await pair.server.loseAnswer("/v1/bundles", times: 0)
        await pair.ana.engine.setActive(true)
        try await eventually("Ben's copy is unsent") { await pair.ben.texts(in: pair.conversation) == ["hi", "<unsent>"] }
        try await eventually("Ana's too") { await pair.ana.texts(in: pair.conversation) == ["hi", "<unsent>"] }
        await pair.stop()
    }

    /// N5: unsent while on its way, then the send gives up for want of an answer: the bundle is
    /// kept, goes again on the next connect, and the unsend follows it.
    @Test func unsendOnTheWayThenNoAnswerReachesThem() async throws {
        let pair = try await Pair.make()
        _ = await pair.ana.send("hi", in: pair.conversation)
        try await eventually("Ben has hi") { await pair.ben.texts(in: pair.conversation) == ["hi"] }
        await Self.background(pair.ana)
        await pair.server.loseAnswer("/v1/bundles", times: 1_000)
        let id = await pair.ana.send("oops", in: pair.conversation)
        _ = await pair.ana.engine.sendDueNow(within: 0.2)
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation) == ["hi", "oops"] }
        try await pair.ana.engine.unsend(messageID: id, conversationID: pair.conversation)
        // The tries run out: the item leaves the sealed state.
        try await eventually("gave up", seconds: 30) {
            pair.clock.advance(60)
            _ = await pair.ana.engine.sendDueNow(within: 0.2)
            return await Self.messageOutboxState(pair.ana) != StoredOutboxState.sealed.rawValue
        }
        await pair.server.loseAnswer("/v1/bundles", times: 0)
        await pair.ana.engine.setActive(true)
        try await eventually("Ben's copy is unsent") { await pair.ben.texts(in: pair.conversation) == ["hi", "<unsent>"] }
        try await eventually("Ana's too") { await pair.ana.texts(in: pair.conversation) == ["hi", "<unsent>"] }
        await pair.stop()
    }

    /// N3: a cold launch for a generic "New message" row (no conversation id in it): before the
    /// list has loaded, a reply finds its conversation by the row's ref, even one whose first
    /// message came only by push, and is sent. A tap finds its conversation the same way. A row
    /// no conversation answers to keeps nothing and says so.
    @MainActor @Test func genericRowAtColdLaunch() async throws {
        let server = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-messages-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let ana = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x")
        let benSecrets = InMemorySecretStore()
        let ben = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: benSecrets, directory: directory)
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        let benID = await ben.accountID
        let dm = try await ana.engine.openConversation(withAccount: benID)
        _ = await ana.send("hello", in: dm)
        try await eventually("Ben has it") { await ben.texts(in: dm) == ["hello"] }
        // Plain is closed; a new group's first message comes only by push.
        await ben.engine.setActive(false)
        await ben.probe.stop()
        let group = try await ana.engine.createGroup(name: "", memberAccountIDs: [benID])
        _ = await ana.send("dinner?", in: group)
        let secret = try PushSecret.ensure(in: benSecrets)
        let groupThread = PushRef.ref(pushSecret: secret, conversation: try #require(ID16(uuidString: group)))
        let dmThread = PushRef.ref(pushSecret: secret, conversation: try #require(ID16(uuidString: dm)))

        // The launch iOS makes for the reply: a new engine on the same files, nothing loaded.
        let back = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: benSecrets, directory: directory)
        let service = MessagesService(backend: back.engine)
        // What the row lookup used to search, at this moment.
        #expect(service.conversations.isEmpty)
        let outcome = await service.replyFromNotification("yes!", conversationID: nil, pushThread: groupThread, originAccount: benID, within: 5)
        #expect(outcome == .sent)
        try await eventually("Ana gets the reply") { await ana.texts(in: group).last == "yes!" }
        #expect(await service.conversationID(forPushThread: dmThread) == dm)

        // Offline, a reply on a row whose chat this phone has not read yet is kept, never lost:
        // it becomes that chat's draft once a connection brings the chat.
        let later = try await ana.engine.createGroup(name: "", memberAccountIDs: [benID])
        _ = await ana.send("movie?", in: later)
        let laterThread = PushRef.ref(pushSecret: secret, conversation: try #require(ID16(uuidString: later)))
        await server.fail("/v1/queue", times: 1_000)
        #expect(await service.replyFromNotification("count me in", conversationID: nil, pushThread: laterThread, originAccount: benID, within: 1) == .keptAsDraft(conversationID: nil))
        await server.fail("/v1/queue", times: 0)
        await back.engine.setActive(true)
        try await eventually("the reply is the chat's draft") { await back.engine.draft(conversationID: later) == "count me in" }

        await ana.engine.setActive(false)
        await back.engine.setActive(false)
        await ana.probe.stop()
        await back.probe.stop()
    }

    /// Design §14 [r26, r39]: a notification made for account A (carrying origin A), answered after
    /// switching the device to account B (who is in the same group), returns `.stale` without
    /// storing a message, keeping a draft, or sending any request with B's token.
    @MainActor @Test func aReplyFromAnotherAccountsNotificationIsNotSentOrKept() async throws {
        let server = FakeServer()
        let recorder = ReplyRecordingTransport(server)
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-reply-origin-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let carla = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x")
        let benOther = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x")
        let phone = await TestDevice.make(transport: recorder, baseURL: Pair.base, secret: "x", directory: directory)
        try await carla.signUp(name: "carla", handle: "carla")
        try await benOther.signUp(name: "ben", handle: "ben")
        try await phone.signUp(name: "ana", handle: "ana")
        await carla.engine.setActive(true)
        await benOther.engine.setActive(true)
        await phone.engine.setActive(true)

        let anaID = await phone.accountID
        let benID = await benOther.accountID
        let benAccount = try #require(ID16(uuidString: benID))
        let group = try await carla.engine.createGroup(name: "Shared", memberAccountIDs: [anaID, benID])
        _ = await carla.send("hello group", in: group)
        try await eventually("Ana sees the group") {
            let chats = await phone.probe.conversations, asks = await phone.probe.requests
            return chats.contains { $0.id == group } || asks.contains { $0.id == group }
        }
        if await phone.probe.requests.contains(where: { $0.id == group }) {
            try await phone.engine.accept(requestID: group)
        }
        try await eventually("Ben's other phone sees the group") {
            let chats = await benOther.probe.conversations, asks = await benOther.probe.requests
            return chats.contains { $0.id == group } || asks.contains { $0.id == group }
        }
        if await benOther.probe.requests.contains(where: { $0.id == group }) {
            try await benOther.engine.accept(requestID: group)
        }

        let anaSecret = try PushSecret.ensure(in: phone.secrets)
        let anaGroupThread = PushRef.ref(pushSecret: anaSecret, conversation: try #require(ID16(uuidString: group)))

        // Switch this phone from Ana to Ben (who is also in `group`).
        try await within("ana sign out") { try await phone.engine.signOut() }
        try await within("ana leaving") { _ = await phone.engine.leavingTask?.value }
        try await eventually("signed out") { await phone.probe.account == .signedOut }

        let benKey = try #require(try benOther.secrets.accountKey(benAccount))
        try phone.secrets.store(benKey, account: benAccount)
        try await within("ben sign in") { try await phone.engine.signInForDevelopment(name: "ben") }
        try await eventually("ben ready") { await phone.probe.account.isReady }
        await phone.engine.setActive(true)
        _ = await carla.send("ping ben", in: group)
        try await eventually("Ben has the shared group in his store") {
            await phone.texts(in: group).contains("ping ben")
        }

        try await phone.engine.closeForTest()
        let benToken = try #require(await phone.engine.token)
        await recorder.clear()

        let service = MessagesService(backend: phone.engine)
        let outcome = await service.replyFromNotification(
            "secret for ana", conversationID: group, pushThread: anaGroupThread, originAccount: anaID, within: 5
        )
        #expect(outcome == .stale)
        #expect(await phone.texts(in: group).contains("secret for ana") == false)
        #expect(await phone.engine.draft(conversationID: group).isEmpty)

        let benStore = try #require(await phone.engine.store)
        let storedMessageCount = try await benStore.read { db in
            try db.int("SELECT count(*) FROM message WHERE body = ?", ["secret for ana"]) ?? 0
        }
        let outboxCount = try await benStore.read { db in
            try db.int("SELECT count(*) FROM outbox WHERE kind = 0") ?? 0
        }
        let waitingReplies = try await benStore.read { db in
            try db.engineValue(MessagesEngine.waitingRepliesKey)
        }
        #expect(storedMessageCount == 0)
        #expect(outboxCount == 0)
        #expect(waitingReplies == nil)
        #expect(await recorder.requests(withToken: benToken).isEmpty)

        for device in [carla, benOther, phone] {
            await device.engine.setActive(false)
            await device.probe.stop()
        }
    }

    /// Design §14 [r39]: a notification reply carrying no origin account is refused with `.stale`
    /// and stores neither a message nor a draft.
    @MainActor @Test func aReplyWithoutAnOriginIsNotSent() async throws {
        let pair = try await Pair.make()
        try await pair.ben.engine.closeForTest()
        let beforeBundles = await pair.server.count("POST /v1/bundles")

        let service = MessagesService(backend: pair.ben.engine)
        let outcome = await service.replyFromNotification(
            "no origin reply", conversationID: pair.conversation, pushThread: "thread-missing-origin",
            originAccount: nil, within: 5
        )
        #expect(outcome == .stale)
        #expect(await pair.ben.texts(in: pair.conversation).isEmpty)
        #expect(await pair.ben.engine.draft(conversationID: pair.conversation).isEmpty)

        let benStore = try #require(await pair.ben.engine.store)
        let storedMessageCount = try await benStore.read { db in
            try db.int("SELECT count(*) FROM message WHERE body = ?", ["no origin reply"]) ?? 0
        }
        let outboxCount = try await benStore.read { db in
            try db.int("SELECT count(*) FROM outbox WHERE kind = 0") ?? 0
        }
        let waitingReplies = try await benStore.read { db in
            try db.engineValue(MessagesEngine.waitingRepliesKey)
        }
        #expect(storedMessageCount == 0)
        #expect(outboxCount == 0)
        #expect(waitingReplies == nil)
        #expect(await pair.server.count("POST /v1/bundles") == beforeBundles)
        await pair.stop()
    }

    /// Minor: a stream run cancelled by a trip to the background that ends after the next run
    /// started leaves that run's handle and connection alone.
    @Test func cancelledStreamKeepsTheNewHandle() async throws {
        let pair = try await Pair.make()
        await pair.server.hold("/v1/queue", of: "ana")
        await pair.server.dropStreams()
        try await eventually("the run waits on the queue") { await pair.server.waitingCount("/v1/queue") > 0 }
        await pair.ana.engine.setActive(false)
        await pair.ana.engine.setActive(true)
        // The new run's handle exists before the old run is let go.
        #expect(await pair.ana.engine.streamTask != nil)
        await pair.server.release("/v1/queue")
        try await eventually("connected") { await pair.ana.probe.connection == .connected }
        try await Task.sleep(for: .milliseconds(150))
        #expect(await pair.ana.engine.streamTask != nil)
        #expect(await pair.ana.probe.connection == .connected)
        await pair.stop()
    }

    /// Minor: the acknowledgement of the last batch, lost, goes again on the next connect (no new
    /// row would carry it).
    @Test func lostLastAckRetriesOnConnect() async throws {
        let pair = try await Pair.make()
        await pair.server.fail("/v1/queue/ack", times: 1_000)
        _ = await pair.ana.send("ack me", in: pair.conversation)
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation) == ["ack me"] }
        try await eventually("committed past the acknowledgement") {
            let m = await Self.queueMarks(pair.ben)
            return m.committed > m.acked
        }
        await pair.server.fail("/v1/queue/ack", times: 0)
        await pair.server.dropStreams()
        try await eventually("acknowledged after the reconnect") {
            let m = await Self.queueMarks(pair.ben)
            return m.committed > 0 && m.acked == m.committed
        }
        await pair.stop()
    }

    /// Minor: back from the background with the conversation still on screen, the "visible"
    /// signal runs again, so the other phone's pushes stay held.
    @Test func visibleSignalAfterForeground() async throws {
        let pair = try await Pair.make()
        _ = await pair.ana.send("hi", in: pair.conversation)
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation) == ["hi"] }
        await pair.ben.engine.setVisible(true, conversationID: pair.conversation)
        try await eventually("the signal") { await pair.server.count("/visible") > 0 }
        await pair.ben.engine.setActive(false)
        try await Task.sleep(for: .milliseconds(50))
        let before = await pair.server.count("/visible")
        await pair.ben.engine.setActive(true)
        try await eventually("the signal again") { await pair.server.count("/visible") > before }
        await pair.stop()
    }

    /// Minor: a muted group raises no badge, except for a mention of this account, which still
    /// alerts (notifications §5) and so still counts.
    @MainActor @Test func mutedGroupMentionCounts() async throws {
        let pair = try await Pair.make()
        let service = MessagesService(backend: pair.ben.engine)
        let group = try await pair.ana.engine.createGroup(name: "Trip", memberAccountIDs: [await pair.ben.accountID])
        _ = await pair.ana.send("hello all", in: group)
        try await eventually("Ben has it") { await pair.ben.texts(in: group).last == "hello all" }
        try await pair.ben.engine.setMuted(until: .distantFuture, conversationID: group)
        try await eventually("muted, not counted") {
            await MainActor.run { service.conversations.first { $0.id == group }?.unreadCount == 1 && service.unreadCount == 0 }
        }
        _ = await pair.ana.send("@ben look", in: group)
        try await eventually("the mention counts") {
            await MainActor.run { service.conversations.first { $0.id == group }?.unreadCount == 2 && service.unreadCount == 1 }
        }
        await pair.stop()
    }

    // MARK: Helpers

    /// Plain in the background, as after a launch iOS made for a notification: nothing runs.
    private static func background(_ device: TestDevice) async {
        await device.engine.setActive(false)
        await device.engine.stopLoops()
    }

    /// The state of the one message item in the outbox, nil when there is none.
    private static func messageOutboxState(_ device: TestDevice) async -> Int64? {
        let store = await device.engine.store
        return (try? await store?.read { db in try db.int("SELECT state FROM outbox WHERE kind = 0") }) ?? nil
    }

    private static func queueMarks(_ device: TestDevice) async -> (committed: Int64, acked: Int64) {
        let store = await device.engine.store
        let row = (try? await store?.read { db in
            try Row.fetchOne(db, sql: "SELECT queue_committed, queue_acked FROM account WHERE id = 1")
                .map { (committed: $0["queue_committed"] as Int64, acked: $0["queue_acked"] as Int64) }
        }) ?? nil
        return row ?? (0, 0)
    }
}

/// Wraps `FakeServer` to record HTTP requests and their `Authorization` headers.
private actor ReplyRecordingTransport: MessagesTransport {
    struct Entry: Sendable {
        let method: String
        let path: String
        let authorization: String?
    }

    let inner: FakeServer
    private var entries: [Entry] = []

    init(_ inner: FakeServer) { self.inner = inner }

    func clear() { entries = [] }

    func requests(withToken token: String) -> [Entry] {
        let header = "Bearer " + token
        return entries.filter { $0.authorization == header }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        entries.append(Entry(
            method: request.httpMethod ?? "GET",
            path: request.url?.path ?? "",
            authorization: request.value(forHTTPHeaderField: "Authorization")
        ))
        return try await inner.data(for: request)
    }

    func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
        try await inner.stream(for: request)
    }
}
