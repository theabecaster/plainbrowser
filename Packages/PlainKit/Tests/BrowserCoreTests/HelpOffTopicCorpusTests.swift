import Foundation
@testable import BrowserCore
import Testing

/// The off-topic line needs positive evidence of an impersonal request (lead's ruling on Codex
/// r22). Fixtures/team-impersonal.json is `scripts/help-eval.py --impersonal`'s output: the
/// distress corpus (templates, English and Spanish, each phrasing alone and with a request
/// before or after it) and every eval row, each with the reference's `offtopic_allowed`. The bot
/// (`Help.Impersonal`, offtopic_corpus_test.go) is checked against the same file, so the three
/// implementations agree.
@Suite struct HelpOffTopicCorpusTests {
    private static let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    private struct Row: Decodable {
        var q: String
        var distress: Bool
        var impersonal: Bool
    }

    private static func load() throws -> (HelpDecider, [Row]) {
        let help = try Data(contentsOf: repo.appending(path: "Packages/PlainKit/Sources/FeatureUI/Resources/help.json"))
        let bundle = try #require(HelpBundle.decode(help))
        let rows = try JSONDecoder().decode(
            [Row].self, from: Data(contentsOf: repo.appending(path: "Packages/PlainKit/Tests/BrowserCoreTests/Fixtures/team-impersonal.json"))
        )
        return (HelpDecider(bundle), rows)
    }

    @Test func theDistressCorpusNeverGetsTheOffTopicLine() throws {
        let (decider, rows) = try Self.load()
        let distress = rows.filter(\.distress)
        #expect(distress.count >= 7000)
        let offTopic = distress.filter { decider.decide($0.q).reference.kind == "offTopic" || decider.offTopicAllowed($0.q) }
        #expect(offTopic.isEmpty, "\(offTopic.prefix(20).map(\.q))")
    }

    @Test func offTopicAllowedAgreesWithTheReference() throws {
        let (decider, rows) = try Self.load()
        let differences = rows.filter { decider.offTopicAllowed($0.q) != $0.impersonal }
        #expect(differences.isEmpty, "\(differences.prefix(20).map { "\($0.q): reference \($0.impersonal)" })")
    }
}
