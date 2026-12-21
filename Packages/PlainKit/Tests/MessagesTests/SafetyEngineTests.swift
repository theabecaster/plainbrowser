import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// Reports on the scripted server (moderation §5.2, §12; review package 4): when a report goes,
/// when it waits, and when it is dropped.
@Suite struct SafetyEngineTests {
    /// Ana writes to Ben; Ben's copy of it, ready to report.
    private func received(_ pair: Pair) async throws -> (message: MessageItem, ana: String) {
        _ = await pair.ana.send("spam", in: pair.conversation)
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation) == ["spam"] }
        let message = try #require(await pair.ben.item("spam", in: pair.conversation))
        return (message, await pair.ana.accountID)
    }

    private func report(_ pair: Pair, _ message: MessageItem, _ ana: String) async throws -> Bool {
        try await pair.ben.engine.report(
            conversationID: pair.conversation, category: 1, note: "", reportedAccountIDs: [ana], chosenMessageIDs: [message.id],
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
        let (message, ana) = try await received(pair)
        await pair.server.fail("/v1/reports", times: 1)
        #expect(try await report(pair, message, ana) == false)
        #expect(try await queuedReports(pair.ben) == 1)
        await pair.server.dropStreams()
        try await eventually("sent on reconnect") { await pair.server.count("POST /v1/reports") == 2 }
        try await eventually("gone from the outbox") { (try? await queuedReports(pair.ben)) == 0 }
        await pair.stop()
    }

    /// Over the daily limit from the sheet: the sheet says it did not go, so it is not kept to go
    /// later.
    @Test func aRateLimitedReportFromTheSheetIsNotKept() async throws {
        let pair = try await Pair.make()
        let (message, ana) = try await received(pair)
        await pair.server.refuse("/v1/reports", times: 1, status: 429, code: "rate_limited")
        await #expect {
            _ = try await report(pair, message, ana)
        } throws: { error in
            guard let error = error as? MessagesError, case .rateLimited = error else { return false }
            return true
        }
        #expect(try await queuedReports(pair.ben) == 0)
        await pair.server.dropStreams()
        try await eventually("reconnected") { await pair.ben.probe.connection == .connected }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await pair.server.count("POST /v1/reports") == 1)
        await pair.stop()
    }

    /// Someone's reaction can be reported (App Review 1.2, ugc-report-block): Ben keeps Ana's
    /// signed reaction, and the report sends it, its emoji the content, as a chosen item.
    @Test func aReactionIsReportedByItsOwnEnvelope() async throws {
        let pair = try await Pair.make()
        _ = await pair.ben.send("my message", in: pair.conversation)
        try await eventually("Ana has it") { await pair.ana.texts(in: pair.conversation) == ["my message"] }
        let onAna = try #require(await pair.ana.item("my message", in: pair.conversation))
        try await pair.ana.engine.react(emoji: "🖕", messageID: onAna.id, conversationID: pair.conversation)
        let ana = await pair.ana.accountID, ben = await pair.ben.accountID
        let mine = try #require(await pair.ben.item("my message", in: pair.conversation))
        let id = ReportedReactionID.make(messageID: mine.id, authorID: ben, reactorID: ana, emoji: "🖕")
        let parts = try #require(ReportedReactionID.parse(id))
        try await eventually("Ben keeps Ana's reaction for a report") {
            await pair.ben.engine.reportableReaction(parts, conversationID: pair.conversation) != nil
        }
        // Another emoji than the one shown, or Ben's own reaction: nothing to report.
        let other = try #require(ReportedReactionID.parse(ReportedReactionID.make(messageID: mine.id, authorID: ben, reactorID: ana, emoji: "👍")))
        #expect(await pair.ben.engine.reportableReaction(other, conversationID: pair.conversation) == nil)
        let own = try #require(ReportedReactionID.parse(ReportedReactionID.make(messageID: mine.id, authorID: ben, reactorID: ben, emoji: "🖕")))
        #expect(await pair.ben.engine.reportableReaction(own, conversationID: pair.conversation) == nil)
        // Held on the device first (the network fails once), so its items can be read.
        await pair.server.fail("/v1/reports", times: 1)
        let sent = try await pair.ben.engine.report(
            conversationID: pair.conversation, category: 1, note: "", reportedAccountIDs: [ana],
            chosenMessageIDs: [id], contextMessageIDs: [], seenThroughSeq: nil
        )
        #expect(sent == false)
        let store = try #require(await pair.ben.engine.store)
        let bytes = try #require(try await store.read { db in try Data.fetchOne(db, sql: "SELECT request FROM report_outbox") })
        let request = try Wire.decode(Wire.ReportRequest.self, from: bytes)
        #expect(request.items.count == 1)
        let item = try #require(request.items.first)
        #expect(item.role == .chosen)
        guard case .reaction(let target, _, let emoji, let remove) = try Body.parse(item.body.data) else {
            Issue.record("the chosen item is not a reaction")
            return await pair.stop()
        }
        #expect(emoji == "🖕" && !remove && target.uuidString == mine.id.lowercased())
        await pair.stop()
    }
}
