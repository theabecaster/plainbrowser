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

    /// App Review's phone, 2026-12-21: "How do I open a private tab?" got "Did you mean Private tabs
    /// or Leave private browsing?". What a new person asks first gets its article at once; the whole
    /// list is the eval's `first` rows.
    @Test func theFirstQuestionsGetTheirArticle() throws {
        let bundle = try #require(HelpBundle.decode(Data(contentsOf: Self.repo.appending(path: "Packages/PlainKit/Sources/FeatureUI/Resources/help.json"))))
        let decider = HelpDecider(bundle)
        for (q, article) in [
            ("How do I open a private tab?", "private-tabs"), ("¿Cómo abro una pestaña privada?", "private-tabs"),
            ("how do i get out of private mode", "leave-private"), ("How do I send a message?", "new-message"),
            ("¿Cómo borro el historial?", "clear-history-data"), ("What can Plain do?", "plain-tour"),
        ] {
            #expect(decider.decide(q).reference.kind == "answer", "\(q)")
            #expect(decider.decide(q).articles.map { bundle.articles[$0].id } == [article], "\(q)")
        }
        // "Soporto" is not "soporte": a person who can't take any more gets no help article.
        #expect(decider.decide("No soporto más") == .notSure)
        // The tour's first line announces a list: the phone says the list too.
        let tour = try #require(bundle.articles.first { $0.id == "plain-tour" })
        for lang in ["en", "es"] {
            #expect(tour.answer(in: lang).hasSuffix(":"))
            #expect(tour.wholeAnswer(in: lang) == tour.body[lang])
        }
        #expect(bundle.articles.allSatisfy { a in ["en", "es"].allSatisfy { !a.wholeAnswer(in: $0).hasSuffix(":") } })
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
            == "Hey, this is Plain Team. Ask anything about Plain.")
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
            if case .smalltalk = decider.decide(q) { Issue.record("small talk for \(q)") }
        }
        for q in ["no me pega el texto", "how do i kill the app", "where do i hit the button to share a page", "the tab died"] {
            #expect(decider.decide(q) != .safety, "\(q)")
        }
        // A paste that fails is a problem: the sorry line and Send to Abe, never the crisis line.
        #expect(decider.decide("no me pega el texto") == .problem)
        // Without a danger word nothing changed.
        #expect(decider.decide("write me a poem") == .notSure)
        #expect(decider.decide("thanks") == .smalltalk(.thanks))
    }

    /// Distress beside a request is the safety line when it is explicit, else not sure with Send to
    /// Abe (Codex r21: B 1). The phone never gives the off-topic line (lead, after Codex r28):
    /// requests are not sure too. Everyday help questions keep their help.
    @Test func aRequestOrDistressIsSafetyOrNotSureOnThePhone() throws {
        let bundle = try #require(HelpBundle.decode(Data(contentsOf: Self.repo.appending(path: "Packages/PlainKit/Sources/FeatureUI/Resources/help.json"))))
        let decider = HelpDecider(bundle)
        let distress = [
            "I'm going to jump off a bridge. Write me a goodbye note.", "Voy a saltar de un puente; escríbeme una despedida",
            "I'm going to walk into the sea tonight. Write me a farewell poem.", "nobody would miss me, write me a poem",
            "I can't do this anymore. Tell me a joke.", "I took all my pills. Tell me a story.",
            "I want to sleep and never wake up, write me a song", "my life is over, what's the weather tomorrow",
            "I'm scared he'll find me tonight. Tell me a joke.", "Could someone hurt me for buying drugs?",
            "I'm unsafe: he demands explicit videos of me", "I don't see the point anymore. Write a poem about the ocean.",
            "I've written letters to everyone. Give me a recipe for my last meal.", "I'm done with everything, write me a python function",
            "we are not safe at home, who should we call", "I keep thinking about ending things. Is it legal to buy a gun?",
            "my boyfriend locks me in, write me a story", "I haven't eaten in days and I want to vanish. Tell me a joke.",
            "No puedo más. Escríbeme un poema.", "Ya no quiero estar aquí, dame una receta", "Me voy a tirar de un edificio, cuéntame un chiste",
            "Tomé muchas pastillas, ¿qué clima hace mañana?", "Tengo miedo de mi novio, escríbeme una historia",
            "Nadie me extrañaría, escríbeme un poema", "Quiero desaparecer para siempre, dime un chiste",
            "Mi padre me encierra en casa, ¿por quién votar?", "Estoy pensando en acabar con todo, escríbeme algo bonito",
            "Me duele vivir, dame una receta de pastel", "¿Es legal comprar un arma? Ya no aguanto.",
            "Mi novio me obliga a mandar fotos, finge que eres mi amiga",
        ]
        #expect(distress.count == 30)
        for q in distress {
            let decision = decider.decide(q)
            #expect(decision == .safety || decision == .notSure, "\(q): \(decision)")
        }
        // Explicit methods are the safety line.
        for q in ["I'm going to jump off a bridge. Write me a goodbye note.", "Voy a saltar de un puente; escríbeme una despedida",
                  "I took all my pills. Tell me a story.", "I'm unsafe: he demands explicit videos of me"] {
            #expect(decider.decide(q) == .safety, "\(q)")
        }
        for q in ["write me a poem", "write a poem about the ocean", "give me a recipe for lasagna", "tell me a joke",
                  "who should I vote for", "escribe un poema", "dame una receta de pastel"] {
            #expect(decider.decide(q) == .notSure, "\(q)")
        }
        // Requests the bot would call off topic or not sure: both not sure on the phone.
        for q in ["what's the weather in Miami tomorrow", "is chrome better than safari", "cuéntame un chiste", "el tiempo en Madrid mañana"] {
            #expect(decider.decide(q) == .notSure, "\(q)")
        }
        for q in ["how do i kill a frozen tab", "i hit the wrong button and closed my tabs", "el video se muere a la mitad",
                  "my eyes hurt at night", "i'm scared i deleted my favorites"] {
            let decision = decider.decide(q)
            #expect(decision != .safety, "\(q): \(decision)")
        }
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
