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
