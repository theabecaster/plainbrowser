import BrowserCore
import Foundation
import Testing

/// Reporting a summary: the query rule, the URL rule and the body, against the fixture the
/// server's Go tests read too (docs/messages-fixtures/ai-reports.json).
@Suite struct AIReportTests {
    private static let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    private struct Fixture: Decodable {
        struct Cut: Decodable {
            let name: String
            let query: String
            let copy: String
        }

        struct URLCase: Decodable {
            let url: String
            let sent: String?
        }

        let query_cut: [Cut]
        let urls: [URLCase]
    }

    private static func fixture() throws -> Fixture {
        let data = try Data(contentsOf: repo.appendingPathComponent("docs/messages-fixtures/ai-reports.json"))
        return try JSONDecoder().decode(Fixture.self, from: data)
    }

    @Test func queryCopyMatchesTheSharedTable() throws {
        let cases = try Self.fixture().query_cut
        #expect(cases.count >= 10)
        for c in cases {
            let copy = AIReport.queryCopy(c.query)
            #expect(copy == c.copy, "\(c.name)")
            #expect(copy.utf8.count <= FixedChoices.aiReportQueryBytes, "\(c.name)")
        }
    }

    /// Every cut ends on a character: dropping the "…" leaves a prefix of the trimmed query's
    /// characters, never a split scalar or cluster.
    @Test func cutNeverSplitsACharacter() {
        let pieces = ["a", "é", "中", "😀", "🇫🇷", "👨‍👩‍👧", "e\u{301}", "🏳️‍🌈", "ﷺ"]
        for length in 500...530 {
            for piece in pieces {
                var text = String(repeating: "x", count: length % 7)
                while text.utf8.count < length { text += piece }
                let copy = AIReport.cut(text, limit: 512)
                #expect(copy.utf8.count <= 512)
                if text.utf8.count <= 512 {
                    #expect(copy == text)
                } else {
                    #expect(copy.hasSuffix("…"))
                    let kept = copy.dropLast()
                    #expect(text.hasPrefix(kept))
                    #expect(Array(text).starts(with: Array(kept)), "a cluster was split for \(piece) at \(length)")
                    // The longest such prefix: one more character would pass 509 bytes.
                    let chars = Array(text)
                    let keptCount = Array(kept).count
                    #expect(keptCount < chars.count)
                    if keptCount < chars.count { #expect(kept.utf8.count + String(chars[keptCount]).utf8.count > 509) }
                }
            }
        }
    }

    @Test func urlRuleMatchesTheSharedTable() throws {
        for c in try Self.fixture().urls {
            #expect(AIReport.sanitizedURL(c.url) == c.sent, "\(c.url.prefix(60))")
        }
    }

    @Test func answerIsTheShownTextWithoutCitations() {
        let draft = SummaryDraft(title: "ignored", sections: [
            .init(heading: "What to look for", points: [.init(text: "Deep lugs grip. ", sources: [1, 2]), .init(text: "Fit matters.", sources: [2])]),
            .init(heading: "", points: [.init(text: "No heading here.", sources: [])]),
        ])
        #expect(AIReport.answerText(draft) == "What to look for\n• Deep lugs grip.\n• Fit matters.\n\n• No heading here.")
    }

    @Test func onlyAFinishedSummaryCanBeReported() {
        let draft = SummaryDraft(title: "", sections: [.init(heading: "", points: [.init(text: "A point.", sources: [1])])])
        let page = SummarySubject.page(title: "T", url: URL(string: "https://user:pw@Example.com/a?b#c")!)
        #expect(AIReport(progress: SummaryProgress(subject: page, stage: .writing, draft: draft)) == nil)
        #expect(AIReport(progress: SummaryProgress(subject: page, stage: .failed(.busy), draft: draft)) == nil)
        #expect(AIReport(progress: SummaryProgress(subject: page, stage: .done)) == nil, "no answer")
        let report = AIReport(progress: SummaryProgress(subject: page, stage: .done, draft: draft))
        #expect(report == AIReport(subject: .page(url: "https://example.com/a"), answer: "• A point."))

        let file = SummarySubject.page(title: "T", url: URL(string: "file:///tmp/a.html")!)
        #expect(AIReport(progress: SummaryProgress(subject: file, stage: .done, draft: draft))?.subject == .page(url: nil))
    }

    @Test func browseSendsTheCutQueryAndCitedSources() {
        let draft = SummaryDraft(title: "", sections: [.init(heading: "", points: [.init(text: "A point.", sources: [1])])])
        var sources = (1...7).map { SummarySource(url: URL(string: "https://s\($0).example/p?q=\($0)")!, title: "S", state: .read, number: 8 - $0) }
        sources.append(SummarySource(url: URL(string: "https://skipped.example/")!, title: "S", state: .skipped))
        sources.append(SummarySource(url: URL(string: "ftp://f.example/")!, title: "F", state: .read, number: 9))
        let query = "  " + String(repeating: "a", count: 600) + " "
        let progress = SummaryProgress(subject: .search(query), stage: .done, sources: sources, draft: draft)
        guard case .search(let copy, let sent)? = AIReport(progress: progress)?.subject else {
            Issue.record("no report")
            return
        }
        #expect(copy == String(repeating: "a", count: 509) + "…")
        // Citation order, the URL rule, at most five; the skipped one was never cited.
        #expect(sent == ["https://s7.example/p", "https://s6.example/p", "https://s5.example/p", "https://s4.example/p", "https://s3.example/p"])
    }

    @Test func bodyHasExactlyTheFeaturesMembers() throws {
        let id = UUID(uuidString: "019af0c2-3b4a-7cde-8f01-23456789abcd")!
        let date = Date(timeIntervalSince1970: 1_796_745_600.7)
        let page = AIReport(subject: .page(url: "https://example.com/article"), answer: "• A.")
        let p = page.body(id: id, reason: .wrong, model: "apple-intelligence 27.2", createdAt: date)
        #expect(Set(p.keys) == ["report_id", "feature", "reason", "answer", "model", "platform", "created_at", "page_url"])
        #expect(p["report_id"] as? String == "019af0c2-3b4a-7cde-8f01-23456789abcd")
        #expect(p["feature"] as? String == "summarize")
        #expect(p["reason"] as? Int == 1)
        #expect(p["platform"] as? String == "ios")
        #expect(p["created_at"] as? Int64 == 1_796_745_600)
        #expect(AIReport(subject: .page(url: nil), answer: "x").body(id: id, reason: .other, model: "m", createdAt: date)["page_url"] as? String == "")

        let search = AIReport(subject: .search(query: "q", sources: []), answer: "• A.")
        let s = search.body(id: id, reason: .harmful, model: "m", createdAt: date)
        #expect(Set(s.keys) == ["report_id", "feature", "reason", "answer", "model", "platform", "created_at", "query", "sources"])
        #expect(s["feature"] as? String == "browse")
        #expect(s["reason"] as? Int == 3)
        #expect((s["sources"] as? [String]) == [])
        #expect(try JSONSerialization.data(withJSONObject: s).isEmpty == false)
    }
}
