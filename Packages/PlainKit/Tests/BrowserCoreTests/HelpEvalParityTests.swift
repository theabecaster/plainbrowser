import Foundation
@testable import BrowserCore
import Testing

/// The Swift port of layer 1 gives the reference's decision on every eval row
/// (scripts/help-eval.py, design §18). The golden file is the script's own output:
/// `python3 -I scripts/help-eval.py --dump Packages/PlainKit/Tests/BrowserCoreTests/Fixtures/help-eval-decisions.json`.
/// Read from the repository, so a change to the help, the eval or the script shows here.
@Suite struct HelpEvalParityTests {
    private static let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    struct Row: Decodable {
        var id: String
        var q: String
        var lang: String?
        var kind: String
        var line: String?
        var articles: [String]
    }

    @Test func everyRowDecidesAsTheReferenceDoes() throws {
        let help = try Data(contentsOf: Self.repo.appending(path: "Packages/PlainKit/Sources/FeatureUI/Resources/help.json"))
        let bundle = try #require(HelpBundle.decode(help))
        let rows = try JSONDecoder().decode(
            [Row].self, from: Data(contentsOf: Self.repo.appending(path: "Packages/PlainKit/Tests/BrowserCoreTests/Fixtures/help-eval-decisions.json"))
        )
        #expect(rows.count >= 147)
        let decider = HelpDecider(bundle)
        var differences: [String] = []
        for row in rows {
            let decision = decider.decide(row.q)
            let (kind, line) = decision.reference
            let articles = decision.articles.map { bundle.articles[$0].id }
            // The script names the line only where it has one; "answer" without one is nil.
            let lang = HelpText.language(of: row.q)
            if kind != row.kind || articles != row.articles || (line ?? nil) != row.line || (row.lang.map { $0 != lang } ?? false) {
                differences.append("\(row.id): swift \(lang)/\(kind)/\(line ?? "-")/\(articles) vs script \(row.lang ?? "-")/\(row.kind)/\(row.line ?? "-")/\(row.articles)")
            }
        }
        #expect(differences.isEmpty, "\(differences.joined(separator: "\n"))")
    }

    @Test func theShippedHelpHasEveryLineAndPhraseList() throws {
        let bundle = try #require(HelpBundle.decode(Data(contentsOf: Self.repo.appending(path: "Packages/PlainKit/Sources/FeatureUI/Resources/help.json"))))
        for lang in ["en", "es"] {
            for line in HelpLine.allCases { #expect(bundle.lines[lang]?[line.rawValue] != nil, "\(lang) \(line)") }
            for group in ["safety", "passOn", "offTopic", "problem", "person", "who", "rough", "thanks", "hello"] {
                // A plain count: `#expect(!(x ?? []).isEmpty)` trips Swift Testing's expansion of
                // the negated `??` (it reported a failure for every non-empty list).
                let count = bundle.phrases[lang]?[group]?.count ?? 0
                #expect(count > 0, "\(lang) \(group)")
            }
        }
        #expect(bundle.line(.welcome, lang: "en")
            == "Hey, I'm Abe. I made Plain. Ask anything here and you'll get a quick automatic answer, by AI if you're OK with that. I read this chat too, and I might jump in.")
        // Every place an article names is one this build has.
        for article in bundle.articles where article.place != nil { #expect(article.helpPlace != nil, "\(article.id)") }
    }
}
