import CoreGraphics
import Foundation
import ImageIO
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing
import UniformTypeIdentifiers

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
        try await device.engine.signOut()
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
        try await device.engine.signOut()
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
        try await device.engine.signOut()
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
        try await device.engine.signOut()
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
        try await device.engine.signOut()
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
        try await device.engine.signOut()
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

    @Test func aSessionInvalidatedMidBatchWritesNothingMore() async throws {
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
        let staleFlag = DrainBatchStaleFlag()
        await device.engine.setQueueRowBeforeHandle {
            await gate.pass()
            if await device.engine.batchIsStale { await staleFlag.mark() }
        }
        let drain = Task { await device.engine.drainQueue() }
        try await eventually("held before the second row") { await gate.isHeld }

        let store = try #require(await device.engine.store)
        let committedBefore = await device.engine.committedQueue()
        let epochBefore = await device.engine.currentBatchEpoch
        #expect(committedBefore >= 1)
        let blocksBefore = try await store.read { db in try String.fetchAll(db, sql: "SELECT account_id FROM block") }
        #expect(blocksBefore == [first.uuidString])

        // Invalidate Ana's session on the server and let another request trigger `session_invalid`
        // while the batch is held mid-flight.
        await server.expireSessions(of: "ana")
        _ = try? await device.engine.banRule()
        try await eventually("sign in again") { await device.probe.account == .signInAgain }
        #expect(await device.engine.token == nil)
        #expect(await device.engine.currentBatchEpoch > epochBefore)

        // Release the held batch: the second row must not apply and `queue_committed` must not move.
        await device.engine.setQueueRowBeforeHandle(nil)
        await gate.release()
        let drained = await drain.value
        #expect(!drained)
        #expect(await staleFlag.value)

        let blocksAfter = try await store.read { db in try String.fetchAll(db, sql: "SELECT account_id FROM block") }
        let committedAfter = await device.engine.committedQueue()
        #expect(blocksAfter == [first.uuidString])
        #expect(committedAfter == committedBefore)

        await device.engine.setActive(false)
        await device.probe.stop()
    }

    @Test func aCommitWaitingOnItsChainNeverMovesTheNextCursor() async throws {
        let server = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-messages-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let anaSecrets = InMemorySecretStore()
        let ana = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: anaSecrets, directory: directory)
        let carla = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await ana.signUp(name: "ana", handle: "ana")
        try await carla.signUp(name: "carla", handle: "carla")
        await ana.engine.setActive(true)
        await carla.engine.setActive(true)
        try await eventually("ana and carla connected") {
            let a = await ana.probe.connection, c = await carla.probe.connection
            return a == .connected && c == .connected
        }

        // Settle one DM message so Ana stores the conversation and Carla's create commit.
        let anaID = await ana.accountID
        let carlaID = await carla.accountID
        let conversation = try await carla.engine.openConversation(withAccount: anaID)
        _ = await carla.send("seed", in: conversation)
        try await eventually("ana receives seed and acknowledges it") {
            let delivered = await carla.item("seed", in: conversation)?.delivery == .delivered
            let queued = await server.queuedEnvelopes("ana") == 0
            return delivered && queued
        }
        try await carla.engine.closeForTest()
        await carla.probe.stop()

        let conversationUUID = try #require(ID16(uuidString: conversation))
        let firstStore = try #require(await ana.engine.store)
        let commitBlob = try #require(try await firstStore.read { db in
            try Data.fetchOne(
                db,
                sql: "SELECT mc.change FROM membership_change mc JOIN conversation c ON c.id = mc.conversation_id WHERE c.server_id = ? ORDER BY mc.version LIMIT 1",
                arguments: [conversation]
            )
        })
        let decoded = try #require(SignedBlob.decode(commitBlob))
        let signedCommit = try SignedCommit(c: decoded.0, sig: decoded.1)

        try await ana.engine.closeForTest()
        await server.dropStreams()
        // Drop Carla's stored pin so the reopened engine must fetch Carla's device list in `chain(of:)`.
        try await firstStore.write { db in
            try db.execute(sql: "UPDATE contact SET trust_record = NULL, device_list = NULL WHERE account_id = ?", arguments: [carlaID])
            try db.execute(sql: "DELETE FROM contact_list WHERE contact_id = (SELECT id FROM contact WHERE account_id = ?)", arguments: [carlaID])
        }
        await ana.engine.closeStore()
        await ana.probe.stop()

        let reopened = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: anaSecrets, directory: directory)
        try await eventually("ana reopened") { await reopened.probe.account.isReady }

        // Queue a commit row for the conversation and hold `chain(of:)` on Carla's device-list fetch.
        await server.injectCommit(conversationUUID, commit: signedCommit, to: "ana")
        let devicesPath = "/v1/accounts/\(carlaID)/devices"
        await server.hold(devicesPath)
        let drain = Task { await reopened.engine.drainQueue() }
        try await eventually("ana's chain lookup is waiting on carla's devices") {
            await server.waitingCount(devicesPath) == 1
        }

        // Expire Ana's old session and sign Ana back in as a returning device: enroll reuses the
        // same store and resets `queue_committed` to 0. Hold `/v1/queue` so the returning device's
        // own stream does not advance the cursor.
        await server.expireSessions(of: "ana")
        await server.hold("/v1/queue")
        try await reopened.engine.signInForDevelopment(name: "ana")
        try await eventually("ana re-enrolled") { await reopened.probe.account.isReady }

        let returnedStore = try #require(await reopened.engine.store)
        #expect(await reopened.engine.committedQueue() == 0)

        // Mark the conversation unverifiable in the reused store so the stale `handleCommit` falls
        // into the unverifiable-conversation commit write if it fails to recheck `batchIsStale`.
        try await returnedStore.write { db in
            try db.execute(
                sql: "UPDATE conversation SET state = ? WHERE server_id = ?",
                arguments: [StoredConversationState.unverifiable.rawValue, conversation]
            )
        }

        // Release the held device-list fetch (now 401 under Ana's expired token): `chain(of:)`
        // returns nil, and the stale `handleCommit` must not advance the returning device's cursor.
        await server.release(devicesPath)
        let drained = await drain.value
        #expect(!drained)
        #expect(await reopened.engine.committedQueue() == 0)

        await reopened.engine.setActive(false)
        await reopened.engine.stopLoops()
        await server.release("/v1/queue")
        await reopened.probe.stop()
    }

    @Test func aPhotoUploadStartedInABatchStillRunsForTheNextAccount() async throws {
        let server = FakeServer()
        let device = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        let carla = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await device.signUp(name: "ana", handle: "ana")
        await device.engine.setActive(true)
        try await eventually("ana connected") { await device.probe.connection == .connected }

        try await carla.signUp(name: "carla", handle: "carla")
        await carla.engine.setActive(true)
        try await eventually("carla connected") { await carla.probe.connection == .connected }

        let anaID = try #require(await device.engine.own?.account)
        let carlaID = try #require(await carla.engine.own?.account)

        // Ana has a profile photo before any conversation exists, so no upload starts yet.
        try await device.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: Self.drainTestPhoto(red: 0.9)))
        #expect(await !device.engine.photoUploading)

        // Ana already accepted Carla, so Carla's group arrives active and its commit batch starts
        // `runPhotoUploads()` from inside Ana's queue batch.
        await server.pretendHasAccepted(anaID, carlaID)
        await server.holdAnswers("/v1/attachments")
        _ = try await carla.engine.createGroup(name: "Crew", memberAccountIDs: [anaID.uuidString])

        try await eventually("ana's photo upload is in flight") {
            await server.answersWaiting("/v1/attachments") == 1
        }
        await server.stopHoldingAnswers("/v1/attachments")
        #expect(await device.engine.photoUploading)

        // Sign Ana out and sign Ben in on the same engine while Ana's upload is still suspended.
        try await device.engine.signOut()
        await device.engine.leavingTask?.value
        try await eventually("signed out") { await device.probe.account == .signedOut }

        try await device.engine.signInForDevelopment(name: "ben")
        try await device.engine.setHandle("ben")
        try await eventually("ben connected") {
            let ready = await device.probe.account.isReady
            let connected = await device.probe.connection == .connected
            return ready && connected
        }
        #expect(await device.engine.photoUploading)

        // Ben sets a profile photo and creates a group with Carla: his upload joins the shared
        // queue while `photoUploading` is still true, so no second worker starts.
        try await device.engine.setProfile(MessagesProfile(name: "Ben", photoJPEG: Self.drainTestPhoto(red: 0.2, green: 0.4, blue: 0.9)))
        let benGroup = try await device.engine.createGroup(name: "Ben Crew", memberAccountIDs: [carlaID.uuidString])
        let benGroupID = try #require(ID16(uuidString: benGroup))
        #expect(await device.engine.photoUploading)
        #expect(await device.engine.photoUploadQueue.contains(benGroupID))

        // Release Ana's held upload: the shared worker must drop Ana's stale upload without
        // committing it and go on to upload and commit Ben's queued photo.
        await server.releaseAnswers("/v1/attachments")
        try await eventually("ben's photo upload is sent") {
            await server.attachments.values.contains {
                $0.owner == "ben" && $0.conversation == benGroupID && $0.expiresAt != nil
            }
        }
        try await eventually("photo upload worker finished") { await !device.engine.photoUploading }

        let benStore = try #require(await device.engine.store)
        let benProfileSent = try await benStore.read { db in
            try Int64.fetchOne(db, sql: "SELECT profile_sent FROM conversation WHERE server_id = ?", arguments: [benGroup])
        }
        #expect(benProfileSent == 1)
        #expect(await server.attachments.values.filter { $0.owner == "ana" }.allSatisfy { $0.expiresAt == nil })

        await device.engine.setActive(false)
        await device.probe.stop()
        await carla.engine.setActive(false)
        await carla.probe.stop()
    }

    private static func drainTestPhoto(red: CGFloat, green: CGFloat = 0.4, blue: CGFloat = 0.2) -> Data {
        let side = 320
        let context = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        let out = NSMutableData()
        let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        _ = CGImageDestinationFinalize(destination)
        return out as Data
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

/// Records whether a suspended queue batch observed `batchIsStale == true` upon resuming.
private actor DrainBatchStaleFlag {
    private(set) var value = false
    func mark() { value = true }
}
