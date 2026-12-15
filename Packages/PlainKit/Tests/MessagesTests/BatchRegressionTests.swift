import BrowserCore
import Foundation
@testable import Messages
@testable import MessagesCore
import PlainSQLite
import SQLite3
import Synchronization
import Testing

/// Direct regression tests exercising the actual batched queue, history, and concurrent ShareSend
/// paths (without installing hooks that disable batching).
@Suite(.serialized) struct BatchRegressionTests {
    private static let base = URL(string: "https://fake.invalid")!

    /// A one-shot thread-safe async gate used to pause a retry task deterministically without sleeps.
    private final class AsyncGate: Sendable {
        private let state = Mutex<(open: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

        var waitingCount: Int {
            state.withLock { $0.waiters.count }
        }

        func wait() async {
            await withCheckedContinuation { cont in
                let resumeNow = state.withLock { s -> Bool in
                    if s.open { return true }
                    s.waiters.append(cont)
                    return false
                }
                if resumeNow { cont.resume() }
            }
        }

        func open() {
            let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
                s.open = true
                let w = s.waiters
                s.waiters.removeAll()
                return w
            }
            for w in waiters { w.resume() }
        }
    }

    /// Transport wrapper that injects `.offline` on one member's `/devices` fetch and
    /// `session_invalid` (`.ended(.signInAgain)`) on a second member's `/devices` fetch while
    /// forwarding all other requests to `FakeServer`.
    private actor ConcurrentShareFailureTransport: MessagesTransport {
        let backing: FakeServer
        let offlinePath: String
        let endedPath: String
        private(set) var offlineHits = 0
        private(set) var endedHits = 0

        init(backing: FakeServer, offlineMember: ID16, endedMember: ID16) {
            self.backing = backing
            self.offlinePath = "/v1/accounts/\(offlineMember.uuidString)/devices"
            self.endedPath = "/v1/accounts/\(endedMember.uuidString)/devices"
        }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let path = request.url?.path ?? ""
            if path == offlinePath {
                offlineHits += 1
                throw URLError(.notConnectedToInternet)
            }
            if path == endedPath {
                endedHits += 1
                let url = request.url ?? BatchRegressionTests.base
                let body = Data("{\"error\":\"session_invalid\",\"message\":\"\"}".utf8)
                let response = HTTPURLResponse(
                    url: url, statusCode: 401, httpVersion: nil, headerFields: ["Content-Type": "application/json"]
                )!
                return (body, response)
            }
            return try await backing.data(for: request)
        }

        func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
            try await backing.stream(for: request)
        }
    }

    private func online(_ d: TestDevice) async throws {
        await d.engine.setActive(true)
        try await eventually("connected") { await d.probe.connection == .connected }
    }

    private func signInSecondPhone(
        of first: TestDevice, name: String, server: FakeServer, clock: TestClock,
        sleep: (@Sendable (TimeInterval) async -> Void)? = nil
    ) async throws -> TestDevice {
        let secrets = InMemorySecretStore()
        let account = try #require(ID16(uuidString: await first.accountID))
        try secrets.store(try #require(try first.secrets.accountKey(account)), account: account)
        let d = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets,
            sleep: sleep, now: { clock.now }
        )
        try await d.engine.signInForDevelopment(name: name)
        try await eventually("second phone ready") { await d.probe.account.isReady }
        try await online(d)
        return d
    }

    /// Blocking #1: When a history batch precedes an unsend (individual op) and the batch's
    /// `store.write` transaction throws and rolls back, `history.cursor` must NOT advance past the
    /// rolled-back batch, and the subsequent retry must restore every batched message and the unsend.
    @Test func historyBatchRollbackBeforeUnsendPreservesCursorAndRetriesCleanly() async throws {
        let server = FakeServer()
        let clock = TestClock()
        let ana1 = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", now: { clock.now })
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", now: { clock.now })
        try await ana1.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        try await online(ana1)
        try await online(ben)

        let friend = try await ana1.engine.lookUp(handle: "ben")
        let chat = try await ana1.engine.openConversation(withAccount: friend.id)
        _ = await ana1.send("one", in: chat)
        _ = await ana1.send("two", in: chat)
        try await eventually("ben has one and two") { await ben.texts(in: chat) == ["one", "two"] }
        await ana1.engine.flushHistory()
        try await eventually("one and two in history") { await server.historyCount("ana") >= 2 }

        let idThree = await ana1.send("three", in: chat)
        try await eventually("ben has three") { await ben.texts(in: chat) == ["one", "two", "three"] }
        try await ana1.engine.unsend(messageID: idThree, conversationID: chat)
        try await eventually("ben sees three unsent") { await ben.texts(in: chat) == ["one", "two", "<unsent>"] }
        await ana1.engine.flushHistory()

        let keys = try #require(await ana1.engine.accountDataKeys())
        try await eventually("history has batched messages followed by unsend") {
            let records = await server.history["ana"] ?? []
            var sawOne = false
            var sawTwo = false
            var sawUnsendAfter = false
            for entry in records {
                guard case .record(let rec) = keys.openRecord(id: entry.id, blob: entry.blob) else { continue }
                switch rec {
                case .envelope(let e):
                    guard let json = try? StrictJSON.parse(e.body), let body = try? Body.parse(json) else { continue }
                    switch body {
                    case .text("one", _): sawOne = true
                    case .text("two", _): sawTwo = true
                    case .unsend: if sawOne && sawTwo { sawUnsendAfter = true }
                    default: break
                    }
                case .unsent:
                    if sawOne && sawTwo { sawUnsendAfter = true }
                default:
                    break
                }
            }
            return sawOne && sawTwo && sawUnsendAfter
        }

        // Hold history pages while ana2 signs in and learns the conversation so one/two batch as envelopes.
        await server.holdAnswers("/v1/history/records")
        let retryGate = AsyncGate()
        let shouldFail = Mutex(true)
        let batchCalls = Mutex(0)
        let ana2 = try await signInSecondPhone(
            of: ana1, name: "ana", server: server, clock: clock,
            sleep: { _ in
                if batchCalls.withLock({ $0 > 0 }) {
                    await retryGate.wait()
                }
            }
        )
        try await eventually("ana2 knows conversation and requested history") {
            let knows = await ana2.probe.conversations.contains { $0.id == chat }
            let waiting = await server.answersWaiting("/v1/history/records") >= 1
            return knows && waiting
        }
        await ana2.engine.setHistoryBatchBeforeCommitForTest {
            batchCalls.withLock { $0 += 1 }
            if shouldFail.withLock({ $0 }) {
                throw DatabaseError(resultCode: SQLITE_BUSY)
            }
        }
        await server.releaseAnswers("/v1/history/records")

        try await eventually("first history batch rolled back and scheduled retry") {
            batchCalls.withLock { $0 >= 1 } && retryGate.waitingCount >= 1
        }

        let ana2Store = try #require(await ana2.engine.store)
        let cursorAfterFail: UInt64 = try await ana2Store.read { db in
            (try db.engineValue("history.cursor")).flatMap { UInt64(String(decoding: $0, as: UTF8.self)) } ?? 0
        }
        #expect(cursorAfterFail == 0, "history.cursor advanced past rolled-back batch")
        #expect(await ana2.texts(in: chat).isEmpty, "rolled-back batch left messages in store")

        // Heal and let the scheduled retry run from cursor 0.
        shouldFail.withLock { $0 = false }
        retryGate.open()
        try await eventually("retry restored one, two, and unsent three") {
            await ana2.texts(in: chat) == ["one", "two", "<unsent>"]
        }
        let cursorAfterRetry: UInt64 = try await ana2Store.read { db in
            (try db.engineValue("history.cursor")).flatMap { UInt64(String(decoding: $0, as: UTF8.self)) } ?? 0
        }
        #expect(batchCalls.withLock { $0 >= 2 })
        #expect(cursorAfterRetry > 0)

        await ana2.engine.setHistoryBatchBeforeCommitForTest(nil)
        await ana2.engine.setActive(false)
        await ana1.engine.setActive(false)
        await ben.engine.setActive(false)
        await ana2.probe.stop()
        await ana1.probe.stop()
        await ben.probe.stop()
    }

    /// Blocking #2 + Polish (deduplicated `.messagesCommitted`): When a batched queue write rolls
    /// back, `s.chains` is invalidated, `replay` and `queue_committed` stay rolled back, and retry
    /// admits every row cleanly while emitting `.messagesCommitted` once per batched conversation.
    @Test func queueBatchRollbackInvalidatesChainsAndRetryAdmitsRows() async throws {
        let pair = try await Pair.make()
        let convID = try #require(ID16(uuidString: pair.conversation))
        _ = await pair.ana.send("seed", in: pair.conversation)
        try await eventually("ben has seed") { await pair.ben.texts(in: pair.conversation) == ["seed"] }
        try await eventually("seed acknowledged") { await pair.server.queuedEnvelopes("ben") == 0 }

        try await pair.ben.engine.closeForTest()
        _ = await pair.ana.send("q1", in: pair.conversation)
        _ = await pair.ana.send("q2", in: pair.conversation)
        _ = await pair.ana.send("q3", in: pair.conversation)
        try await eventually("3 rows queued for ben") { await pair.server.queuedEnvelopes("ben") >= 3 }

        let benStore = try #require(await pair.ben.engine.store)
        let committedBefore = try await benStore.read { db in
            try db.int("SELECT queue_committed FROM account WHERE id = 1") ?? 0
        }
        let replayBefore = try await benStore.read { db in
            try db.int("SELECT count(*) FROM replay") ?? 0
        }
        let seqBefore = await pair.ben.engine.chainForTest(convID)?.lastRowSeq ?? 0

        let shouldFail = Mutex(true)
        let batchCalls = Mutex(0)
        await pair.ben.engine.setQueueBatchBeforeCommitForTest {
            batchCalls.withLock { $0 += 1 }
            if shouldFail.withLock({ $0 }) {
                throw DatabaseError(resultCode: SQLITE_BUSY)
            }
        }

        let firstOK = await pair.ben.engine.drainQueue()
        #expect(!firstOK)
        #expect(batchCalls.withLock { $0 == 1 }, "expected actual batched queue transaction to run")
        #expect(await pair.ben.texts(in: pair.conversation) == ["seed"])
        #expect(
            (await pair.ben.engine.chainForTest(convID)?.lastRowSeq ?? 0) == seqBefore,
            "failed queue batch must not advance lastRowSeq in s.chains"
        )

        let committedAfterFail = try await benStore.read { db in
            try db.int("SELECT queue_committed FROM account WHERE id = 1") ?? 0
        }
        let replayAfterFail = try await benStore.read { db in
            try db.int("SELECT count(*) FROM replay") ?? 0
        }
        #expect(committedAfterFail == committedBefore)
        #expect(replayAfterFail == replayBefore)

        // Count `.messagesCommitted` notifications for the conversation during the retrying batch.
        let committedNotifications = Mutex(0)
        let sawChanged = Mutex(false)
        let events = pair.ben.engine.events()
        let conversationID = pair.conversation
        let observer = Task {
            for await event in events {
                switch event {
                case .messagesCommitted(let ids, _) where ids.contains(conversationID):
                    committedNotifications.withLock { $0 += 1 }
                case .messagesChanged(let id) where id == conversationID:
                    sawChanged.withLock { $0 = true }
                    return
                default:
                    break
                }
            }
        }

        shouldFail.withLock { $0 = false }
        let secondOK = await pair.ben.engine.drainQueue()
        #expect(secondOK)
        #expect(batchCalls.withLock { $0 == 2 })
        #expect(await pair.ben.texts(in: pair.conversation) == ["seed", "q1", "q2", "q3"])
        #expect(await pair.server.queuedEnvelopes("ben") == 0)
        try await eventually("batch messagesChanged observed") {
            sawChanged.withLock { $0 }
        }
        observer.cancel()
        #expect(committedNotifications.withLock { $0 == 1 }, "batched conversation should receive messagesCommitted once")

        await pair.ben.engine.setQueueBatchBeforeCommitForTest(nil)
        await pair.stop()
    }

    /// Blocking #2: An early exit mid-staging (before `flushBatch` ever executes) must not leave a
    /// speculative `lastRowSeq` in `s.chains` on a surviving session, so retry admits every row.
    @Test func queueBatchAbandonmentBeforeFlushInvalidatesChainsAndRetryAdmitsRows() async throws {
        let pair = try await Pair.make()
        let convID = try #require(ID16(uuidString: pair.conversation))
        _ = await pair.ana.send("seed", in: pair.conversation)
        try await eventually("ben has seed") { await pair.ben.texts(in: pair.conversation) == ["seed"] }
        try await eventually("seed acknowledged") { await pair.server.queuedEnvelopes("ben") == 0 }

        try await pair.ben.engine.closeForTest()
        _ = await pair.ana.send("a1", in: pair.conversation)
        _ = await pair.ana.send("a2", in: pair.conversation)
        _ = await pair.ana.send("a3", in: pair.conversation)
        try await eventually("3 rows queued for ben") { await pair.server.queuedEnvelopes("ben") >= 3 }

        let realToken = try #require(await pair.ben.engine.tokenForTest())
        let benEngine = pair.ben.engine
        let seqBefore = await benEngine.chainForTest(convID)?.lastRowSeq ?? 0
        let abandoned = Mutex(false)
        await benEngine.setQueueBatchAfterStageForTest { stagedCount in
            if stagedCount == 1, !abandoned.withLock({ $0 }) {
                abandoned.withLock { $0 = true }
                // Simulate a session token change on the surviving session right after staging row 1,
                // forcing the early exit in `processNow` that bypasses `flushBatch`.
                await benEngine.setTokenForTest("rotated-token-mid-stage")
            }
        }

        let firstOK = await benEngine.drainQueue()
        #expect(!firstOK)
        #expect(abandoned.withLock { $0 })
        #expect(await pair.ben.texts(in: pair.conversation) == ["seed"])
        #expect(
            (await benEngine.chainForTest(convID)?.lastRowSeq ?? 0) == seqBefore,
            "abandoned queue batch left speculative lastRowSeq in memory"
        )

        // Restore the session token and retry: a1 must NOT be rejected as old.
        await benEngine.setQueueBatchAfterStageForTest(nil)
        await benEngine.setTokenForTest(realToken)
        let retryOK = await benEngine.drainQueue()
        #expect(retryOK)
        #expect(await pair.ben.texts(in: pair.conversation) == ["seed", "a1", "a2", "a3"])
        #expect(await pair.server.queuedEnvelopes("ben") == 0)

        await pair.stop()
    }

    /// Blocking #4: When a parked edit is released by its target message inside a batch and a newer
    /// edit follows in the SAME batch, the parked edit runs immediately inline before the newer edit
    /// so `message_edit` preserves the exact intermediate edit history and `edit_count`.
    @Test func parkedEditReleasedInsideBatchPrecedesNewerEditInSameBatch() async throws {
        let server = FakeServer()
        let clock = TestClock()
        let ana1 = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", now: { clock.now })
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", now: { clock.now })
        try await ana1.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        try await online(ana1)
        try await online(ben)

        let friend = try await ana1.engine.lookUp(handle: "ben")
        let chat = try await ana1.engine.openConversation(withAccount: friend.id)
        let msgID = await ana1.send("v0", in: chat)
        try await eventually("ben has v0") { await ben.texts(in: chat) == ["v0"] }
        try await eventually("ana1 has seq for v0") {
            await ana1.item("v0", in: chat)?.delivery ?? .sending >= .sent
        }

        try await ana1.engine.edit(messageID: msgID, conversationID: chat, text: "v1")
        try await eventually("ben has v1") { await ben.texts(in: chat) == ["v1"] }
        try await ana1.engine.edit(messageID: msgID, conversationID: chat, text: "v2")
        try await eventually("ben has v2") { await ben.texts(in: chat) == ["v2"] }
        await ana1.engine.flushHistory()

        let keys = try #require(await ana1.engine.accountDataKeys())
        typealias StoredEntry = (pos: UInt64, id: Data, blob: Data)
        let foundRecords = Mutex<(msg: StoredEntry?, edit1: StoredEntry?, edit2: StoredEntry?)>((nil, nil, nil))
        try await eventually("history contains v0, edit v1, and edit v2") {
            let entries = await server.history["ana"] ?? []
            var msg: StoredEntry?
            var edit1: StoredEntry?
            var edit2: StoredEntry?
            for entry in entries {
                guard case .record(.envelope(let e)) = keys.openRecord(id: entry.id, blob: entry.blob),
                      let json = try? StrictJSON.parse(e.body),
                      let body = try? Body.parse(json)
                else { continue }
                switch body {
                case .text("v0", _): msg = entry
                case .editText(_, "v1"): edit1 = entry
                case .editText(_, "v2"): edit2 = entry
                default: break
                }
            }
            if let msg, let edit1, let edit2 {
                foundRecords.withLock { $0 = (msg, edit1, edit2) }
                return true
            }
            return false
        }

        // Reorder history so edit1 arrives first (parks), then target v0 (releases edit1), then
        // edit2 — all in the same single history batch transaction.
        let found = foundRecords.withLock { $0 }
        let m = try #require(found.msg)
        let e1 = try #require(found.edit1)
        let e2 = try #require(found.edit2)
        await server.rollBackHistory("ana", to: [
            (pos: 1, id: e1.id, blob: e1.blob),
            (pos: 2, id: m.id, blob: m.blob),
            (pos: 3, id: e2.id, blob: e2.blob),
        ])

        await server.holdAnswers("/v1/history/records")
        let ana2 = try await signInSecondPhone(of: ana1, name: "ana", server: server, clock: clock)
        try await eventually("ana2 knows conversation and requested history") {
            let knows = await ana2.probe.conversations.contains { $0.id == chat }
            let waiting = await server.answersWaiting("/v1/history/records") >= 1
            return knows && waiting
        }
        let batchCalls = Mutex(0)
        await ana2.engine.setHistoryBatchBeforeCommitForTest {
            batchCalls.withLock { $0 += 1 }
        }
        await server.releaseAnswers("/v1/history/records")

        try await eventually("ana2 restored v2") { await ana2.texts(in: chat) == ["v2"] }
        #expect(batchCalls.withLock { $0 == 1 }, "all three history records should commit in one batch")

        let ana2Store = try #require(await ana2.engine.store)
        let clientID = try #require(ID16(uuidString: msgID))
        let state = try await ana2Store.read { db -> (body: String?, editCount: Int64, edits: [String], parkedRemaining: Int64) in
            guard let row = try Row.fetchOne(db, sql: "SELECT id, body, edit_count FROM message WHERE client_id = ?", arguments: [clientID.bytes]) else {
                return (nil, -1, [], -1)
            }
            let id: Int64 = row["id"]
            let body: String? = row["body"]
            let editCount: Int64 = row["edit_count"]
            let edits = try String.fetchAll(
                db, sql: "SELECT coalesce(body, '') FROM message_edit WHERE message_id = ? ORDER BY edit_index",
                arguments: [id]
            )
            let parkedRemaining = try db.int("SELECT count(*) FROM pending_effect") ?? 0
            return (body, editCount, edits, parkedRemaining)
        }
        #expect(state.body == "v2")
        #expect(state.editCount == 2)
        #expect(state.edits == ["v0", "v1"], "parked edit v1 must execute before newer edit v2 inside the batch")
        #expect(state.parkedRemaining == 0)

        await ana2.engine.setHistoryBatchBeforeCommitForTest(nil)
        await ana2.engine.setActive(false)
        await ana1.engine.setActive(false)
        await ben.engine.setActive(false)
        await ana2.probe.stop()
        await ana1.probe.stop()
        await ben.probe.stop()
    }

    /// Blocking #3: A database read error during history preload must propagate and stop the pass
    /// instead of treating `knownConversations` as empty and diverting records into `history_inbox`.
    @Test func historyPreloadReadFailureDoesNotDivertToInboxOrAdvanceCursor() async throws {
        let server = FakeServer()
        let clock = TestClock()
        let ana1 = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", now: { clock.now })
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", now: { clock.now })
        try await ana1.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        try await online(ana1)
        try await online(ben)

        let friend = try await ana1.engine.lookUp(handle: "ben")
        let chat = try await ana1.engine.openConversation(withAccount: friend.id)
        _ = await ana1.send("hello", in: chat)
        try await eventually("ben has hello") { await ben.texts(in: chat) == ["hello"] }
        await ana1.engine.flushHistory()
        try await eventually("hello in history") { await server.historyCount("ana") >= 1 }

        await server.holdAnswers("/v1/history/records")
        let retryGate = AsyncGate()
        let preloadArmed = Mutex(false)
        let ana2 = try await signInSecondPhone(
            of: ana1, name: "ana", server: server, clock: clock,
            sleep: { _ in
                if preloadArmed.withLock({ $0 }) {
                    await retryGate.wait()
                }
            }
        )
        try await eventually("ana2 knows conversation and requested history") {
            let knows = await ana2.probe.conversations.contains { $0.id == chat }
            let waiting = await server.answersWaiting("/v1/history/records") >= 1
            return knows && waiting
        }
        preloadArmed.withLock { $0 = true }
        try await ana2.failReads(of: "conversation")
        await server.releaseAnswers("/v1/history/records")

        try await eventually("preload failure scheduled history retry") { retryGate.waitingCount >= 1 }
        try await ana2.healReads(of: "conversation")

        let ana2Store = try #require(await ana2.engine.store)
        let (inboxCount, cursorAfterFail) = try await ana2Store.read { db -> (Int64, UInt64) in
            let inbox = try db.int("SELECT count(*) FROM history_inbox") ?? 0
            let cur = (try db.engineValue("history.cursor")).flatMap { UInt64(String(decoding: $0, as: UTF8.self)) } ?? 0
            return (inbox, cur)
        }
        #expect(inboxCount == 0, "preload read failure must not divert history records into history_inbox")
        #expect(cursorAfterFail == 0, "preload read failure must not advance history.cursor")

        retryGate.open()
        try await eventually("retry restores hello") { await ana2.texts(in: chat) == ["hello"] }

        await ana2.engine.setActive(false)
        await ana1.engine.setActive(false)
        await ben.engine.setActive(false)
        await ana2.probe.stop()
        await ana1.probe.stop()
        await ben.probe.stop()
    }

    /// Blocking #5: During concurrent ShareSend member device fetches, if an earlier concurrent
    /// member returns `.offline` while a later concurrent member returns `.ended` (`session_invalid`),
    /// the session-ending outcome must take precedence so session-end handling and marks always run.
    @Test func concurrentShareSendPrioritizesSessionEndOverOfflineMember() async throws {
        let files = ShareSnapshotTests.folder()
        defer { try? FileManager.default.removeItem(at: files.root.deletingLastPathComponent()) }
        let server = FakeServer()
        let clock = TestClock()
        let ana = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", now: { clock.now }, shared: files)
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", now: { clock.now })
        let carla = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", now: { clock.now })
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        try await carla.signUp(name: "carla", handle: "carla")
        try await online(ana)
        try await online(ben)
        try await online(carla)

        let benID = await ben.accountID
        let carlaID = await carla.accountID
        let groupID = try await ana.engine.createGroup(name: "Squad", memberAccountIDs: [benID, carlaID])
        let groupUUID = try #require(ID16(uuidString: groupID))

        let extSecrets = ana.secrets.view(as: .appExtension)
        try await eventually("trust snapshot includes 3-member group") {
            guard let session = MessagesSessionFile.read(files.session),
                  let snap = files.snapshot(secrets: extSecrets, session: session),
                  let conv = snap.conversation(groupUUID)
            else { return false }
            return conv.members.count == 3
        }

        try await ana.engine.closeForTest()
        try await ben.engine.closeForTest()
        try await carla.engine.closeForTest()

        let session = try #require(MessagesSessionFile.read(files.session))
        let snapshot = try #require(files.snapshot(secrets: extSecrets, session: session))
        let conversation = try #require(snapshot.conversation(groupUUID))
        let members = conversation.members.map(\.account)
        #expect(members.count == 3)
        // `ShareSender.seal` fetches `members[0]` first, then fetches `members[1]` (concurrent
        // index 0) and `members[2]` (concurrent index 1) concurrently.
        let transport = ConcurrentShareFailureTransport(
            backing: server,
            offlineMember: members[1],
            endedMember: members[2]
        )
        let share = ShareSession(
            environment: ShareSendTests.environment(files),
            secrets: extSecrets,
            transport: transport,
            clientHeader: ShareSendTests.sheet,
            now: { clock.now }
        )

        try await eventually("share lists group target") {
            guard case .ready(let all) = share.state() else { return false }
            return all.contains { $0.id == groupUUID }
        }
        let target: ShareTarget
        if case .ready(let all) = share.state(), let found = all.first(where: { $0.id == groupUUID }) {
            target = found
        } else {
            Issue.record("expected group target in ShareSession.state()")
            return
        }

        let result = await share.send(ShareSendTests.link, to: [target])
        #expect(await transport.offlineHits >= 1)
        #expect(await transport.endedHits >= 1)
        #expect(result.sent.isEmpty)
        #expect(result.failed.map(\.reason) == [.signedOut], "session_invalid must win over an earlier member's .offline")
        #expect(MessagesSessionEndMark.read(files.sessionEndMark)?.ended == .signInAgain)
        #expect(share.state() == .ended(.signInAgain))
        #expect(HandoffStore(files: files).waitingCount == 0)

        await ana.probe.stop()
        await ben.probe.stop()
        await carla.probe.stop()
    }
}

private extension MessagesEngine {
    func tokenForTest() -> String? { current.token }
    func setTokenForTest(_ token: String?) { current.token = token }
    func chainForTest(_ conversation: ID16) -> MembershipChain? { current.chains[conversation] }
}
