import Foundation
@testable import MessagesCore
import Testing

/// Plain Team's answers in a report (docs/messages-moderation.md §5.1, team-report).
@Suite struct ReportedAnswerTests {
    @Test func aShownAnswerCarriesItsWordsAndNothingElse() throws {
        let answer = ReportedAnswer(id: "a", text: "Open\u{202E} Favorites.\nThen Add.", ai: false, shownAt: Date(), evidence: nil)
        #expect(answer.text == "Open Favorites.\nThen Add.", "what the sheet shows is what goes")
        let body = try #require(JSONSerialization.jsonObject(with: answer.shownBody) as? [String: Any])
        #expect(Set(body.keys) == ["t", "v", "text", "ai"])
        #expect(body["t"] as? String == "team_shown" && body["v"] as? Int == 1)
        #expect(body["text"] as? String == answer.text && body["ai"] as? Bool == false)
    }

    /// The bounds of an answer Plain Team sends (`TeamAnswer.parse`), so the server takes it.
    @Test func aLongLineIsShownAndSentAtAnAnswersLimit() {
        #expect(ReportedAnswer(id: "a", text: String(repeating: "x", count: 1001), ai: true, shownAt: Date(), evidence: nil).text.count == 1000)
        #expect(ReportedAnswer(id: "a", text: String(repeating: "x", count: 1000), ai: true, shownAt: Date(), evidence: nil).text.count == 1000)
    }

    /// Never the label of an envelope: neither can pass as the other.
    @Test func aShownAnswerIsSignedUnderItsOwnLabel() {
        let header = Data([1, 2, 3])
        #expect(ReportedAnswer.signedBytes(header: header) == Data([14]) + Data("plain.shown.v1".utf8) + header)
        #expect(ReportedAnswer.signedBytes(header: header) != Envelope.signedBytes(header: header))
    }

    private struct Entry: Codable, Equatable {
        var date: Date
        var text: String
        var evidence: Data?
    }

    private struct Log: Codable, Equatable {
        var entries: [Entry]
        var notice: Int
    }

    /// The 30 days of any message's evidence, also for a chat never opened again: the words stay,
    /// the envelope goes.
    @Test func envelopesLeaveTheLogAfterThirtyDays() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-evidence-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "log.json")
        let now = Date(timeIntervalSinceReferenceDate: 900_000_000.123)
        let day: TimeInterval = 24 * 3600
        let old = Entry(date: now - 30 * day, text: "old", evidence: Data("old envelope".utf8))
        let young = Entry(date: now - 30 * day + 1, text: "young", evidence: Data("young envelope".utf8))
        let store = TeamLogStore()
        let lease = await store.open(file).lease
        await store.write(Log(entries: [old, young], notice: 2), to: file, lease: lease)
        func read() throws -> Log { try JSONDecoder().decode(Log.self, from: Data(contentsOf: file)) }

        await store.expireEvidence(file, account: store.account, now: now)
        #expect(try read().entries == [old, young], "an open chat drops its own as it saves")
        await store.release(file, lease: lease)
        await store.expireEvidence(file, account: store.account - 1, now: now)
        #expect(try read().entries == [old, young], "never for an account that left")
        await store.expireEvidence(file, account: store.account, now: now)
        var stripped = old
        stripped.evidence = nil
        #expect(try read() == Log(entries: [stripped, young], notice: 2))
        // Nothing to drop: the file is not written again.
        #expect(TeamLogEvidence.expired(in: try Data(contentsOf: file), now: now) == nil)
        // A delete takes the envelope with the log.
        await store.erase(file)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
}
