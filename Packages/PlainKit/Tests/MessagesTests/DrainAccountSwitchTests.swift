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
@Suite(.serialized, .timeLimit(.minutes(2))) struct DrainAccountSwitchTests {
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
            if !(await device.engine.hasLiveScope) { await staleFlag.mark() }
        }
        let drain = Task { await device.engine.drainQueue() }
        try await eventually("held before the second row") { await gate.isHeld }

        let store = try #require(await device.engine.store)
        let committedBefore = await device.engine.committedQueue()
        let generationBefore = await device.engine.currentSessionKey.generation
        #expect(committedBefore >= 1)
        let blocksBefore = try await store.read { db in try String.fetchAll(db, sql: "SELECT account_id FROM block") }
        #expect(blocksBefore == [first.uuidString])

        // Invalidate Ana's session on the server and let another request trigger `session_invalid`
        // while the batch is held mid-flight.
        await server.expireSessions(of: "ana")
        _ = try? await device.engine.banRule()
        try await eventually("sign in again") { await device.probe.account == .signInAgain }
        #expect(await device.engine.token == nil)
        #expect(await device.engine.currentSessionKey.generation > generationBefore)

        // Release the held batch: the second row must not apply and `queue_committed` must not move.
        await device.engine.setQueueRowBeforeHandle(nil)
        await gate.release()
        let drained = await drain.value
        #expect(!drained)
        #expect(await staleFlag.value)

        let storeAfter = try #require(await device.engine.store)
        let blocksAfter = try await storeAfter.read { db in try String.fetchAll(db, sql: "SELECT account_id FROM block") }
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

    @Test func aPhotoUploadStartedInABatchNeverRunsForTheNextAccount() async throws {
        let server = FakeServer()
        let transport = DrainRecordingTransport(server)
        let device = await TestDevice.make(transport: transport, baseURL: Self.base, secret: "x")
        let carla = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await device.signUp(name: "ana", handle: "ana")
        try await within("ana active") { await device.engine.setActive(true) }
        try await eventually("ana connected") { await device.probe.connection == .connected }

        try await carla.signUp(name: "carla", handle: "carla")
        try await within("carla active") { await carla.engine.setActive(true) }
        try await eventually("carla connected") { await carla.probe.connection == .connected }

        let anaID = try #require(await device.engine.own?.account)
        let carlaID = try #require(await carla.engine.own?.account)

        // Ana has a profile photo before any conversation exists, so no upload starts yet.
        try await within("ana setProfile") {
            try await device.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: Self.drainTestPhoto(red: 0.9)))
        }
        #expect(await !device.engine.photoUploading)

        // Ana already accepted Carla, so Carla's group arrives active and its commit batch starts
        // `runPhotoUploads()` from inside Ana's queue batch.
        await server.pretendHasAccepted(anaID, carlaID)
        await server.holdAnswers("/v1/attachments")
        let anaGroup = try await within("carla createGroup") {
            try await carla.engine.createGroup(name: "Crew", memberAccountIDs: [anaID.uuidString])
        }
        let anaGroupID = try #require(ID16(uuidString: anaGroup))

        try await eventually("ana's photo upload is in flight") {
            await server.answersWaiting("/v1/attachments") == 1
        }
        await server.stopHoldingAnswers("/v1/attachments")
        #expect(await device.engine.photoUploading)
        let anaAttachmentIDs = Set(await server.attachments.filter { $0.value.owner == "ana" }.keys.map(\.uuidString))

        // Sign Ana out and sign Ben in on the same engine while Ana's upload is still suspended.
        try await within("ana signOut") { try await device.engine.signOut() }
        try await within("ana leaving") { _ = await device.engine.leavingTask?.value }
        try await eventually("signed out") { await device.probe.account == .signedOut }

        try await within("ben signIn") { try await device.engine.signInForDevelopment(name: "ben") }
        try await within("ben setHandle") { try await device.engine.setHandle("ben") }
        try await eventually("ben connected") {
            let ready = await device.probe.account.isReady
            let connected = await device.probe.connection == .connected
            return ready && connected
        }
        // Ben starts with a fresh session: Ana's held upload never occupies Ben's photo worker.
        #expect(await !device.engine.photoUploading)
        #expect(await device.engine.photoUploadQueue.isEmpty)
        let benToken = try #require(await device.engine.token)
        let benAuth = "Bearer \(benToken)"

        // Ben sets a profile photo and creates a group with Carla: Ben's own worker starts and
        // finishes uploading while Ana's held upload is still suspended.
        try await within("ben setProfile") {
            try await device.engine.setProfile(MessagesProfile(name: "Ben", photoJPEG: Self.drainTestPhoto(red: 0.2, green: 0.4, blue: 0.9)))
        }
        let benGroup = try await within("ben createGroup") {
            try await device.engine.createGroup(name: "Ben Crew", memberAccountIDs: [carlaID.uuidString])
        }
        let benGroupID = try #require(ID16(uuidString: benGroup))
        try await eventually("ben's photo upload is sent while ana's is still held") {
            await server.attachments.values.contains {
                $0.owner == "ben" && $0.conversation == benGroupID && $0.expiresAt != nil
            }
        }
        try await eventually("ben's photo upload worker finished") { await !device.engine.photoUploading }

        // Release Ana's held upload: her retired task must not issue any request under Ben's token
        // or write anything for Ana's conversation into Ben's store.
        await server.releaseAnswers("/v1/attachments")
        try await within("ben publishAll") { await device.engine.publishAll() }

        let benStore = try #require(await device.engine.store)
        let benProfileSent = try await benStore.read { db in
            try Int64.fetchOne(db, sql: "SELECT profile_sent FROM conversation WHERE server_id = ?", arguments: [benGroup])
        }
        let anaGroupInBenStore = try await benStore.read { db in
            try Int64.fetchOne(db, sql: "SELECT count(*) FROM conversation WHERE server_id = ?", arguments: [anaGroup]) ?? 0
        }
        #expect(benProfileSent == 1)
        #expect(anaGroupInBenStore == 0)
        #expect(await server.attachments.values.filter { $0.owner == "ana" }.allSatisfy { $0.expiresAt == nil })
        #expect(await !server.attachments.values.contains { $0.owner == "ben" && $0.conversation == anaGroupID })
        let benRequestsForAna = await transport.entries.filter { entry in
            entry.authorization == benAuth
                && (entry.path.contains(anaGroup) || anaAttachmentIDs.contains { entry.path.contains($0) })
        }
        #expect(benRequestsForAna.isEmpty)

        try await within("device inactive") { await device.engine.setActive(false) }
        await device.probe.stop()
        try await within("carla inactive") { await carla.engine.setActive(false) }
        await carla.probe.stop()
    }

    @Test func aListHistoryFetchForOneAccountIsNeverReusedByTheNext() async throws {
        let server = FakeServer()
        let transport = DrainRecordingTransport(server)
        let carlaCloud = InMemorySecretStore()
        let carla1 = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", cloud: carlaCloud)
        try await carla1.signUp(name: "carla", handle: "carla")
        try await within("carla1 active") { await carla1.engine.setActive(true) }
        try await eventually("carla1 connected") { await carla1.probe.connection == .connected }

        let carlaID = try #require(await carla1.engine.own?.account)
        let carla1Device = try #require(await carla1.engine.own?.device)
        let carla1Key = try #require(await carla1.engine.deviceKey)

        // Enroll Carla's second phone and sign carla1 out so Carla's current server list no longer
        // contains carla1Device, while her list history still does.
        let carla2 = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", cloud: carlaCloud)
        try await within("carla2 signIn") { try await carla2.engine.signInForDevelopment(name: "carla") }
        try await eventually("carla2 ready") { await carla2.probe.account.isReady }
        try await within("carla1 signOut") { try await carla1.engine.signOut() }
        try await within("carla1 leaving") { _ = await carla1.engine.leavingTask?.value }
        try await eventually("carla1 removed from list") {
            let devices = await server.devicesOf("carla")
            return !devices.contains(carla1Device) && !devices.isEmpty
        }
        await carla1.probe.stop()
        try await within("carla2 inactive") { await carla2.engine.setActive(false) }
        await carla2.probe.stop()

        let device = await TestDevice.make(transport: transport, baseURL: Self.base, secret: "x")
        try await device.signUp(name: "ana", handle: "ana")
        try await within("ana active") { await device.engine.setActive(true) }
        try await eventually("ana connected") { await device.probe.connection == .connected }

        // Start a list-history fetch for Carla under Ana and hold it on the server.
        try await within("ana loadPins") { _ = await device.engine.loadPins([carlaID]) }
        let historyPath = "/v1/accounts/\(carlaID.uuidString)/devices/history"
        await server.hold(historyPath, of: "ana")
        let anaFetch = Task { await device.engine.learnEarlierDevices([(account: carlaID, device: carla1Device)]) }
        try await eventually("ana's list-history fetch is in flight") {
            await server.waitingCount(historyPath) == 1
        }

        // Switch from Ana to Ben while Ana's fetch is still held.
        try await within("ana signOut") { try await device.engine.signOut() }
        try await within("ana leaving") { _ = await device.engine.leavingTask?.value }
        try await eventually("signed out") { await device.probe.account == .signedOut }

        try await within("ben signIn") { try await device.engine.signInForDevelopment(name: "ben") }
        try await within("ben setHandle") { try await device.engine.setHandle("ben") }
        try await eventually("ben connected") {
            let ready = await device.probe.account.isReady
            let connected = await device.probe.connection == .connected
            return ready && connected
        }

        let benID = try #require(await device.engine.own?.account)
        let benToken = try #require(await device.engine.token)
        let benAuth = "Bearer \(benToken)"
        let benStore = try #require(await device.engine.store)

        // Seed Ben's store with a DM create commit signed by carla1Device so `chain(of:)` must
        // fetch Carla's list history to verify the historical actor device.
        let dmID = Identifiers.dmConversationID(carlaID, benID)
        let now = await device.engine.nowMs
        let commit = try Commit(
            conversationID: dmID, kind: .dm, predVersion: 0, predHash: .zero, op: .create,
            actorAccount: carlaID, actorDevice: carla1Device, issuedAt: now, targets: [],
            members: [Member(account: carlaID, role: .admin), Member(account: benID, role: .admin)]
        )
        let signed = try SignedCommit(signing: commit, with: carla1Key)
        try await benStore.write { db in
            let carlaContact = try db.contactID(carlaID, nowMs: now)
            try db.execute(
                sql: "INSERT INTO conversation (server_id, kind, state, ingest_seq, last_activity_at, created_at, peer_contact_id) VALUES (?, 0, 0, 1, ?, ?, ?)",
                arguments: [dmID.uuidString, Int64(now), Int64(now), carlaContact]
            )
            let row = db.lastInsertedRowID
            try db.execute(
                sql: "INSERT INTO membership_change (conversation_id, version, seq, received, actor_id, commit_hash, change) VALUES (?, 1, 1, 1, ?, ?, ?)",
                arguments: [row, carlaContact, signed.commitHash.raw, SignedBlob.encode(signed.c, signed.sig)]
            )
        }

        // Ask Ben for Carla's chain while Ana's fetch is still held: Ben must issue his own
        // history fetch with Ben's token and build the chain without waiting on or reusing Ana's.
        let benChain = try await within("ben chain") { await device.engine.chain(of: dmID) }
        #expect(benChain?.conversationID == dmID)
        let benHistoryRequests = await transport.entries.filter {
            $0.method == "GET" && $0.path == historyPath && $0.authorization == benAuth
        }
        #expect(!benHistoryRequests.isEmpty)

        await server.release(historyPath)
        try await within("ana list-history fetch") { _ = await anaFetch.value }
        try await within("device inactive") { await device.engine.setActive(false) }
        await device.probe.stop()
    }

    @Test func aCardPictureLoadingForOneAccountNeverBlocksTheNext() async throws {
        let server = FakeServer()
        let transport = DrainRecordingTransport(server)
        let device = await TestDevice.make(transport: transport, baseURL: Self.base, secret: "x")
        let carla = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await device.signUp(name: "ana", handle: "ana")
        try await carla.signUp(name: "carla", handle: "carla")
        try await within("ana active") { await device.engine.setActive(true) }
        try await within("carla active") { await carla.engine.setActive(true) }
        try await eventually("ana and carla connected") {
            let a = await device.probe.connection, c = await carla.probe.connection
            return a == .connected && c == .connected
        }

        // Hold Ana's card-picture download so message row id N stays in Ana's `cardImageLoads`.
        let anaConv = try await within("carla openConversation for ana") {
            try await carla.engine.openConversation(withAccount: await device.accountID)
        }
        await server.hold("GET /v1/attachments/", of: "ana")
        let card = MessageCard(url: URL(string: "https://example.com/card")!, title: "Card", imageAspect: 1)
        let anaMsgID = Identifiers.makeClientID(nowMs: await carla.engine.nowMs).uuidString
        _ = try await within("carla send card to ana") {
            await carla.engine.send(
                OutgoingMessage(text: "", card: card, cardImage: Self.drainTestPhoto(red: 0.8)),
                id: anaMsgID, sentAt: Date(), conversationID: anaConv
            )
        }
        try await eventually("ana's card picture download is in flight") {
            await server.waitingCount("GET /v1/attachments/") == 1
        }
        let anaStore = try #require(await device.engine.store)
        let anaRowID = try #require(try await anaStore.read { db in
            try Int64.fetchOne(db, sql: "SELECT message_id FROM attachment WHERE kind = 2 AND direction = 0 LIMIT 1")
        })
        #expect(await device.engine.cardImageLoads.contains(anaRowID))

        // Switch from Ana to Ben while Ana's card-picture request is still held.
        try await within("ana signOut") { try await device.engine.signOut() }
        try await within("ana leaving") { _ = await device.engine.leavingTask?.value }
        try await eventually("signed out") { await device.probe.account == .signedOut }

        try await within("ben signIn") { try await device.engine.signInForDevelopment(name: "ben") }
        try await within("ben setHandle") { try await device.engine.setHandle("ben") }
        try await eventually("ben connected") {
            let ready = await device.probe.account.isReady
            let connected = await device.probe.connection == .connected
            return ready && connected
        }
        #expect(await !device.engine.cardImageLoads.contains(anaRowID))
        let benToken = try #require(await device.engine.token)
        let benAuth = "Bearer \(benToken)"

        // Carla sends a card with a picture to Ben: Ben's fresh store assigns the same row id N,
        // and Ben must issue his own download request and store the picture.
        let benConv = try await within("carla openConversation for ben") {
            try await carla.engine.openConversation(withAccount: await device.accountID)
        }
        let benMsgID = Identifiers.makeClientID(nowMs: await carla.engine.nowMs).uuidString
        _ = try await within("carla send card to ben") {
            await carla.engine.send(
                OutgoingMessage(text: "", card: card, cardImage: Self.drainTestPhoto(red: 0.2, green: 0.6, blue: 0.9)),
                id: benMsgID, sentAt: Date(), conversationID: benConv
            )
        }
        let benStore = try #require(await device.engine.store)
        try await eventually("ben's card picture is downloaded and stored") {
            let state = try? await benStore.read { db in
                try Int64.fetchOne(db, sql: "SELECT state FROM attachment WHERE message_id = ? AND kind = 2 AND direction = 0 LIMIT 1", arguments: [anaRowID])
            }
            return state == 2
        }
        let benLoads = await transport.entries.filter {
            $0.method == "GET" && $0.path.hasPrefix("/v1/attachments/") && $0.authorization == benAuth
        }
        #expect(!benLoads.isEmpty)

        await server.release("GET /v1/attachments/")
        try await within("device inactive") { await device.engine.setActive(false) }
        await device.probe.stop()
        try await within("carla inactive") { await carla.engine.setActive(false) }
        await carla.probe.stop()
    }

    @Test func aBatchSwitchedMidwayReturnsFalseAndPublishesNothingForTheNext() async throws {
        let server = FakeServer()
        let device = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        let carla = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await device.signUp(name: "ana", handle: "ana")
        try await carla.signUp(name: "carla", handle: "carla")
        try await within("ana active") { await device.engine.setActive(true) }
        try await within("carla active") { await carla.engine.setActive(true) }
        try await eventually("ana and carla connected") {
            let a = await device.probe.connection, c = await carla.probe.connection
            return a == .connected && c == .connected
        }

        // Establish a DM and stop Ana's stream so two new messages wait in Ana's queue.
        let anaConv = try await within("carla openConversation") {
            try await carla.engine.openConversation(withAccount: await device.accountID)
        }
        _ = try await within("carla send seed") { await carla.send("seed", in: anaConv) }
        try await eventually("ana received seed") {
            let delivered = await carla.item("seed", in: anaConv)?.delivery == .delivered
            let queued = await server.queuedEnvelopes("ana") == 0
            return delivered && queued
        }
        try await within("ana closeForTest") { try await device.engine.closeForTest() }
        await server.dropStreams()

        _ = try await within("carla send first") { await carla.send("first", in: anaConv) }
        _ = try await within("carla send second") { await carla.send("second", in: anaConv) }
        try await eventually("two envelopes queued for ana") { await server.queuedEnvelopes("ana") >= 2 }
        try await within("carla closeForTest") { try await carla.engine.closeForTest() }
        await carla.probe.stop()

        // Let the first row handle (adding `anaConv` to `touched`), then pause before the second.
        let gate = RowGate(holdOnCall: 2)
        try await within("set queueRowBeforeHandle") {
            await device.engine.setQueueRowBeforeHandle { await gate.pass() }
        }
        let drain = Task { await device.engine.drainQueue() }
        try await eventually("held before the second row") { await gate.isHeld }

        // Switch from Ana to Ben while Ana's batch is paused mid-flight.
        try await within("ana signOut") { try await device.engine.signOut() }
        try await within("ana leaving") { _ = await device.engine.leavingTask?.value }
        try await eventually("signed out") { await device.probe.account == .signedOut }

        try await within("ben signIn") { try await device.engine.signInForDevelopment(name: "ben") }
        try await within("ben setHandle") { try await device.engine.setHandle("ben") }
        try await eventually("ben connected") {
            let ready = await device.probe.account.isReady
            let connected = await device.probe.connection == .connected
            return ready && connected
        }

        // Record every event delivered to listeners after the switch settles.
        let recorder = DrainEventRecorder()
        let stream = device.engine.events()
        let listenTask = Task {
            for await event in stream {
                await recorder.record(event)
            }
        }
        try await eventually("listener saw ben ready") { await recorder.sawReady }
        try await within("ben publishAll before resume") { await device.engine.publishAll() }
        await recorder.clear()

        // Resume Ana's held batch: it must return false and emit nothing about Ana's rows.
        try await within("clear queueRowBeforeHandle") { await device.engine.setQueueRowBeforeHandle(nil) }
        await gate.release()
        let drained = try await within("ana drain") { await drain.value }
        #expect(!drained)
        try await within("ben publishAll after resume") { await device.engine.publishAll() }

        let leakedConversations = await recorder.leakedConversation(anaConv)
        let leakedMessagesChanged = await recorder.leakedMessagesChanged(anaConv)
        #expect(!leakedConversations)
        #expect(!leakedMessagesChanged)

        listenTask.cancel()
        try await within("device inactive") { await device.engine.setActive(false) }
        await device.probe.stop()
    }

    @Test func aWriteSubmittedBeforeASameAccountSignInLandsBeforeTheNewSessionReads() async throws {
        let server = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-messages-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let anaSecrets = InMemorySecretStore()
        let device = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: anaSecrets, directory: directory)
        let carla = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await device.signUp(name: "ana", handle: "ana")
        try await carla.signUp(name: "carla", handle: "carla")
        try await within("ana active") { await device.engine.setActive(true) }
        try await within("carla active") { await carla.engine.setActive(true) }
        try await eventually("ana and carla connected") {
            let a = await device.probe.connection, c = await carla.probe.connection
            return a == .connected && c == .connected
        }

        // Settle a DM and pause Ana's `applyBody` right after its committing write.
        let conversation = try await within("carla openConversation") {
            try await carla.engine.openConversation(withAccount: await device.accountID)
        }
        _ = try await within("carla send seed") { await carla.send("seed", in: conversation) }
        try await eventually("ana received seed") {
            let delivered = await carla.item("seed", in: conversation)?.delivery == .delivered
            let queued = await server.queuedEnvelopes("ana") == 0
            return delivered && queued
        }

        let applyGate = RowGate(holdOnCall: 1)
        try await within("set applyAfterWrite") {
            await device.engine.setApplyAfterWrite { await applyGate.pass() }
        }
        _ = try await within("carla send before-resignin") { await carla.send("before-resignin", in: conversation) }
        try await eventually("ana applyBody suspended after write") { await applyGate.isHeld }

        // Hold an in-flight write of session A inside the database writer queue while same-account
        // re-sign-in retires A's lease and waits on the store barrier.
        let oldStore = try #require(await device.engine.store)
        let writeGate = WriteGate()
        defer { writeGate.release() }
        let preWrite = Task.detached {
            try await oldStore.write { db in
                try db.setEngineValue("test.pre_retire", Data("committed".utf8))
                writeGate.enterAndWait()
            }
        }
        try await eventually("pre-retirement write entered SQLite writer") { writeGate.isEntered }

        await server.expireSessions(of: "ana")
        let reSignIn = Task { try await device.engine.signInForDevelopment(name: "ana") }
        try await eventually("same-account sign-in retired old lease") { !oldStore.lease.isOpen }

        // Release the in-flight write: the new session's barrier lets it finish before reading.
        writeGate.release()
        try await within("preWrite") { try await preWrite.value }
        try await within("ana reSignIn") { try await reSignIn.value }
        try await within("clear applyAfterWrite") { await device.engine.setApplyAfterWrite(nil) }
        await applyGate.release()
        try await eventually("ana re-enrolled") { await device.probe.account.isReady }

        let newStore = try #require(await device.engine.store)
        #expect(newStore.sameBase(oldStore))
        #expect(newStore.lease.isOpen)
        #expect(!oldStore.lease.isOpen)

        // The new session's first read sees the consistent state including A's pre-retirement writes.
        let preRetireValue = try await newStore.read { db in try db.engineValue("test.pre_retire") }
        let messagePresent = try await newStore.read { db in
            try Int64.fetchOne(db, sql: "SELECT count(*) FROM message WHERE body = 'before-resignin'") ?? 0
        }
        #expect(preRetireValue == Data("committed".utf8))
        #expect(messagePresent == 1)

        // Any write submitted by A through its retired SessionStore after retirement fails and
        // writes nothing into the store.
        await #expect(throws: StoreRetired.self) {
            try await oldStore.write { db in
                try db.setEngineValue("test.after_retire", Data("stale".utf8))
            }
        }
        let attempted = await oldStore.attempt("test.afterRetire") { db -> Bool in
            try db.setEngineValue("test.after_retire_attempt", Data("stale".utf8))
            return true
        }
        #expect(attempted == nil)

        let afterWrite = try await newStore.read { db in try db.engineValue("test.after_retire") }
        let afterAttempt = try await newStore.read { db in try db.engineValue("test.after_retire_attempt") }
        #expect(afterWrite == nil)
        #expect(afterAttempt == nil)

        try await within("device inactive") { await device.engine.setActive(false) }
        await device.probe.stop()
        try await within("carla inactive") { await carla.engine.setActive(false) }
        await carla.probe.stop()
    }

    @Test func aLateHandleAnswerNeverRemovesTheNextSessionFile() async throws {
        let server = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-messages-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let device = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", directory: directory)

        // Start Ana's handle write with the server's answer held in flight.
        try await within("ana signIn") { try await device.engine.signInForDevelopment(name: "ana") }
        await server.holdAnswers("/v1/account/handle", of: "ana", true)
        let anaHandle = Task { try? await device.engine.setHandle("ana") }
        try await eventually("ana's handle answer is held") {
            await server.answersWaiting("/v1/account/handle") == 1
        }
        await server.stopHoldingAnswers("/v1/account/handle")

        // Switch from Ana to Ben and finish Ben's handle setup.
        try await within("ana signOut") { try await device.engine.signOut() }
        try await within("ana leaving") { _ = await device.engine.leavingTask?.value }
        try await eventually("signed out") { await device.probe.account == .signedOut }

        try await within("ben signIn") { try await device.engine.signInForDevelopment(name: "ben") }
        try await within("ben setHandle") { try await device.engine.setHandle("ben") }
        try await eventually("ben ready") { await device.probe.account.isReady }

        let benState = await device.probe.account
        let benAccount = try #require(benState.account)
        let sessionURL = directory.appending(path: "session.json")
        let beforeSession = try JSONDecoder().decode(StoredSession.self, from: Data(contentsOf: sessionURL))
        #expect(beforeSession.accountID == benAccount.id)
        #expect(beforeSession.handle == "ben")

        // Release Ana's late handle answer: Ben's session.json and account state must stay intact.
        await server.releaseAnswers("/v1/account/handle")
        try await within("ana handle") { _ = await anaHandle.value }

        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        let afterSession = try JSONDecoder().decode(StoredSession.self, from: Data(contentsOf: sessionURL))
        #expect(afterSession.accountID == benAccount.id)
        #expect(afterSession.handle == "ben")
        let engineSession = await device.engine.session
        #expect(engineSession?.accountID == benAccount.id)
        #expect(engineSession?.handle == "ben")
        #expect(await device.engine.accountState == benState)
        #expect(await device.probe.account == benState)

        try await within("device inactive") { await device.engine.setActive(false) }
        await device.probe.stop()
    }

    @Test func aFailedFirstEnrollmentNeverRemovesTheNextAccountsStore() async throws {
        let server = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-messages-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let device = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", directory: directory)
        let carla = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await carla.signUp(name: "carla", handle: "carla")
        try await within("carla active") { await carla.engine.setActive(true) }
        try await eventually("carla connected") { await carla.probe.connection == .connected }

        // Pause Ana's first enrollment right after its first store write commits.
        try await within("ana signIn") { try await device.engine.signInForDevelopment(name: "ana") }
        let gate = RowGate(holdOnCall: 1)
        try await within("set enrollAfterStoreWrite") {
            await device.engine.setEnrollAfterStoreWrite { await gate.pass() }
        }
        let anaEnroll = Task { try? await device.engine.setHandle("ana") }
        try await eventually("ana enrollment paused after first store write") { await gate.isHeld }
        try await within("clear enrollAfterStoreWrite") { await device.engine.setEnrollAfterStoreWrite(nil) }

        // Switch from Ana to Ben and let Ben enroll, open a DM, and write into Attachments.
        try await within("ana signOut") { try await device.engine.signOut() }
        try await within("ana leaving") { _ = await device.engine.leavingTask?.value }
        try await eventually("signed out") { await device.probe.account == .signedOut }

        try await within("ben signIn") { try await device.engine.signInForDevelopment(name: "ben") }
        try await within("ben setHandle") { try await device.engine.setHandle("ben") }
        try await eventually("ben connected") {
            let ready = await device.probe.account.isReady
            let connected = await device.probe.connection == .connected
            return ready && connected
        }

        let conversation = try await within("ben openConversation") {
            try await device.engine.openConversation(withAccount: await carla.accountID)
        }
        let photoURL = FileManager.default.temporaryDirectory.appending(path: "plain-picked-\(UUID().uuidString).jpg")
        try Self.drainTestPhoto(red: 0.3, green: 0.7, blue: 0.4).write(to: photoURL)
        defer { try? FileManager.default.removeItem(at: photoURL) }
        let attachment = OutgoingAttachment(
            kind: .photo, file: photoURL, mimeType: "image/jpeg", width: 320, height: 320, isPrepared: true
        )
        let msgID = Identifiers.makeClientID(nowMs: await device.engine.nowMs).uuidString
        let sent = try await within("ben send photo") {
            await device.engine.send(
                OutgoingMessage(text: "hello ben", attachments: [attachment]),
                id: msgID, sentAt: Date(), conversationID: conversation
            )
        }
        #expect(sent)

        let sqliteURL = directory.appending(path: "messages.sqlite")
        let attachmentsURL = directory.appending(path: "Attachments")
        #expect(FileManager.default.fileExists(atPath: sqliteURL.path))
        #expect(FileManager.default.fileExists(atPath: attachmentsURL.path))

        // Resume Ana's retired enrollment so it fails: Ben's store and Attachments must stay.
        await gate.release()
        try await within("ana enroll") { _ = await anaEnroll.value }

        #expect(FileManager.default.fileExists(atPath: sqliteURL.path))
        #expect(FileManager.default.fileExists(atPath: attachmentsURL.path))
        let page = try await within("ben messages") {
            await device.engine.messages(conversationID: conversation, limit: 20)
        }
        #expect(page.items.contains { $0.id == msgID })
        let benStore = try #require(await device.engine.store)
        let convCount = try await benStore.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM conversation WHERE server_id = ?", arguments: [conversation]) ?? 0
        }
        #expect(convCount == 1)

        try await within("device inactive") { await device.engine.setActive(false) }
        await device.probe.stop()
        try await within("carla inactive") { await carla.engine.setActive(false) }
        await carla.probe.stop()
    }

    @Test func aProgressCallbackAfterASwitchChangesNothing() async throws {
        let server = FakeServer()
        let transport = DelayedProgressUploadTransport(server)
        let device = await TestDevice.make(transport: transport, baseURL: Self.base, secret: "x")
        let carla = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await device.signUp(name: "ana", handle: "ana")
        try await carla.signUp(name: "carla", handle: "carla")
        try await within("ana active") { await device.engine.setActive(true) }
        try await within("carla active") { await carla.engine.setActive(true) }
        try await eventually("ana and carla connected") {
            let a = await device.probe.connection, c = await carla.probe.connection
            return a == .connected && c == .connected
        }

        // Start a photo upload for Ana whose transport holds the upload and retains its progress closure.
        let anaConv = try await within("ana openConversation") {
            try await device.engine.openConversation(withAccount: await carla.accountID)
        }
        let photoURL = FileManager.default.temporaryDirectory.appending(path: "plain-progress-\(UUID().uuidString).jpg")
        try Self.drainTestPhoto(red: 0.7, green: 0.2, blue: 0.5).write(to: photoURL)
        defer { try? FileManager.default.removeItem(at: photoURL) }
        let anaMsgID = Identifiers.makeClientID(nowMs: await device.engine.nowMs).uuidString
        let sent = try await within("ana send photo") {
            await device.engine.send(
                OutgoingMessage(
                    text: "",
                    attachments: [OutgoingAttachment(kind: .photo, file: photoURL, mimeType: "image/jpeg", width: 320, height: 320, isPrepared: true)]
                ),
                id: anaMsgID, sentAt: Date(), conversationID: anaConv
            )
        }
        #expect(sent)
        try await eventually("ana's attachment upload is held") { await transport.uploadHeld }

        // Switch from Ana to Ben while Ana's upload progress closure is still retained.
        try await within("ana signOut") { try await device.engine.signOut() }
        try await within("ana leaving") { _ = await device.engine.leavingTask?.value }
        try await eventually("signed out") { await device.probe.account == .signedOut }

        try await within("ben signIn") { try await device.engine.signInForDevelopment(name: "ben") }
        try await within("ben setHandle") { try await device.engine.setHandle("ben") }
        try await eventually("ben connected") {
            let ready = await device.probe.account.isReady
            let connected = await device.probe.connection == .connected
            return ready && connected
        }
        let benState = await device.probe.account

        // Record events delivered to listeners after the switch settles.
        let recorder = DrainEventRecorder()
        let stream = device.engine.events()
        let listenTask = Task {
            for await event in stream {
                await recorder.record(event)
            }
        }
        try await eventually("listener saw ben ready") { await recorder.sawReady }
        try await within("ben publishAll before progress") { await device.engine.publishAll() }
        await recorder.clear()

        // Fire Ana's delayed upload progress callback after the switch.
        await device.engine.setUploadProgressHandledForTest { fraction in
            await transport.recordProgressHandled(fraction)
        }
        try await within("fire delayed progress") { await transport.fireProgress(0.5) }
        try await eventually("delayed progress callback handled") {
            await transport.handledProgress.contains { $0 >= 0.5 }
        }
        await device.engine.setUploadProgressHandledForTest(nil)
        try await within("ben publishAll after progress") { await device.engine.publishAll() }

        #expect(!(await recorder.leakedTransfer(anaMsgID)))
        #expect(await recorder.transferCount == 0)
        #expect(await device.engine.transferShown.isEmpty)
        #expect(await device.probe.account == benState)

        try await within("release upload transport") { await transport.release() }
        listenTask.cancel()
        try await within("device inactive") { await device.engine.setActive(false) }
        await device.probe.stop()
        try await within("carla inactive") { await carla.engine.setActive(false) }
        await carla.probe.stop()
    }

    @Test func aSnapshotAskedByTheNewSessionIsWrittenAfterAnOldPass() async throws {
        let server = FakeServer()
        let root = FileManager.default.temporaryDirectory.appending(path: "plain-messages-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "store")
        let files = MessagesSharedFiles(container: root.appending(path: "group"))
        let device = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", directory: directory, shared: files)
        let carla = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await device.signUp(name: "ana", handle: "ana")
        try await carla.signUp(name: "carla", handle: "carla")
        try await within("ana inactive") { await device.engine.setActive(false) }
        try await within("ana stopLoops") { await device.engine.stopLoops() }
        try await within("carla inactive") { await carla.engine.setActive(false) }
        try await within("carla stopLoops") { await carla.engine.stopLoops() }
        await server.dropStreams()
        try await eventually("ana's earlier snapshot finished") { !(await device.engine.snapshotWriting) }

        let anaID = try #require(await device.engine.own?.account)
        let carlaID = try #require(await carla.engine.own?.account)
        let carlaDevice = try #require(await carla.engine.own?.device)
        let carlaKey = try #require(try carla.secrets.deviceKey())

        // Seed Ana's store with a DM commit from Carla (whose pin Ana does not hold), so Ana's
        // trust snapshot pass suspends inside `chain(of:)` fetching Carla's device list.
        let dmID = Identifiers.dmConversationID(carlaID, anaID)
        let now = await device.engine.nowMs
        let commit = try Commit(
            conversationID: dmID, kind: .dm, predVersion: 0, predHash: .zero, op: .create,
            actorAccount: carlaID, actorDevice: carlaDevice, issuedAt: now, targets: [],
            members: [Member(account: carlaID, role: .admin), Member(account: anaID, role: .admin)]
        )
        let signed = try SignedCommit(signing: commit, with: carlaKey)
        let anaStore = try #require(await device.engine.store)
        try await anaStore.write { db in
            let carlaContact = try db.contactID(carlaID, nowMs: now)
            try db.execute(
                sql: "INSERT INTO conversation (server_id, kind, state, ingest_seq, last_activity_at, created_at, peer_contact_id) VALUES (?, 0, 0, 1, ?, ?, ?)",
                arguments: [dmID.uuidString, Int64(now), Int64(now), carlaContact]
            )
            let row = db.lastInsertedRowID
            try db.execute(
                sql: "INSERT INTO membership_change (conversation_id, version, seq, received, actor_id, commit_hash, change) VALUES (?, 1, 1, 1, ?, ?, ?)",
                arguments: [row, carlaContact, signed.commitHash.raw, SignedBlob.encode(signed.c, signed.sig)]
            )
        }

        // Hold Carla's device-list fetch for Ana and start Ana's bound forced snapshot pass.
        let devicesPath = "GET /v1/accounts/\(carlaID.uuidString)/devices"
        await server.hold(devicesPath, of: "ana")
        let anaPass = Task { await device.engine.backgroundRefresh() }
        try await eventually("ana's snapshot pass is held on transport") {
            let waiting = await server.waitingCount(devicesPath) == 1
            let writing = await device.engine.snapshotWriting
            return waiting && writing
        }

        // Switch from Ana to Ben while Ana's snapshot pass is still holding the writer.
        try await within("ana signOut") { try await device.engine.signOut() }
        try await within("ana leaving") { _ = await device.engine.leavingTask?.value }
        try await eventually("signed out") { await device.probe.account == .signedOut }

        try await within("ben signIn") { try await device.engine.signInForDevelopment(name: "ben") }
        try await within("ben setHandle") { try await device.engine.setHandle("ben") }
        try await eventually("ben ready") { await device.probe.account.isReady }
        let benID = try #require(await device.engine.own?.account)
        let benDevice = try #require(await device.engine.own?.device)

        // Ben requests a forced snapshot while Ana's pass still holds the engine-wide writer.
        try await within("ben backgroundRefresh") { await device.engine.backgroundRefresh() }
        #expect(await device.engine.snapshotWriting)
        #expect(!FileManager.default.fileExists(atPath: files.trustSnapshot.path))

        // Release Ana's held pass: Ana's pass writes nothing, and Ben's queued pass writes the file.
        await server.release(devicesPath)
        try await within("ana snapshot pass") { await anaPass.value }
        try await eventually("snapshot writer finished") { !(await device.engine.snapshotWriting) }

        let sessionFile = try #require(MessagesSessionFile.read(files.session))
        #expect(sessionFile.signedIn)
        #expect(sessionFile.accountID == benID)
        #expect(sessionFile.deviceID == benDevice)
        let snapshot = try #require(files.snapshot(secrets: device.secrets, session: sessionFile))
        #expect(snapshot.accountID == benID)
        #expect(snapshot.deviceID == benDevice)
        #expect(snapshot.selfHandle == "ben")
        #expect(snapshot.conversation(dmID) == nil)

        try await within("device inactive") { await device.engine.setActive(false) }
        await device.probe.stop()
        try await within("carla inactive") { await carla.engine.setActive(false) }
        await carla.probe.stop()
    }

    /// Design §13 [r29]: a same-account sign-in while a video's staging copy is in flight revokes
    /// the old session's lease and removes its staging folder; after release, no message row points
    /// at a missing attachment file and the send reports not stored.
    @Test func aSameAccountSignInDuringAVideoCopyLeavesNoRowWithoutItsFile() async throws {
        let pair = try await Pair.make()
        let ana = pair.ana
        let conversation = pair.conversation
        let videoURL = FileManager.default.temporaryDirectory.appending(path: "plain-media-stage-\(UUID().uuidString).mp4")
        try Data(repeating: 0xAB, count: 64_000).write(to: videoURL)
        defer { try? FileManager.default.removeItem(at: videoURL) }

        let gate = RowGate(holdOnCall: 1)
        await ana.engine.setStagingHook { await gate.pass() }
        let clientID = Identifiers.makeClientID(nowMs: await ana.engine.nowMs).uuidString
        let video = OutgoingAttachment(
            kind: .video, file: videoURL, mimeType: "video/mp4", width: 1280, height: 720, durationMs: 5_000, isPrepared: true
        )
        let sending = Task {
            await ana.engine.send(
                OutgoingMessage(text: "clip", attachments: [video]), id: clientID, sentAt: Date(), conversationID: conversation
            )
        }
        try await eventually("staging copy is held") { await gate.isHeld }

        // Same-account sign-in retires the old session (revoking its store lease and deleting its
        // staging folder) and establishes a new session over the same store.
        try await within("same-account sign-in") { try await ana.engine.signInForDevelopment(name: "ana") }
        try await eventually("ana ready after same-account sign-in") {
            let ready = await ana.probe.account.isReady
            let enrolled = await ana.engine.session?.enrolled == true
            return ready && enrolled
        }

        await gate.release()
        await ana.engine.setStagingHook(nil)
        let stored = try await within("held video send finishes") { await sending.value }
        #expect(stored == false)

        let store = try #require(await ana.engine.store)
        let client = try #require(ID16(uuidString: clientID))
        let messageCount = try await store.read { db in
            try db.int("SELECT count(*) FROM message WHERE client_id = ?", [client.bytes]) ?? 0
        }
        #expect(messageCount == 0)

        let folder = try #require(await ana.engine.attachmentsFolder())
        let attachmentFiles = try await store.read { db in
            try String.fetchAll(db, sql: "SELECT file_name FROM attachment WHERE file_name IS NOT NULL")
        }
        for name in attachmentFiles {
            #expect(FileManager.default.fileExists(atPath: folder.appending(path: name).path))
        }
        await pair.stop()
    }

    /// Design §14 [r37]: a draft saved while a video's staging copy is in flight is preserved when
    /// the video's admission write commits.
    @Test func aDraftTypedDuringAVideoCopyIsKept() async throws {
        let pair = try await Pair.make()
        let ana = pair.ana
        let conversation = pair.conversation
        let videoURL = FileManager.default.temporaryDirectory.appending(path: "plain-media-draft-\(UUID().uuidString).mp4")
        try Data(repeating: 0xCD, count: 64_000).write(to: videoURL)
        defer { try? FileManager.default.removeItem(at: videoURL) }

        await ana.engine.setDraft("before send", conversationID: conversation)
        #expect(await ana.engine.draft(conversationID: conversation) == "before send")

        let gate = RowGate(holdOnCall: 1)
        await ana.engine.setStagingHook { await gate.pass() }
        let clientID = Identifiers.makeClientID(nowMs: await ana.engine.nowMs).uuidString
        let video = OutgoingAttachment(
            kind: .video, file: videoURL, mimeType: "video/mp4", width: 1280, height: 720, durationMs: 5_000, isPrepared: true
        )
        let sending = Task {
            await ana.engine.send(
                OutgoingMessage(text: "clip", attachments: [video]), id: clientID, sentAt: Date(), conversationID: conversation
            )
        }
        try await eventually("staging copy is held") { await gate.isHeld }

        try await within("save draft during copy") {
            await ana.engine.setDraft("typed while copying", conversationID: conversation)
        }
        #expect(await ana.engine.draft(conversationID: conversation) == "typed while copying")

        await gate.release()
        await ana.engine.setStagingHook(nil)
        let stored = try await within("video send commits") { await sending.value }
        #expect(stored == true)
        #expect(await ana.engine.draft(conversationID: conversation) == "typed while copying")
        await pair.stop()
    }

    /// Design §14 [r38]: Undo Send while a video's staging copy is held cancels the pending
    /// admission; after release, no message row, no outbox item, and no outgoing attachment remain.
    @Test func anUndoDuringAVideoCopyCancelsTheSend() async throws {
        let pair = try await Pair.make()
        let ana = pair.ana
        let conversation = pair.conversation
        let videoURL = FileManager.default.temporaryDirectory.appending(path: "plain-media-undo-\(UUID().uuidString).mp4")
        try Data(repeating: 0xEF, count: 64_000).write(to: videoURL)
        defer { try? FileManager.default.removeItem(at: videoURL) }

        let gate = RowGate(holdOnCall: 1)
        await ana.engine.setStagingHook { await gate.pass() }
        let clientID = Identifiers.makeClientID(nowMs: await ana.engine.nowMs).uuidString
        let video = OutgoingAttachment(
            kind: .video, file: videoURL, mimeType: "video/mp4", width: 1280, height: 720, durationMs: 5_000, isPrepared: true
        )
        let sending = Task {
            await ana.engine.sendOutcome(
                OutgoingMessage(text: "undo me", attachments: [video]), id: clientID, sentAt: Date(), conversationID: conversation
            )
        }
        try await eventually("staging copy is held") { await gate.isHeld }

        try await within("unsend during copy") {
            try await ana.engine.unsend(messageID: clientID, conversationID: conversation)
        }

        await gate.release()
        await ana.engine.setStagingHook(nil)
        let outcome = try await within("cancelled video send finishes") { await sending.value }
        #expect(outcome == .cancelled)

        let store = try #require(await ana.engine.store)
        let client = try #require(ID16(uuidString: clientID))
        let messageCount = try await store.read { db in
            try db.int("SELECT count(*) FROM message WHERE client_id = ?", [client.bytes]) ?? 0
        }
        let outboxCount = try await store.read { db in
            try db.int("SELECT count(*) FROM outbox WHERE client_id = ?", [client.bytes]) ?? 0
        }
        let attachmentCount = try await store.read { db in
            try db.int("SELECT count(*) FROM attachment") ?? 0
        }
        #expect(messageCount == 0)
        #expect(outboxCount == 0)
        #expect(attachmentCount == 0)
        let folder = try #require(await ana.engine.attachmentsFolder())
        let outgoingFiles = (try? FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "Outgoing").path)) ?? []
        #expect(outgoingFiles.isEmpty)
        #expect(await pair.server.count("/v1/attachments") == 0)
        await pair.stop()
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

/// Records whether a suspended queue batch observed `hasLiveScope == false` upon resuming.
private actor DrainBatchStaleFlag {
    private(set) var value = false
    func mark() { value = true }
}

/// Wraps `FakeServer` to hold the first attachment upload and fire its progress callback on demand.
private actor DelayedProgressUploadTransport: MessagesTransport {
    let inner: FakeServer
    private var captured = false
    private var heldProgress: (@Sendable (Double) -> Void)?
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var uploadHeld = false
    private(set) var handledProgress: [Double] = []
    private var released = false

    init(_ inner: FakeServer) { self.inner = inner }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await inner.data(for: request)
    }

    func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
        try await inner.stream(for: request)
    }

    func upload(_ request: URLRequest, fromFile file: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> HTTPURLResponse {
        if !captured {
            captured = true
            heldProgress = progress
            uploadHeld = true
            if !released {
                await withCheckedContinuation { continuation = $0 }
            }
            try Task.checkCancellation()
        }
        return try await inner.upload(request, fromFile: file, progress: progress)
    }

    func fireProgress(_ fraction: Double) {
        heldProgress?(fraction)
    }

    func recordProgressHandled(_ fraction: Double) {
        handledProgress.append(fraction)
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

/// Records backend events emitted after a session switch to assert no stale publication leaks.
private actor DrainEventRecorder {
    private(set) var sawReady = false
    private var conversationIDs: Set<String> = []
    private var messagesChangedIDs: Set<String> = []
    private var transferMessageIDs: Set<String> = []
    private(set) var transferCount = 0

    func record(_ event: MessagesBackendEvent) {
        switch event {
        case .account(let state) where state.isReady:
            sawReady = true
        case .conversations(let list):
            for c in list { conversationIDs.insert(c.id) }
        case .messagesChanged(let id):
            messagesChangedIDs.insert(id)
        case .transfer(_, let messageID, _):
            transferCount += 1
            transferMessageIDs.insert(messageID)
        default:
            break
        }
    }

    func clear() {
        conversationIDs = []
        messagesChangedIDs = []
        transferMessageIDs = []
        transferCount = 0
    }

    func leakedConversation(_ id: String) -> Bool { conversationIDs.contains(id) }
    func leakedMessagesChanged(_ id: String) -> Bool { messagesChangedIDs.contains(id) }
    func leakedTransfer(_ messageID: String) -> Bool { transferMessageIDs.contains(messageID) }
}

/// Synchronizes a synchronous database closure with async test code.
private final class WriteGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var entered = false
    private var released = false

    var isEntered: Bool {
        condition.lock()
        defer { condition.unlock() }
        return entered
    }

    func enterAndWait() {
        condition.lock()
        entered = true
        let deadline = Date().addingTimeInterval(5)
        while !released && Date() < deadline {
            condition.wait(until: deadline)
        }
        condition.unlock()
    }

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }
}
