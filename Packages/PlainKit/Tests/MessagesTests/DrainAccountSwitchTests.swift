import CoreGraphics
import Foundation
import ImageIO
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing
import UniformTypeIdentifiers

@Suite(.serialized, .timeLimit(.minutes(2))) struct DrainAccountSwitchTests {
    static let base = URL(string: "https://fake.invalid")!

    @Test func aQueuePageFetchedAsOneAccountNeverReachesTheNext() async throws {
        let server = FakeServer()
        let device = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await device.signUp(name: "ana", handle: "ana")
        await device.engine.setActive(true)
        try await eventually("ana connected") { await device.probe.connection == .connected }

        // So the queued row stays for `drainQueue` to fetch.
        await device.engine.setActive(false)
        await device.engine.stopLoops()
        await server.dropStreams()

        let blocked = ID16.random()
        let now = await device.engine.nowMs
        await server.inject([
            "kind": "block", "at": now, "account_id": blocked.uuidString, "blocked": true,
        ], to: "ana")

        await server.holdAnswers("/v1/queue")
        let drain = Task { await device.engine.drainQueue() }
        try await eventually("ana's queue answer is in flight") { await server.answersWaiting("/v1/queue") == 1 }
        await server.stopHoldingAnswers("/v1/queue")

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

        // So both queued rows stay for `drainQueue` to fetch.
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

        let gate = RowGate(holdOnCall: 2)
        await device.engine.setQueueRowBeforeHandle { await gate.pass() }
        let drain = Task { await device.engine.drainQueue() }
        try await eventually("held before the second row") { await gate.isHeld }

        try await device.engine.signOut()
        await device.engine.leavingTask?.value
        try await eventually("signed out") { await device.probe.account == .signedOut }

        try await device.engine.signInForDevelopment(name: "ben")
        try await device.engine.setHandle("ben")
        try await eventually("ben ready") { await device.probe.account.isReady }

        let benStore = try #require(await device.engine.store)
        #expect(try await benStore.read { db in try String.fetchAll(db, sql: "SELECT account_id FROM block") }.isEmpty)
        #expect(await device.engine.committedQueue() == 0)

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

        // With Ana viewing, her next received message gathers both a delivered and a read receipt.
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

        // Her batch then stops at its second row: the first one's receipts are gathered and not yet
        // stored.
        try await device.engine.closeForTest()
        _ = await benPhone.send("hello", in: conversation)
        try await eventually("ben's message is sent") {
            await benPhone.item("hello", in: conversation)?.delivery ?? .sending >= .sent
        }
        await server.inject([
            "kind": "block", "at": await device.engine.nowMs, "account_id": ID16.random().uuidString, "blocked": true,
        ], to: "ana")
        let gate = RowGate(holdOnCall: 2)
        await device.engine.setQueueRowBeforeHandle { await gate.pass() }
        await device.engine.setActive(true)
        try await eventually("held before the second row") { await gate.isHeld }
        #expect(await device.engine.pendingDelivered.isEmpty == false)
        #expect(await device.engine.pendingRead.isEmpty == false)

        // Only the switched device can act as Ben from here on.
        let anas = try #require(await device.engine.own?.device)
        try await benPhone.engine.closeForTest()
        await benPhone.probe.stop()

        await device.engine.setVisible(false, conversationID: conversation)
        try await device.engine.signOut()
        await device.engine.leavingTask?.value
        try await eventually("signed out") { await device.probe.account == .signedOut }

        #expect(await device.engine.pendingDelivered.isEmpty)
        #expect(await device.engine.pendingRead.isEmpty)

        try await device.engine.signInForDevelopment(name: "ben")
        try await eventually("ben ready") { await device.probe.account.isReady }
        let benToken = try #require(await device.engine.token)
        // The shared DM must be in Ben's store, or receipts that survive the switch would have
        // nowhere to go and the test would prove nothing.
        let benConversation = try await device.engine.openConversation(withAccount: anaID)
        #expect(benConversation == conversation)
        #expect(await device.engine.pendingDelivered.isEmpty)
        #expect(await device.engine.pendingRead.isEmpty)

        await device.engine.setQueueRowBeforeHandle(nil)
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
            // What Ben's phones tell each other about themselves is no receipt: those go to Ana's.
            $0.authorization == benAuth && ($0.isBundle(for: anas) || $0.path.hasSuffix("/read"))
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

        // Without the `device_list` announcement, Ana does not know Carla's new device when its
        // envelope arrives.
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

        let devicesPath = "/v1/accounts/\(carlaID)/devices"
        await server.holdAnswers(devicesPath)
        let drain = Task { await device.engine.drainQueue() }
        try await eventually("ana's device-list fetch is in flight") {
            await server.answersWaiting(devicesPath) == 1
        }
        await server.stopHoldingAnswers(devicesPath)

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

        // So her first batch runs from `drainQueue`, under the gate.
        try await device.engine.closeForTest()
        await server.dropStreams()

        let first = ID16.random(), second = ID16.random()
        let now = await device.engine.nowMs
        await server.inject([
            "kind": "block", "at": now, "account_id": first.uuidString, "blocked": true,
        ], to: "ana")

        let gate = RowGate(holdOnCall: 1)
        await device.engine.setQueueRowBeforeHandle { await gate.pass() }
        let drain = Task { await device.engine.drainQueue() }
        try await eventually("first batch held before handle") { await gate.isHeld }

        // `expecting: nil`, as `readStream` calls `process`.
        let blockData = try JSONSerialization.data(withJSONObject: [
            "kind": "block", "q": 2, "at": now, "account_id": second.uuidString, "blocked": true,
        ])
        let blockRow = try Wire.decode(Wire.QueueRow.self, from: blockData)
        let gateBefore = await device.engine.processGate
        let streamBatch = Task { await device.engine.process([blockRow], resets: 0) }
        try await eventually("stream batch queued behind the first") {
            await device.engine.processGate != gateBefore
        }

        try await device.engine.signOut()
        await device.engine.leavingTask?.value
        try await eventually("signed out") { await device.probe.account == .signedOut }

        try await device.engine.signInForDevelopment(name: "ben")
        try await device.engine.setHandle("ben")
        try await eventually("ben ready") { await device.probe.account.isReady }

        let benStore = try #require(await device.engine.store)
        #expect(try await benStore.read { db in try String.fetchAll(db, sql: "SELECT account_id FROM block") }.isEmpty)
        #expect(await device.engine.committedQueue() == 0)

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

        // With Ana viewing, her next received message gathers both a delivered and a read receipt.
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

        // After its committing write, before the receipts are collected.
        let gate = RowGate(holdOnCall: 1)
        await device.engine.setApplyAfterWrite { await gate.pass() }
        _ = await benPhone.send("hello", in: conversation)
        try await eventually("ana's applyBody suspended after write") { await gate.isHeld }
        try await eventually("ben's message is sent") {
            await benPhone.item("hello", in: conversation)?.delivery ?? .sending >= .sent
        }
        await device.engine.setApplyAfterWrite(nil)

        // Only the switched device can act as Ben from here on.
        let anas = try #require(await device.engine.own?.device)
        try await benPhone.engine.closeForTest()
        await benPhone.probe.stop()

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
            // What Ben's phones tell each other about themselves is no receipt: those go to Ana's.
            $0.authorization == benAuth && ($0.isBundle(for: anas) || $0.path.hasSuffix("/read"))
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

        // So both queued rows stay for `drainQueue` to fetch.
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

        await server.expireSessions(of: "ana")
        _ = try? await device.engine.banRule()
        try await eventually("sign in again") { await device.probe.account == .signInAgain }
        #expect(await device.engine.token == nil)
        #expect(await device.engine.currentSessionKey.generation > generationBefore)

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
        // The reopened engine must then fetch Carla's device list in `chain(of:)`.
        try await firstStore.write { db in
            try db.execute(sql: "UPDATE contact SET trust_record = NULL, device_list = NULL WHERE account_id = ?", arguments: [carlaID])
            try db.execute(sql: "DELETE FROM contact_list WHERE contact_id = (SELECT id FROM contact WHERE account_id = ?)", arguments: [carlaID])
        }
        await ana.engine.closeStore()
        await ana.probe.stop()

        let reopened = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: anaSecrets, directory: directory)
        try await eventually("ana reopened") { await reopened.probe.account.isReady }

        await server.injectCommit(conversationUUID, commit: signedCommit, to: "ana")
        let devicesPath = "/v1/accounts/\(carlaID)/devices"
        await server.hold(devicesPath)
        let drain = Task { await reopened.engine.drainQueue() }
        try await eventually("ana's chain lookup is waiting on carla's devices") {
            await server.waitingCount(devicesPath) == 1
        }

        // A returning device reuses its store and starts `queue_committed` at 0. With `/v1/queue`
        // held, its own stream does not move the cursor.
        await server.expireSessions(of: "ana")
        await server.hold("/v1/queue")
        try await reopened.engine.signInForDevelopment(name: "ana")
        try await eventually("ana re-enrolled") { await reopened.probe.account.isReady }

        let returnedStore = try #require(await reopened.engine.store)
        #expect(await reopened.engine.committedQueue() == 0)

        // The stale `handleCommit` then reaches the write for an unverifiable conversation, unless
        // it checks `batchIsStale` again.
        try await returnedStore.write { db in
            try db.execute(
                sql: "UPDATE conversation SET state = ? WHERE server_id = ?",
                arguments: [StoredConversationState.unverifiable.rawValue, conversation]
            )
        }

        // The fetch gets a 401 under the expired token, so `chain(of:)` returns nil.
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

        // No conversation exists yet, so no upload starts.
        try await within("ana setProfile") {
            try await device.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: Self.drainTestPhoto(red: 0.9)))
        }
        #expect(await !device.engine.photoUploading)

        // Accepted already, so Carla's group arrives active and its commit starts
        // `runPhotoUploads()` inside Ana's queue batch.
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
        #expect(await !device.engine.photoUploading)
        #expect(await device.engine.photoUploadQueue.isEmpty)
        let benToken = try #require(await device.engine.token)
        let benAuth = "Bearer \(benToken)"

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

        // Carla's first device is then in her list's history, but not in the current list.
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

        try await within("ana loadPins") { _ = await device.engine.loadPins([carlaID]) }
        let historyPath = "/v1/accounts/\(carlaID.uuidString)/devices/history"
        await server.hold(historyPath, of: "ana")
        let anaFetch = Task { await device.engine.learnEarlierDevices([(account: carlaID, device: carla1Device)]) }
        try await eventually("ana's list-history fetch is in flight") {
            await server.waitingCount(historyPath) == 1
        }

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

        // A DM commit signed by Carla's first device, so `chain(of:)` must fetch her list history.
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

        // Ben must fetch with his own token, not wait for Ana's.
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

        // Its message row id stays in Ana's `cardImageLoads`.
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

        // Ben's fresh store gives this message the same row id.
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

        // The first row adds `anaConv` to `touched`.
        let gate = RowGate(holdOnCall: 2)
        try await within("set queueRowBeforeHandle") {
            await device.engine.setQueueRowBeforeHandle { await gate.pass() }
        }
        let drain = Task { await device.engine.drainQueue() }
        try await eventually("held before the second row") { await gate.isHeld }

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

        // The write is inside the database's writer queue, so the sign-in must wait for it at the
        // store's barrier.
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

        let preRetireValue = try await newStore.read { db in try db.engineValue("test.pre_retire") }
        let messagePresent = try await newStore.read { db in
            try Int64.fetchOne(db, sql: "SELECT count(*) FROM message WHERE body = 'before-resignin'") ?? 0
        }
        #expect(preRetireValue == Data("committed".utf8))
        #expect(messagePresent == 1)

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

        try await within("ana signIn") { try await device.engine.signInForDevelopment(name: "ana") }
        await server.holdAnswers("/v1/account/handle", of: "ana", true)
        let anaHandle = Task { try? await device.engine.setHandle("ana") }
        try await eventually("ana's handle answer is held") {
            await server.answersWaiting("/v1/account/handle") == 1
        }
        await server.stopHoldingAnswers("/v1/account/handle")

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

        try await within("ana signIn") { try await device.engine.signInForDevelopment(name: "ana") }
        let gate = RowGate(holdOnCall: 1)
        try await within("set enrollAfterStoreWrite") {
            await device.engine.setEnrollAfterStoreWrite { await gate.pass() }
        }
        let anaEnroll = Task { try? await device.engine.setHandle("ana") }
        try await eventually("ana enrollment paused after first store write") { await gate.isHeld }
        try await within("clear enrollAfterStoreWrite") { await device.engine.setEnrollAfterStoreWrite(nil) }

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

        // Ana does not hold Carla's pin, so her snapshot pass suspends inside `chain(of:)`.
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

        let devicesPath = "GET /v1/accounts/\(carlaID.uuidString)/devices"
        await server.hold(devicesPath, of: "ana")
        let anaPass = Task { await device.engine.backgroundRefresh() }
        try await eventually("ana's snapshot pass is held on transport") {
            let waiting = await server.waitingCount(devicesPath) == 1
            let writing = await device.engine.snapshotWriting
            return waiting && writing
        }

        try await within("ana signOut") { try await device.engine.signOut() }
        try await within("ana leaving") { _ = await device.engine.leavingTask?.value }
        try await eventually("signed out") { await device.probe.account == .signedOut }

        try await within("ben signIn") { try await device.engine.signInForDevelopment(name: "ben") }
        try await within("ben setHandle") { try await device.engine.setHandle("ben") }
        try await eventually("ben ready") { await device.probe.account.isReady }
        let benID = try #require(await device.engine.own?.account)
        let benDevice = try #require(await device.engine.own?.device)

        // Ana's pass still holds the engine-wide writer.
        try await within("ben backgroundRefresh") { await device.engine.backgroundRefresh() }
        #expect(await device.engine.snapshotWriting)
        #expect(!FileManager.default.fileExists(atPath: files.trustSnapshot.path))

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

    /// The sign-in revokes the old session's store lease and deletes its staging folder.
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

private actor DrainRecordingTransport: MessagesTransport {
    struct Entry: Sendable {
        let method: String
        let path: String
        let authorization: String?
        let body: Data?

        func isBundle(for device: ID16) -> Bool {
            let bundle = body.flatMap { try? Wire.decode(Wire.BundleRequest.self, from: $0) }
            return bundle?.envelopes.contains { $0.deviceID == device } == true
        }
    }

    let inner: FakeServer
    private(set) var entries: [Entry] = []

    init(_ inner: FakeServer) { self.inner = inner }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        entries.append(Entry(
            method: request.httpMethod ?? "GET",
            path: request.url?.path ?? "",
            authorization: request.value(forHTTPHeaderField: "Authorization"),
            body: request.httpBody
        ))
        return try await inner.data(for: request)
    }

    func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
        try await inner.stream(for: request)
    }
}

private actor DrainBatchStaleFlag {
    private(set) var value = false
    func mark() { value = true }
}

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

    func upload(_ request: URLRequest, fromFile file: URL, silence: TimeInterval?, progress: @escaping @Sendable (Double) -> Void) async throws -> HTTPURLResponse {
        if !captured {
            captured = true
            heldProgress = progress
            uploadHeld = true
            if !released {
                await withCheckedContinuation { continuation = $0 }
            }
            try Task.checkCancellation()
        }
        return try await inner.upload(request, fromFile: file, silence: silence, progress: progress)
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
        case .transfer(_, let messageID, _), .load(let messageID, _, _):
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
