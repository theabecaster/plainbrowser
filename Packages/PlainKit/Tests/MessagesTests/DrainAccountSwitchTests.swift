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
}
