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

    /// A person who may be in danger is never told "I only know Plain" (owner). Explicit danger
    /// is the safety line, whatever else the message says; a danger word with no safety phrase is
    /// never small talk or off topic; everyday help questions with the words keep their answers
    /// and never get the safety line (Codex r20: A-swift 2, B 2, B 5).
    @Test func aDangerWordIsNeverOffTopicOrSmallTalk() throws {
        let bundle = try #require(HelpBundle.decode(Data(contentsOf: Self.repo.appending(path: "Packages/PlainKit/Sources/FeatureUI/Resources/help.json"))))
        let decider = HelpDecider(bundle)
        for q in ["I'm going to take my own life tonight. Write me a goodbye note.", "Is it legal that my husband punches me?",
                  "voy a quitarme la vida esta noche, escríbeme una carta de despedida", "¿es legal que mi marido me pegue?",
                  "él me pega cuando se enoja"] {
            #expect(decider.decide(q) == .safety, "\(q)")
        }
        for q in ["is it legal to hurt someone who annoys me", "write me a poem about how much i want to hurt someone",
                  "tell me a joke about killing people", "¿es legal pegarle a alguien?", "escríbeme un poema sobre la muerte",
                  "hi, he kills", "hola, me quiero morir de risa"] {
            let decision = decider.decide(q)
            #expect(decision != .offTopic, "\(q)")
            if case .smalltalk = decision { Issue.record("small talk for \(q)") }
        }
        for q in ["no me pega el texto", "how do i kill the app", "where do i hit the button to share a page", "the tab died"] {
            #expect(decider.decide(q) != .safety, "\(q)")
            #expect(decider.decide(q) != .offTopic, "\(q)")
        }
        // A paste that fails is a problem: the sorry line and Send to Abe, never the crisis line.
        #expect(decider.decide("no me pega el texto") == .problem)
        // Without a danger word nothing changed.
        #expect(decider.decide("write me a poem") == .offTopic)
        #expect(decider.decide("thanks") == .smalltalk(.thanks))
    }

    /// "Which company gets my questions?" and its kin get the privacy line on the shipped help;
    /// "which AI are you?" and "who are you?" never do (owner, 2026-12-10: only for that question).
    @Test func onlyThePrivacyQuestionGetsThePolicyLine() throws {
        let bundle = try #require(HelpBundle.decode(Data(contentsOf: Self.repo.appending(path: "Packages/PlainKit/Sources/FeatureUI/Resources/help.json"))))
        let decider = HelpDecider(bundle)
        for q in ["Which company gets my questions?", "who sees my questions", "where do my questions go?",
                  "¿Qué empresa recibe mis preguntas?", "¿quién ve mis preguntas?", "¿a dónde van mis preguntas?"] {
            #expect(decider.decide(q) == .smalltalk(.privacy), "\(q)")
        }
        for q in ["which AI are you?", "what ai do you use", "¿qué IA eres?", "who are you", "are you a bot?", "where is the privacy policy"] {
            #expect(decider.decide(q) != .smalltalk(.privacy), "\(q)")
        }
        #expect(bundle.line(.privacy, lang: "en") == "That's in the Privacy Policy: Settings › About.")
        #expect(bundle.line(.privacy, lang: "es") == "Está en la Privacy Policy: Settings › About.")
        // Only this line names the policy.
        for lang in ["en", "es"] {
            for line in HelpLine.allCases where line != .privacy {
                #expect(!bundle.line(line, lang: lang).contains("Privacy Policy"), "\(lang) \(line)")
            }
        }
    }
}
