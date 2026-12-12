import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// A queue page fetched under one account's session never writes into the next account's store
/// when the device switches accounts while the fetch is in flight.
@Suite(.serialized) struct DrainAccountSwitchTests {
    static let base = URL(string: "https://fake.invalid")!

    @Test func aQueuePageFetchedAsOneAccountNeverReachesTheNext() async throws {
        let server = FakeServer()
        let device = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await device.signUp(name: "ana", handle: "ana")
        await device.engine.setActive(true)
        try await eventually("ana connected") { await device.probe.connection == .connected }

        // Stop Ana's stream so the queued row stays in the queue for `drainQueue` to fetch.
        await device.engine.setActive(false)
        await device.engine.stopLoops()
        await server.dropStreams()

        let blocked = ID16.random()
        let now = await device.engine.nowMs
        await server.inject([
            "kind": "block", "at": now, "account_id": blocked.uuidString, "blocked": true,
        ], to: "ana")

        // Hold Ana's queue response in flight after the server answers it under her session.
        await server.holdAnswers("/v1/queue")
        let drain = Task { await device.engine.drainQueue() }
        try await eventually("ana's queue answer is in flight") { await server.answersWaiting("/v1/queue") == 1 }
        // Let Ben's own queue requests proceed while Ana's held answer stays waiting.
        await server.stopHoldingAnswers("/v1/queue")

        // Sign Ana out and sign Ben in on the same engine.
        await device.engine.signOut()
        await device.engine.leavingTask?.value
        try await eventually("signed out") { await device.probe.account == .signedOut }

        try await device.engine.signInForDevelopment(name: "ben")
        try await device.engine.setHandle("ben")
        try await eventually("ben connected") {
            let ready = await device.probe.account.isReady
            let connected = await device.probe.connection == .connected
            return ready && connected
        }

        let benStore = try #require(await device.engine.store)
        #expect(try await benStore.read { db in try String.fetchAll(db, sql: "SELECT account_id FROM block") }.isEmpty)
        #expect(await device.engine.committedQueue() == 0)

        // Release Ana's stale queue page: it must neither touch Ben's block table nor advance his cursor.
        await server.releaseAnswers("/v1/queue")
        let drained = await drain.value
        #expect(!drained)

        let blocks = try await benStore.read { db in try String.fetchAll(db, sql: "SELECT account_id FROM block") }
        let committed = await device.engine.committedQueue()
        #expect(blocks.isEmpty)
        #expect(committed == 0)

        await device.engine.setActive(false)
        await device.probe.stop()
    }

    @Test func aSwitchWhileABatchIsProcessingWritesNothingMore() async throws {
        let server = FakeServer()
        let device = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await device.signUp(name: "ana", handle: "ana")
        await device.engine.setActive(true)
        try await eventually("ana connected") { await device.probe.connection == .connected }

        // Stop Ana's stream so both queued rows stay in the queue for `drainQueue` to fetch.
        try await device.engine.closeForTest()
        await server.dropStreams()

        let first = ID16.random(), second = ID16.random()
        let now = await device.engine.nowMs
        await server.inject([
            "kind": "block", "at": now, "account_id": first.uuidString, "blocked": true,
        ], to: "ana")
        await server.inject([
            "kind": "block", "at": now, "account_id": second.uuidString, "blocked": true,
        ], to: "ana")

        // Let the first row handle under Ana, then hold right before the second row.
        let gate = RowGate(holdOnCall: 2)
        await device.engine.setQueueRowBeforeHandle { await gate.pass() }
        let drain = Task { await device.engine.drainQueue() }
        try await eventually("held before the second row") { await gate.isHeld }

        // Sign Ana out and sign Ben in on the same engine while Ana's batch is mid-flight.
        await device.engine.signOut()
        await device.engine.leavingTask?.value
        try await eventually("signed out") { await device.probe.account == .signedOut }

        try await device.engine.signInForDevelopment(name: "ben")
        try await device.engine.setHandle("ben")
        try await eventually("ben ready") { await device.probe.account.isReady }

        let benStore = try #require(await device.engine.store)
        #expect(try await benStore.read { db in try String.fetchAll(db, sql: "SELECT account_id FROM block") }.isEmpty)
        #expect(await device.engine.committedQueue() == 0)

        // Release Ana's batch: the second row must neither touch Ben's block table nor advance his cursor.
        await device.engine.setQueueRowBeforeHandle(nil)
        await gate.release()
        let drained = await drain.value
        #expect(!drained)

        try await eventually("ben connected") { await device.probe.connection == .connected }

        let blocks = try await benStore.read { db in try String.fetchAll(db, sql: "SELECT account_id FROM block") }
        let committed = await device.engine.committedQueue()
        #expect(blocks.isEmpty)
        #expect(committed == 0)

        await device.engine.setActive(false)
        await device.probe.stop()
    }

    @Test func receiptsGatheredForOneAccountNeverGoAsTheNext() async throws {
        let server = FakeServer()
        let transport = DrainRecordingTransport(server)
        let cloud = InMemorySecretStore()
        let device = await TestDevice.make(transport: transport, baseURL: Self.base, secret: "x", cloud: cloud)
        let benPhone = await TestDevice.make(transport: transport, baseURL: Self.base, secret: "x", cloud: cloud)
        try await device.signUp(name: "ana", handle: "ana")
        try await benPhone.signUp(name: "ben", handle: "ben")
        await device.engine.setActive(true)
        await benPhone.engine.setActive(true)
        try await eventually("both connected") {
            let a = await device.probe.connection, b = await benPhone.probe.connection
            return a == .connected && b == .connected
        }

        // Settle one DM message so both sides hold the conversation and pins, with Ana viewing it
        // so her next received message gathers both delivered and read receipts.
        let anaID = await device.accountID
        let conversation = try await benPhone.engine.openConversation(withAccount: anaID)
        _ = await benPhone.send("seed", in: conversation)
        try await eventually("ana receives seed and acknowledges it") {
            let delivered = await benPhone.item("seed", in: conversation)?.delivery == .delivered
            let queued = await server.queuedEnvelopes("ana") == 0
            return delivered && queued
        }
        try await eventually("ana read receipts ready") {
            await device.engine.readReceipts()
        }
        await device.engine.setVisible(true, conversationID: conversation)
        try await eventually("ben sees seed read") {
            await benPhone.item("seed", in: conversation)?.delivery == .read
        }

        // Hold Ana's queue acknowledgement so her batch suspends after storing the message and
        // gathering its pending receipts, before `flushReceipts()` runs.
        await server.hold("/v1/queue/ack", of: "ana")
        _ = await benPhone.send("hello", in: conversation)
        try await eventually("ana's queue ack is in flight") {
            await server.waitingCount("/v1/queue/ack") == 1
        }
        try await eventually("ben's message is sent") {
            await benPhone.item("hello", in: conversation)?.delivery ?? .sending >= .sent
        }
        #expect(await device.engine.pendingDelivered.isEmpty == false)
        #expect(await device.engine.pendingRead.isEmpty == false)

        // Stop Ben's other phone so only the switched device can act as Ben from here on.
        try await benPhone.engine.closeForTest()
        await benPhone.probe.stop()

        // Switch the device from Ana to Ben while Ana's queue ack is still in flight.
        await device.engine.setVisible(false, conversationID: conversation)
        await device.engine.signOut()
        await device.engine.leavingTask?.value
        try await eventually("signed out") { await device.probe.account == .signedOut }

        #expect(await device.engine.pendingDelivered.isEmpty)
        #expect(await device.engine.pendingRead.isEmpty)

        try await device.engine.signInForDevelopment(name: "ben")
        try await eventually("ben ready") { await device.probe.account.isReady }
        let benToken = try #require(await device.engine.token)
        // Put the shared DM in Ben's store before releasing Ana's ack so surviving receipts would
        // enqueue and post under Ben's session on the old code.
        let benConversation = try await device.engine.openConversation(withAccount: anaID)
        #expect(benConversation == conversation)
        #expect(await device.engine.pendingDelivered.isEmpty)
        #expect(await device.engine.pendingRead.isEmpty)

        // Release Ana's held ack and let Ben's own queue drain and stream finish connecting.
        await server.release("/v1/queue/ack")
        try await eventually("ben connected") { await device.probe.connection == .connected }

        let benStore = try #require(await device.engine.store)
        let queuedReceipts = try await benStore.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM outbox WHERE kind = 4") ?? 0
        }
        #expect(queuedReceipts == 0)
        #expect(await device.engine.pendingDelivered.isEmpty)
        #expect(await device.engine.pendingRead.isEmpty)

        let benAuth = "Bearer \(benToken)"
        let benReceiptRequests = await transport.entries.filter {
            $0.authorization == benAuth && ($0.path == "/v1/bundles" || $0.path.hasSuffix("/read"))
        }
        #expect(benReceiptRequests.isEmpty)

        await device.engine.setActive(false)
        await device.probe.stop()
    }

    @Test func anEnvelopeWaitingOnDevicesNeverLandsInTheNextAccount() async throws {
        let server = FakeServer()
        let carlaCloud = InMemorySecretStore()
        let device = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        let carla1 = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", cloud: carlaCloud)
        try await device.signUp(name: "ana", handle: "ana")
        try await carla1.signUp(name: "carla", handle: "carla")
        await device.engine.setActive(true)
        await carla1.engine.setActive(true)
        try await eventually("ana and carla1 connected") {
            let a = await device.probe.connection, c = await carla1.probe.connection
            return a == .connected && c == .connected
        }

        // Settle one DM message so Ana holds the conversation and Carla's first device, then close Ana.
        let anaID = await device.accountID
        let carlaID = await carla1.accountID
        let conversation = try await carla1.engine.openConversation(withAccount: anaID)
        _ = await carla1.send("seed", in: conversation)
        try await eventually("ana receives seed and acknowledges it") {
            let delivered = await carla1.item("seed", in: conversation)?.delivery == .delivered
            let queued = await server.queuedEnvelopes("ana") == 0
            return delivered && queued
        }

        let anaDevice = try #require(await device.engine.own?.device)
        try await device.engine.closeForTest()

        // Enroll Carla's second phone and expire the `device_list` announcement from Ana's queue so
        // Carla's new device is unknown to Ana when its envelope arrives.
        let carla2 = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", cloud: carlaCloud)
        try await carla2.engine.signInForDevelopment(name: "carla")
        try await eventually("carla2 ready with the conversation") {
            let ready = await carla2.probe.account.isReady
            let connected = await carla2.probe.connection == .connected
            let hasChat = await carla2.probe.conversations.contains { $0.id == conversation }
            return ready && connected && hasChat
        }
        await server.expireQueue(of: anaDevice)

        _ = await carla2.send("from-carla-2", in: conversation)
        try await eventually("carla2's envelope is queued for ana") {
            let sent = await carla2.item("from-carla-2", in: conversation)?.delivery ?? .sending >= .sent
            let queued = await server.queuedEnvelopes("ana") >= 1
            return sent && queued
        }

        try await carla1.engine.closeForTest()
        await carla1.probe.stop()
        try await carla2.engine.closeForTest()
        await carla2.probe.stop()

        // Hold Ana's `refreshDevices` answer while handling Carla's envelope from the unknown device.
        let devicesPath = "/v1/accounts/\(carlaID)/devices"
        await server.holdAnswers(devicesPath)
        let drain = Task { await device.engine.drainQueue() }
        try await eventually("ana's device-list fetch is in flight") {
            await server.answersWaiting(devicesPath) == 1
        }
        await server.stopHoldingAnswers(devicesPath)

        // Switch the device from Ana to Ben while Ana's envelope is suspended in `refreshDevices`.
        await device.engine.signOut()
        await device.engine.leavingTask?.value
        try await eventually("signed out") { await device.probe.account == .signedOut }

        try await device.engine.signInForDevelopment(name: "ben")
        try await device.engine.setHandle("ben")
        try await eventually("ben ready") { await device.probe.account.isReady }

        let benStore = try #require(await device.engine.store)
        #expect(try await benStore.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM message") ?? 0 } == 0)
        #expect(try await benStore.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM held_envelope") ?? 0 } == 0)
        #expect(await device.engine.committedQueue() == 0)

        // Release Ana's held device-list answer: nothing from Ana's envelope may land in Ben's store.
        await server.releaseAnswers(devicesPath)
        let drained = await drain.value
        #expect(!drained)

        try await eventually("ben connected") { await device.probe.connection == .connected }

        let messages = try await benStore.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM message") ?? 0 }
        let held = try await benStore.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM held_envelope") ?? 0 }
        let replays = try await benStore.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM replay") ?? 0 }
        let committed = await device.engine.committedQueue()
        #expect(messages == 0)
        #expect(held == 0)
        #expect(replays == 0)
        #expect(committed == 0)

        await device.engine.setActive(false)
        await device.probe.stop()
    }

    @Test func aStreamBatchQueuedBehindAnotherNeverRunsAsTheNext() async throws {
        let server = FakeServer()
        let device = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await device.signUp(name: "ana", handle: "ana")
        await device.engine.setActive(true)
        try await eventually("ana connected") { await device.probe.connection == .connected }

        // Stop Ana's stream so her first batch runs from `drainQueue` under our gate.
        try await device.engine.closeForTest()
        await server.dropStreams()

        let first = ID16.random(), second = ID16.random()
        let now = await device.engine.nowMs
        await server.inject([
            "kind": "block", "at": now, "account_id": first.uuidString, "blocked": true,
        ], to: "ana")

        // Hold Ana's first batch right before `handle`.
        let gate = RowGate(holdOnCall: 1)
        await device.engine.setQueueRowBeforeHandle { await gate.pass() }
        let drain = Task { await device.engine.drainQueue() }
        try await eventually("first batch held before handle") { await gate.isHeld }

        // Queue a second stream batch (`expecting: nil`, as `readStream` calls `process`) behind it.
        let blockData = try JSONSerialization.data(withJSONObject: [
            "kind": "block", "q": 2, "at": now, "account_id": second.uuidString, "blocked": true,
        ])
        let blockRow = try Wire.decode(Wire.QueueRow.self, from: blockData)
        let gateBefore = await device.engine.processGate
        let streamBatch = Task { await device.engine.process([blockRow]) }
        try await eventually("stream batch queued behind the first") {
            await device.engine.processGate != gateBefore
        }

        // Switch the device from Ana to Ben while both batches are pending.
        await device.engine.signOut()
        await device.engine.leavingTask?.value
        try await eventually("signed out") { await device.probe.account == .signedOut }

        try await device.engine.signInForDevelopment(name: "ben")
        try await device.engine.setHandle("ben")
        try await eventually("ben ready") { await device.probe.account.isReady }

        let benStore = try #require(await device.engine.store)
        #expect(try await benStore.read { db in try String.fetchAll(db, sql: "SELECT account_id FROM block") }.isEmpty)
        #expect(await device.engine.committedQueue() == 0)

        // Release Ana's first batch: the queued stream batch must not start under Ben.
        await device.engine.setQueueRowBeforeHandle(nil)
        await gate.release()
        let drained = await drain.value
        let streamed = await streamBatch.value
        #expect(!drained)
        #expect(!streamed)

        try await eventually("ben connected") { await device.probe.connection == .connected }

        let blocks = try await benStore.read { db in try String.fetchAll(db, sql: "SELECT account_id FROM block") }
        let committed = await device.engine.committedQueue()
        #expect(blocks.isEmpty)
        #expect(committed == 0)

        await device.engine.setActive(false)
        await device.probe.stop()
    }

    @Test func receiptsCollectedAfterTeardownNeverGoAsTheNext() async throws {
        let server = FakeServer()
        let transport = DrainRecordingTransport(server)
        let cloud = InMemorySecretStore()
        let device = await TestDevice.make(transport: transport, baseURL: Self.base, secret: "x", cloud: cloud)
        let benPhone = await TestDevice.make(transport: transport, baseURL: Self.base, secret: "x", cloud: cloud)
        try await device.signUp(name: "ana", handle: "ana")
        try await benPhone.signUp(name: "ben", handle: "ben")
        await device.engine.setActive(true)
        await benPhone.engine.setActive(true)
        try await eventually("both connected") {
            let a = await device.probe.connection, b = await benPhone.probe.connection
            return a == .connected && b == .connected
        }

        // Settle one DM message with Ana viewing the conversation so her next received message
        // would gather both delivered and read receipts.
        let anaID = await device.accountID
        let conversation = try await benPhone.engine.openConversation(withAccount: anaID)
        _ = await benPhone.send("seed", in: conversation)
        try await eventually("ana receives seed and acknowledges it") {
            let delivered = await benPhone.item("seed", in: conversation)?.delivery == .delivered
            let queued = await server.queuedEnvelopes("ana") == 0
            return delivered && queued
        }
        try await eventually("ana read receipts ready") {
            await device.engine.readReceipts()
        }
        await device.engine.setVisible(true, conversationID: conversation)
        try await eventually("ben sees seed read") {
            await benPhone.item("seed", in: conversation)?.delivery == .read
        }

        // Suspend Ana's `applyBody` right after its committing write, before receipt collection.
        let gate = RowGate(holdOnCall: 1)
        await device.engine.setApplyAfterWrite { await gate.pass() }
        _ = await benPhone.send("hello", in: conversation)
        try await eventually("ana's applyBody suspended after write") { await gate.isHeld }
        try await eventually("ben's message is sent") {
            await benPhone.item("hello", in: conversation)?.delivery ?? .sending >= .sent
        }
        await device.engine.setApplyAfterWrite(nil)

        // Stop Ben's other phone so only the switched device can act as Ben from here on.
        try await benPhone.engine.closeForTest()
        await benPhone.probe.stop()

        // Switch the device from Ana to Ben while Ana's `applyBody` is suspended after its write.
        await device.engine.setVisible(false, conversationID: conversation)
        await device.engine.signOut()
        await device.engine.leavingTask?.value
        try await eventually("signed out") { await device.probe.account == .signedOut }

        try await device.engine.signInForDevelopment(name: "ben")
        try await eventually("ben ready") { await device.probe.account.isReady }
        let benToken = try #require(await device.engine.token)
        let benConversation = try await device.engine.openConversation(withAccount: anaID)
        #expect(benConversation == conversation)
        #expect(await device.engine.pendingDelivered.isEmpty)
        #expect(await device.engine.pendingRead.isEmpty)

        // Release Ana's `applyBody`: it must not repopulate pending receipts or send any as Ben.
        await gate.release()
        try await eventually("ben connected") { await device.probe.connection == .connected }

        let benStore = try #require(await device.engine.store)
        let queuedReceipts = try await benStore.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM outbox WHERE kind = 4") ?? 0
        }
        #expect(queuedReceipts == 0)
        #expect(await device.engine.pendingDelivered.isEmpty)
        #expect(await device.engine.pendingRead.isEmpty)

        let benAuth = "Bearer \(benToken)"
        let benReceiptRequests = await transport.entries.filter {
            $0.authorization == benAuth && ($0.path == "/v1/bundles" || $0.path.hasSuffix("/read"))
        }
        #expect(benReceiptRequests.isEmpty)

        await device.engine.setActive(false)
        await device.probe.stop()
    }
}

/// Suspends `queueRowBeforeHandle` on one numbered call until released.
private actor RowGate {
    private let holdOnCall: Int
    private var calls = 0
    private var held: CheckedContinuation<Void, Never>?
    private(set) var isHeld = false

    init(holdOnCall: Int) { self.holdOnCall = holdOnCall }

    func pass() async {
        calls += 1
        guard calls == holdOnCall else { return }
        isHeld = true
        await withCheckedContinuation { held = $0 }
    }

    func release() {
        held?.resume()
        held = nil
        isHeld = false
    }
}

/// Wraps `FakeServer` to record each HTTP request with its `Authorization` header.
private actor DrainRecordingTransport: MessagesTransport {
    struct Entry: Sendable {
        let method: String
        let path: String
        let authorization: String?
    }

    let inner: FakeServer
    private(set) var entries: [Entry] = []

    init(_ inner: FakeServer) { self.inner = inner }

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
