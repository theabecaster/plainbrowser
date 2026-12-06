import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// Reports on the scripted server (moderation §5.2, §12; review package 4): when a report goes,
/// when it waits, and when it is dropped.
@Suite struct SafetyEngineTests {
    /// Ben writes to Ana; Ana's copy of it, ready to report.
    private func received(_ pair: Pair) async throws -> (message: MessageItem, ben: String) {
        _ = await pair.ben.send("spam", in: pair.conversation)
        try await eventually("Ana has it") { await pair.ana.texts(in: pair.conversation) == ["spam"] }
        let message = try #require(await pair.ana.item("spam", in: pair.conversation))
        return (message, await pair.ben.accountID)
    }

    private func report(_ pair: Pair, _ message: MessageItem, _ ben: String) async throws -> Bool {
        try await pair.ana.engine.report(
            conversationID: pair.conversation, category: 1, note: "", reportedAccountIDs: [ben], chosenMessageIDs: [message.id],
            contextMessageIDs: [], seenThroughSeq: nil
        )
    }

    private func queuedReports(_ device: TestDevice) async throws -> Int {
        let store = try #require(await device.engine.store)
        return try await store.read { db in try Row.fetchAll(db, sql: "SELECT report_id FROM report_outbox").count }
    }

    /// A report made while the network is down goes once the stream is back, not at the next
    /// launch.
    @Test func aQueuedReportGoesWhenTheStreamComesBack() async throws {
        let pair = try await Pair.make()
        let (message, ben) = try await received(pair)
        await pair.server.fail("/v1/reports", times: 1)
        #expect(try await report(pair, message, ben) == false)
        #expect(try await queuedReports(pair.ana) == 1)
        await pair.server.dropStreams()
        try await eventually("sent on reconnect") { await pair.server.count("POST /v1/reports") == 2 }
        try await eventually("gone from the outbox") { (try? await queuedReports(pair.ana)) == 0 }
        await pair.stop()
    }

    /// Over the daily limit from the sheet: the sheet says it did not go, so it is not kept to go
    /// later.
    @Test func aRateLimitedReportFromTheSheetIsNotKept() async throws {
        let pair = try await Pair.make()
        let (message, ben) = try await received(pair)
        await pair.server.refuse("/v1/reports", times: 1, status: 429, code: "rate_limited")
        await #expect {
            _ = try await report(pair, message, ben)
        } throws: { error in
            guard let error = error as? MessagesError, case .rateLimited = error else { return false }
            return true
        }
        #expect(try await queuedReports(pair.ana) == 0)
        await pair.server.dropStreams()
        try await eventually("reconnected") { await pair.ana.probe.connection == .connected }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await pair.server.count("POST /v1/reports") == 1)
        await pair.stop()
    }
}
