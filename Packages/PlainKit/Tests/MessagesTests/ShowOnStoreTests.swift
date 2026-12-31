import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import SQLite3
import Synchronization
import Testing

/// What a batch stored is shown before its requests: the acknowledgement and the read position may
/// stall for as long as the link does.
@Suite(.serialized) struct ShowOnStoreTests {
    private static let ack = "POST /v1/queue/ack"

    /// The chat's unread count in every list the engine tells, and its reloads.
    private final class Told: Sendable {
        private let state: Told.State
        private let task: Task<Void, Never>

        private final class State: Sendable {
            let told = Mutex<(unread: [Int], reloads: Int)>(([], 0))
        }

        init(_ engine: MessagesEngine, _ chat: String) {
            let events = engine.events(), state = State()
            self.state = state
            task = Task {
                for await event in events {
                    switch event {
                    case .conversations(let list):
                        if let row = list.first(where: { $0.id == chat }) { state.told.withLock { $0.unread.append(row.unreadCount) } }
                    case .messagesChanged(let id) where id == chat: state.told.withLock { $0.reloads += 1 }
                    default: break
                    }
                }
            }
        }

        var unread: [Int] { state.told.withLock { $0.unread } }
        var reloads: Int { state.told.withLock { $0.reloads } }
        func stop() { task.cancel() }
    }

    private struct Open {
        let pair: Pair
        let service: MessagesService
        let thread: MessagesThread
        var chat: String { pair.conversation }
        var read: String { "\(pair.conversation)/read" }

        @MainActor var shown: [String] { thread.messages.filter { !$0.isKeyChangeRow }.map { $0.content == .unsent ? "<unsent>" : $0.text ?? "" } }
        @MainActor var row: ConversationSummary? { service.conversations.first { $0.id == chat } }
    }

    /// Ben has Ana's "hi" and nothing of either waits. `visible`: his chat is on screen.
    private func open(visible: Bool = true) async throws -> Open {
        let pair = try await Pair.make()
        let service = await MainActor.run { MessagesService(backend: pair.ben.engine) }
        try await eventually("Ben's service is ready") { await service.account.isReady }
        let o = Open(pair: pair, service: service, thread: await MainActor.run { service.thread(for: pair.conversation) })
        if visible { await pair.ben.engine.setVisible(true, conversationID: o.chat) }
        _ = await pair.ana.send("hi", in: o.chat)
        try await settled(o, "hi", visible ? .read : .delivered)
        // Ana has the receipt before Ben's chat is told that it left: a count begins after both.
        try await eventually("Ben's queue rests") { await !pair.ben.engine.draining }
        return o
    }

    /// Everything the open chat showed, in order, until cancelled.
    private func watch(_ o: Open) -> Task<[[String]], Never> {
        Task { @MainActor in
            var seen: [[String]] = []
            while !Task.isCancelled {
                if seen.last != o.shown { seen.append(o.shown) }
                await Task.yield()
            }
            return seen
        }
    }

    private func settled(_ o: Open, _ text: String, _ delivery: MessageItem.Delivery) async throws {
        try await eventually("\(text) is settled") {
            let told = await o.pair.ana.item(text, in: o.chat)?.delivery == delivery
            let shown = await o.shown.contains(text)
            let queued = await o.pair.server.queuedEnvelopes("ben")
            return told && shown && queued == 0
        }
    }

    private func positions(_ device: TestDevice, _ chat: String) async throws -> (read: Int64, last: Int64, receipts: Int64) {
        let store = try #require(await device.engine.store)
        return try await store.read { db in
            (try db.int("SELECT read_seq FROM conversation WHERE server_id = ?", [chat]) ?? 0,
             try db.int("SELECT last_seq FROM conversation WHERE server_id = ?", [chat]) ?? 0,
             try db.int("SELECT count(*) FROM outbox WHERE kind = \(StoredOutboxKind.receipt.rawValue)") ?? 0)
        }
    }

    private func acks(_ server: FakeServer) async -> Int {
        await server.requests(forAccount: "ben").filter { $0 == Self.ack }.count
    }

    @Test func aTextShowsWhileTheAcknowledgementAndTheReadPositionWait() async throws {
        let o = try await open(), server = o.pair.server, read = o.read
        let told = Told(o.pair.ben.engine, o.chat)
        let positionsBefore = await server.count(read)
        await server.hold(Self.ack, of: "ben")
        await server.hold(read, of: "ben")
        _ = await o.pair.ana.send("now", in: o.chat)
        try await eventually("shown with the acknowledgement held") {
            let shown = await o.shown, row = await o.row?.preview, waits = await server.waitingCount(Self.ack)
            return shown == ["hi", "now"] && row?.contains("now") == true && waits == 1
        }
        #expect(await server.queuedEnvelopes("ben") == 1, "nothing was acknowledged")
        #expect(await server.count(read) == positionsBefore, "the read position waits for the acknowledgement")
        #expect(told.reloads == 1)

        await server.release(Self.ack)
        try await eventually("the read position is asked") { await server.waitingCount(read) == 1 }
        #expect(await o.shown == ["hi", "now"])
        await server.release(read)
        try await settled(o, "now", .read)
        #expect(told.unread.allSatisfy { $0 == 0 }, "read on screen, never counted: \(told.unread)")
        // The second is the receipt's, as it leaves the outbox.
        try await eventually("one reload for the text, one for its receipt") { told.reloads == 2 }
        told.stop()
        await o.pair.stop()
    }

    @Test func rowsBehindAStalledAcknowledgementKeepTheirOrder() async throws {
        let o = try await open(), server = o.pair.server
        await server.hold(Self.ack, of: "ben")
        for text in ["one", "two", "three"] { _ = await o.pair.ana.send(text, in: o.chat) }
        try await eventually("all sent, and the first shown") {
            let sent = await o.pair.ana.item("three", in: o.chat)?.delivery ?? .sending
            let shown = await o.shown
            return sent >= .sent && shown.contains("one")
        }
        let all = ["hi", "one", "two", "three"]
        #expect(await all.starts(with: o.shown))
        await server.release(Self.ack)
        try await settled(o, "three", .read)
        #expect(await o.shown == all)
        await o.pair.stop()
    }

    @Test func aFailedAcknowledgementChangesNothingShown() async throws {
        let o = try await open(), server = o.pair.server
        let watch = watch(o)
        await server.hold(Self.ack, of: "ben")
        await server.fail("/v1/queue/ack", times: 1, of: "ben")
        _ = await o.pair.ana.send("one", in: o.chat)
        try await eventually("shown before the acknowledgement fails") {
            let shown = await o.shown, waits = await server.waitingCount(Self.ack)
            return shown == ["hi", "one"] && waits == 1
        }
        await server.release(Self.ack)
        try await eventually("Ana sees Read") { await o.pair.ana.item("one", in: o.chat)?.delivery == .read }
        #expect(await server.queuedEnvelopes("ben") == 1, "the failure is not proved")
        _ = await o.pair.ana.send("two", in: o.chat)
        try await settled(o, "two", .read)
        watch.cancel()
        #expect(await watch.value == [["hi"], ["hi", "one"], ["hi", "one", "two"]])
        await o.pair.stop()
    }

    @Test func whatDidNotCommitIsNeitherShownNorAcknowledged() async throws {
        let o = try await open(), server = o.pair.server, ben = o.pair.ben.engine
        try await ben.closeForTest()
        for text in ["one", "two"] { _ = await o.pair.ana.send(text, in: o.chat) }
        try await eventually("both wait") { await server.queuedEnvelopes("ben") == 2 }
        let before = await acks(server), told = Told(ben, o.chat), fails = Mutex(true)
        await ben.setQueueBatchBeforeCommitForTest {
            if fails.withLock({ $0 }) { throw DatabaseError(resultCode: SQLITE_FULL) }
        }
        #expect(await !ben.drainQueue())
        #expect(await o.thread.refresh())
        #expect(await o.shown == ["hi"])
        #expect(told.reloads == 0)
        #expect(await acks(server) == before)
        fails.withLock { $0 = false }
        #expect(await ben.drainQueue())
        try await eventually("both show") { await o.shown == ["hi", "one", "two"] }
        #expect(await acks(server) == before + 1)
        #expect(told.reloads == 1)
        told.stop()
        await ben.setQueueBatchBeforeCommitForTest(nil)
        await o.pair.stop()
    }

    @Test func aChatOffTheScreenStaysUnread() async throws {
        let o = try await open(visible: false), server = o.pair.server
        await server.hold(Self.ack, of: "ben")
        _ = await o.pair.ana.send("now", in: o.chat)
        try await eventually("listed as unread") {
            let shown = await o.shown, unread = await o.row?.unreadCount, waits = await server.waitingCount(Self.ack)
            return shown == ["hi", "now"] && unread == 2 && waits == 1
        }
        #expect(try await positions(o.pair.ben, o.chat).read == 0)
        await server.release(Self.ack)
        try await settled(o, "now", .delivered)
        #expect(await server.count(o.read) == 0)
        #expect(await o.row?.unreadCount == 2)
        await o.pair.stop()
    }

    @Test func aRequestTellsItsSenderNothing() async throws {
        let pair = try await Pair.make(requests: true), server = pair.server, chat = pair.conversation
        // The chat and its first text in one page: a second batch would wait for the held one.
        try await pair.ben.engine.closeForTest()
        _ = await pair.ana.send("hello?", in: chat)
        try await eventually("sent") { await server.queuedEnvelopes("ben") == 1 }
        await server.hold(Self.ack, of: "ben")
        await pair.ben.engine.setActive(true)
        try await eventually("the request shows with its text") {
            let listed = await pair.ben.probe.requests.contains { $0.id == chat }
            let texts = await pair.ben.texts(in: chat), waits = await server.waitingCount(Self.ack)
            return listed && texts == ["hello?"] && waits == 1
        }
        let before = try await positions(pair.ben, chat)
        #expect(before.read == 0 && before.receipts == 0)
        await server.release(Self.ack)
        try await eventually("acknowledged") { await server.queuedEnvelopes("ben") == 0 }
        #expect(try await positions(pair.ben, chat).read == 0)
        #expect(await server.count("\(chat)/read") == 0)
        #expect(await pair.ana.item("hello?", in: chat)?.delivery != .read)
        await pair.stop()
    }

    /// An edit and an unsend that come with their messages: the first words never show.
    @Test func anEditAndAnUnsendOfTheSameBatchShowOnlyTheirOutcome() async throws {
        let o = try await open(), server = o.pair.server, ana = o.pair.ana
        try await o.pair.ben.engine.closeForTest()
        let gone = await ana.send("gone", in: o.chat), old = await ana.send("old", in: o.chat)
        try await eventually("both sent") { await server.queuedEnvelopes("ben") == 2 }
        try await ana.engine.unsend(messageID: gone, conversationID: o.chat)
        try await ana.engine.edit(messageID: old, conversationID: o.chat, text: "new")
        try await eventually("all four wait") { await server.queuedEnvelopes("ben") == 4 }
        let watch = watch(o)
        await server.hold(Self.ack, of: "ben")
        await o.pair.ben.engine.setActive(true)
        try await eventually("shown with the acknowledgement held") {
            let shown = await o.shown, waits = await server.waitingCount(Self.ack)
            return shown == ["hi", "<unsent>", "new"] && waits == 1
        }
        await server.release(Self.ack)
        try await settled(o, "new", .read)
        watch.cancel()
        #expect(await watch.value == [["hi"], ["hi", "<unsent>", "new"]])
        await o.pair.stop()
    }

    /// Messages that waited for an accepted key change show before their read position is told.
    @Test func aHeldMessageShowsWhileItsReadPositionWaits() async throws {
        let server = FakeServer()
        let ana = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x")
        let ben = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x")
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        let account = try #require(ID16(uuidString: await ana.accountID))
        let chat = try await ben.engine.openConversation(withAccount: account.uuidString)
        _ = await ben.send("hello", in: chat)
        try await eventually("Ana has it") { await ana.texts(in: chat) == ["hello"] }
        await server.rememberList(of: "ana")
        let key = try #require(try ana.secrets.accountKey(account))
        let scan = try await ben.engine.check(handle: "ana", k: SafetyNumber.codeFingerprint(accountKey: key.publicKey), scanned: true)
        _ = try await ben.engine.add(scan, n: nil)
        await ana.engine.setActive(false)
        await ana.probe.stop()
        let phone = try await Pair.replaceKey(of: "ana", on: server)
        _ = try await phone.engine.openConversation(withAccount: await ben.accountID)
        await ben.engine.setVisible(true, conversationID: chat)
        _ = await phone.send("new phone", in: chat)
        let store = try #require(await ben.engine.store)
        try await eventually("held until he accepts") { (try? await store.read { try $0.int("SELECT count(*) FROM held_envelope") }) == 1 }

        let service = await MainActor.run { MessagesService(backend: ben.engine) }
        let thread = await MainActor.run { service.thread(for: chat) }
        try await eventually("the thread loaded") { await thread.isLoaded }
        let read = "\(chat)/read"
        await server.hold(read, of: "ben")
        let accept = Task { await ben.engine.acceptCandidate(account, verified: false) }
        try await eventually("told with the read position held") {
            let waits = await server.waitingCount(read), row = await ben.probe.conversations.first { $0.id == chat }
            let shown = await MainActor.run { thread.messages.contains { $0.text == "new phone" } }
            return waits == 1 && shown && row?.preview?.contains("new phone") == true && row?.unreadCount == 0
        }
        await server.release(read)
        await accept.value
        try await eventually("read at Ana") { await phone.item("new phone", in: chat)?.delivery == .read }
        for d in [phone, ben] {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    /// On a good link each text costs what it did: one acknowledgement, one read position, one
    /// reload for the text and one as its receipt leaves.
    @Test func aGoodLinkCostsOneOfEach() async throws {
        let o = try await open(), server = o.pair.server, told = Told(o.pair.ben.engine, o.chat)
        let acksBefore = await acks(server), reads = await server.count(o.read)
        for n in 1...5 {
            _ = await o.pair.ana.send("text \(n)", in: o.chat)
            try await settled(o, "text \(n)", .read)
        }
        #expect(await acks(server) - acksBefore == 5)
        #expect(await server.count(o.read) - reads == 5)
        try await eventually("two reloads each") { told.reloads == 10 }
        told.stop()
        await o.pair.stop()
    }
}
