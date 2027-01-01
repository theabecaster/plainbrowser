import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// An acknowledgement above the server's head: the queue began again below this phone's place
/// (docs/messages-api.md §6).
@Suite(.serialized) struct AckAheadTests {
    private static let ack = "POST /v1/queue/ack"

    /// The stream stays open, and the server numbers its rows from a lower place again.
    @Test func whatTheServerNumberedAgainIsRead() async throws {
        let pair = try await Pair.make(), server = pair.server, ben = pair.ben
        let device = try #require(await ben.engine.own?.device)
        for text in ["one", "two"] { _ = await pair.ana.send(text, in: pair.conversation) }
        try await eventually("acknowledged") {
            let texts = await ben.texts(in: pair.conversation), queued = await server.queuedRows(of: device)
            return texts == ["one", "two"] && queued == 0
        }
        // Refused as the server would: this phone's place is ahead of the new numbers.
        await server.hold(Self.ack, of: "ben")
        _ = await pair.ana.send("three", in: pair.conversation)
        try await eventually("three's acknowledgement is on its way") { await server.waitingCount(Self.ack) == 1 }
        await server.takeBackQueue(of: device, by: .max)
        let streams = await server.streamConnects
        await server.release(Self.ack)
        // The server's old stream passes over what it numbers below its place, unlike the fake one.
        try await eventually("a new stream", seconds: 10) { await server.streamConnects == streams + 1 }
        #expect(await ben.engine.committedQueue() == 0)
        for text in ["four", "five"] { _ = await pair.ana.send(text, in: pair.conversation) }
        try await eventually("all are here", seconds: 10) { await ben.texts(in: pair.conversation) == ["one", "two", "three", "four", "five"] }
        try await eventually("acknowledged in the new numbers", seconds: 10) { await server.queuedRows(of: device) == 0 }
        await pair.stop()
    }

    /// A server that refuses every place is not asked in a circle.
    @Test func aServerThatRefusesEveryPlaceIsReadOnce() async throws {
        let pair = try await Pair.make(), server = pair.server, ben = pair.ben
        _ = await pair.ana.send("one", in: pair.conversation)
        try await eventually("here") {
            let texts = await ben.texts(in: pair.conversation), queued = await server.queuedEnvelopes("ben")
            return texts == ["one"] && queued == 0
        }
        await server.refuse(Self.ack, times: 1_000, status: 400, code: "ack_ahead", forAccount: "ben")
        let pages = await server.requests(forAccount: "ben").filter { $0 == "GET /v1/queue" }.count
        _ = await pair.ana.send("two", in: pair.conversation)
        try await eventually("two is here") { await ben.texts(in: pair.conversation) == ["one", "two"] }
        try await eventually("read again") { await server.requests(forAccount: "ben").filter { $0 == "GET /v1/queue" }.count > pages }
        // Nothing may happen meanwhile: room for a circle.
        try await Task.sleep(for: .seconds(1))
        #expect(await server.requests(forAccount: "ben").filter { $0 == "GET /v1/queue" }.count <= pages + 3)
        #expect(await server.requests(forAccount: "ben").filter { $0 == Self.ack }.count < 10)
        await pair.stop()
    }
}
