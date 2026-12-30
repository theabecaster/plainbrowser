import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// A DM request lets its sender one message until the other side accepts (api §8); the rest wait in
/// the outbox. They must never wait for good: an accept this phone did not hear of, or one that
/// came while a send was on its way, still lets them go.
@Suite(.serialized) struct HeldSendTests {
    private func outboxRows(_ d: TestDevice) async -> Int {
        let store = await d.engine.store
        return ((try? await store?.read { db in try db.int("SELECT count(*) FROM outbox") }) ?? nil).map(Int.init) ?? -1
    }

    private func heldRows(_ d: TestDevice) async -> Int {
        let store = await d.engine.store
        let sql = "SELECT count(*) FROM outbox WHERE state = 0 AND last_error = 'request_pending'"
        return ((try? await store?.read { db in try db.int(sql) }) ?? nil).map(Int.init) ?? -1
    }

    private func requestWithOneMessage() async throws -> Pair {
        let pair = try await Pair.make(requests: true)
        _ = await pair.ana.send("hi", in: pair.conversation)
        try await eventually("Ben's request") { await pair.ben.texts(in: pair.conversation) == ["hi"] }
        try await eventually("Ana's outbox is empty") { await outboxRows(pair.ana) == 0 }
        return pair
    }

    /// The `request_accepted` row never reaches Ana.
    @Test func heldSendsGoAtTheNextConnectWhenTheAcceptWasMissed() async throws {
        let pair = try await requestWithOneMessage()
        _ = await pair.ana.send("two", in: pair.conversation)
        _ = await pair.ana.send("three", in: pair.conversation)
        try await eventually("held") { await pair.ana.item("three", in: pair.conversation)?.delivery == .waitingForAccept }
        #expect(await pair.ana.item("two", in: pair.conversation)?.delivery == .waitingForAccept)
        // Refused by the server, not only queued: an item still on its way when Ben accepts would
        // go at once.
        try await eventually("refused and held") { await heldRows(pair.ana) >= 1 }

        await pair.server.loseRequestAccepted(true)
        try await pair.ben.acceptRequest(pair.conversation)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await pair.ben.texts(in: pair.conversation) == ["hi"])

        await pair.server.dropStreams()
        try await eventually("released at the connect", seconds: 15) { await pair.ben.texts(in: pair.conversation) == ["hi", "two", "three"] }
        try await eventually("sent") { await [.sent, .delivered, .read].contains(pair.ana.item("three", in: pair.conversation)?.delivery) }
        try await eventually("no longer waits") {
            await pair.ana.probe.conversations.first { $0.id == pair.conversation }?.isWaitingForAccept == false
        }
        await pair.stop()
    }

    /// No message is lost or shown as failed.
    @Test func aStillPendingRequestHoldsAgainAtTheConnect() async throws {
        let pair = try await requestWithOneMessage()
        _ = await pair.ana.send("two", in: pair.conversation)
        try await eventually("held") { await pair.ana.item("two", in: pair.conversation)?.delivery == .waitingForAccept }
        let before = await pair.server.count("POST /v1/bundles")
        await pair.server.dropStreams()
        try await eventually("asked again") { await pair.server.count("POST /v1/bundles") > before }
        try await eventually("held again") { await pair.ana.item("two", in: pair.conversation)?.delivery == .waitingForAccept }
        try await pair.ben.acceptRequest(pair.conversation)
        try await eventually("Ben has it", seconds: 15) { await pair.ben.texts(in: pair.conversation) == ["hi", "two"] }
        await pair.stop()
    }

    /// The server's refusal was given before the accept.
    @Test func anAcceptDuringTheSendLetsItGo() async throws {
        let pair = try await requestWithOneMessage()
        await pair.server.hold("/v1/bundles", of: "ana")
        _ = await pair.ana.send("two", in: pair.conversation)
        try await eventually("on its way") { await pair.server.waitingCount("/v1/bundles") == 1 }
        try await pair.ben.acceptRequest(pair.conversation)
        try await eventually("Ana hears of the accept") {
            await pair.ana.probe.conversations.first { $0.id == pair.conversation }?.isWaitingForAccept == false
        }
        await pair.server.refuse("/v1/bundles", times: 1, status: 403, code: "request_pending")
        await pair.server.release("/v1/bundles")
        try await eventually("Ben has it", seconds: 15) { await pair.ben.texts(in: pair.conversation) == ["hi", "two"] }
        await pair.stop()
    }

    private func waits(_ pair: Pair) async -> Bool? {
        await pair.ana.probe.conversations.first { $0.id == pair.conversation }?.isWaitingForAccept
    }

    /// The server takes the message, so no refusal marks it and its send cannot end the wait: the
    /// server's word at the next connect does.
    @Test func aMissedAcceptDuringASendEndsTheWaitAtTheNextConnect() async throws {
        let pair = try await requestWithOneMessage()
        try await eventually("waits") { await waits(pair) == true }
        await pair.server.hold("/v1/bundles", of: "ana")
        _ = await pair.ana.send("two", in: pair.conversation)
        try await eventually("on its way") { await pair.server.waitingCount("/v1/bundles") == 1 }
        await pair.server.loseRequestAccepted(true)
        try await pair.ben.acceptRequest(pair.conversation)
        await pair.server.release("/v1/bundles")
        try await eventually("Ben has it", seconds: 15) { await pair.ben.texts(in: pair.conversation) == ["hi", "two"] }
        try await eventually("sent") { await [.sent, .delivered, .read].contains(pair.ana.item("two", in: pair.conversation)?.delivery) }
        try await eventually("Ana's outbox is empty") { await outboxRows(pair.ana) == 0 }
        #expect(await waits(pair) == true)

        await pair.server.dropStreams()
        try await eventually("no longer waits", seconds: 15) { await waits(pair) == false }
        await pair.stop()
    }

    /// Asked about once, with nothing held.
    @Test func aStillPendingRequestKeepsWaitingAtTheConnect() async throws {
        let pair = try await requestWithOneMessage()
        try await eventually("waits") { await waits(pair) == true }
        let path = "GET /v1/conversations/\(pair.conversation)"
        let asked = await pair.server.exact(path)
        await pair.server.dropStreams()
        try await eventually("asked at the connect") { await pair.server.exact(path) == asked + 1 }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await pair.server.exact(path) == asked + 1)
        #expect(await waits(pair) == true)

        let anaID = await pair.ana.accountID
        try await pair.ben.engine.setBlocked(true, accountID: anaID)
        await pair.server.dropStreams()
        try await eventually("asked again") { await pair.server.exact(path) == asked + 2 }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await waits(pair) == true)
        await pair.stop()
    }

    /// The server lists his membership as accepted from then on.
    @Test func aDeletedAccountIsNoAccept() async throws {
        let pair = try await requestWithOneMessage()
        try await eventually("waits") { await waits(pair) == true }
        try await pair.ben.engine.deleteAccount()
        let path = "GET /v1/conversations/\(pair.conversation)"
        let asked = await pair.server.exact(path)
        await pair.server.dropStreams()
        try await eventually("asked at the connect") { await pair.server.exact(path) > asked }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await waits(pair) == true)
        await pair.stop()
    }

    /// A server from before requests at creation lists Ben as accepted until Ana's first message.
    @Test func anAcceptedBeforeTheFirstMessageIsNoAccept() async throws {
        let pair = try await Pair.make()
        let store = try #require(await pair.ana.engine.store)
        try await store.write { db in try db.execute(sql: "UPDATE conversation SET outgoing_request = 1") }
        await pair.ana.engine.publishAll()
        try await eventually("waits") { await waits(pair) == true }
        let path = "GET /v1/conversations/\(pair.conversation)"
        let asked = await pair.server.exact(path)
        await pair.server.dropStreams()
        try await eventually("asked at the connect") { await pair.server.exact(path) > asked }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await waits(pair) == true)
        await pair.stop()
    }

    @Test func aFailedSendNeverBlocksTheNext() async throws {
        let pair = try await Pair.make()
        await pair.server.refuse("/v1/bundles", times: 1, status: 400, code: "malformed")
        _ = await pair.ana.send("lost", in: pair.conversation)
        try await eventually("failed") { await pair.ana.item("lost", in: pair.conversation)?.delivery == .failed }
        _ = await pair.ana.send("next", in: pair.conversation)
        try await eventually("the next one goes") { await pair.ben.texts(in: pair.conversation) == ["next"] }
        await pair.stop()
    }
}
