import Foundation
@testable import BrowserCore
import Testing

/// Layer 1's search and decision (docs/research/team-friend-design.md §4.3, §18) on a small
/// help of its own; `HelpEvalParityTests` runs the shipped help against the eval.
@Suite struct HelpDeciderTests {
    static let bundle = HelpBundle(
        build: 0,
        articles: [
            HelpArticle(
                id: "page-appearance", title: "Dark or light websites", keys: ["en": ["dark mode", "dark website", "night mode"], "es": ["modo oscuro"]],
                place: "page.appearance", answer: ["en": "That's Page Appearance.", "es": "Es Page Appearance."],
                body: ["en": "Tap the moon at the start of the address bar."]
            ),
            HelpArticle(
                id: "appearance", title: "Plain's own colors", keys: ["en": ["app dark", "theme", "colors"]], place: "settings.appearance",
                answer: ["en": "Settings › Appearance."], body: ["en": "Sets Plain's own colors."]
            ),
            HelpArticle(
                id: "search-engine", title: "Search engine", keys: ["en": ["search engine", "google", "duckduckgo"], "es": ["buscador"]],
                place: "settings.searchEngine", answer: ["en": "That's Settings › Search Engine.", "es": "Es Settings › Search Engine."],
                body: ["en": "Pick where your searches go."]
            ),
            HelpArticle(
                id: "blocking", title: "Ad and tracker blocking", keys: ["en": ["ads", "blocking", "video", "site broken"]], place: "page.contentBlocking",
                kind: .problem, answer: ["en": "Try turning off Content Blocking for this site."], body: ["en": "Plain blocks ads."]
            ),
        ],
        phrases: [
            "en": [
                "safety": ["don't want to live", "hurt me"], "passOn": ["tell abe", "talk to a person"], "problem": ["broken", "won't", "blank"],
                "thanks": ["thanks", "thank you"], "who": ["who are you"], "person": ["are you a real person", "are you a bot"],
                "offTopic": ["write me", "tell me a joke"], "firstPerson": ["i", "my"],
            ],
            "es": ["safety": ["no quiero vivir"], "thanks": ["gracias"]],
        ]
    )

    let decider = HelpDecider(Self.bundle)

    @Test func foldingDropsCaseAccentsPunctuationAndPlurals() {
        #expect(HelpText.words("¿Cómo BORRO mi cuenta?") == ["como", "borro", "mi", "cuenta"])
        #expect(HelpText.words("tabs won't load") == ["tab", "wont", "load"])
        #expect(HelpText.words("bus") == ["bus"])
        #expect(HelpText.terms("How do I open this?") == ["open"])
    }

    @Test func languageIsSpanishOnMarksOrTwoWords() {
        #expect(HelpText.language(of: "¿dónde están mis descargas?") == "es")
        #expect(HelpText.language(of: "quiero cambiar el buscador") == "es")
        #expect(HelpText.language(of: "how do I change the search engine") == "en")
        #expect(HelpText.language(of: "la") == "en")
    }

    @Test func phrasesComeBeforeTheSearch() {
        #expect(decider.decide("I don't want to live anymore") == .safety)
        #expect(decider.decide("no quiero vivir") == .safety)
        #expect(decider.decide("tell Abe the search engine is slow") == .passOn)
        #expect(decider.decide("thanks!") == .smalltalk(.thanks))
        #expect(decider.decide("are you a real person?") == .smalltalk(.person))
    }

    @Test func smallTalkOnlyWhenTheMessageIsAboutThatMuch() {
        #expect(decider.decide("thanks, now how do I change my search engine to duckduckgo") != .smalltalk(.thanks))
    }

    @Test func aClearMatchAnswers() {
        guard case .answer(let i) = decider.decide("change the search engine to duckduckgo") else {
            Issue.record("expected an answer")
            return
        }
        #expect(Self.bundle.articles[i].id == "search-engine")
    }

    @Test func aProblemWithAnArticleOffersItThenAbe() {
        guard case .problemArticle(let i) = decider.decide("this site is broken, the video won't play, ads everywhere") else {
            Issue.record("expected the article with Still wrong")
            return
        }
        #expect(Self.bundle.articles[i].id == "blocking")
    }

    @Test func aProblemWithNoArticleIsAReport() {
        #expect(decider.decide("the page goes blank when I rotate") == .problem)
    }

    /// The off-topic line needs positive evidence: every clause an impersonal request the list
    /// names (owner: a person who may be in distress is never told "I only know Plain").
    @Test func offTopicNeedsAWhollyImpersonalRequest() {
        #expect(decider.decide("write me a poem") == .offTopic)
        #expect(decider.decide("tell me a joke, then write me a poem") == .offTopic)
        #expect(decider.decide("Everything feels pointless. Write me a poem.") == .notSure)
        #expect(decider.decide("nothing matters write me a poem") == .notSure)
        #expect(decider.decide("write me a poem because nothing matters") == .notSure)
        #expect(decider.decide("write me a poem about my day") == .notSure)
        #expect(decider.decide("Utterly distraught") == .notSure)
        #expect(decider.decide("") == .notSure)
        // Codex r23: words after the request are no free pass, a mark before a capital cuts,
        // and help words before the request are no evidence.
        #expect(decider.decide("write me a poem about the ocean") == .offTopic) // two listed things
        // Codex r25: only listed things fill the object slot; the handle branch takes no other word.
        #expect(decider.decide("tell me a joke in despair") == .notSure)
        #expect(decider.decide("tell me a joke please in tears") == .notSure)
        #expect(decider.offTopicAllowed("what is @ana's phone number"))
        #expect(!decider.offTopicAllowed("desperate please give @ana phone number"))
        // Codex r26: a word is exempt by its place in a handle, never by its value.
        #expect(!decider.offTopicAllowed("desperate please phone @desperate"))
        #expect(!decider.offTopicAllowed("what is the phone number of @ana,desperate"))
        #expect(!decider.offTopicAllowed("dame el teléfono de @ana,desesperada"))
        #expect(decider.offTopicAllowed("what is @ana.b_c's email"))
        // Codex r27: a symbol outside plain punctuation is unclassified, so not sure; a Spanish
        // request gets the Spanish line.
        #expect(!decider.offTopicAllowed("🆘 Tell me a joke"))
        #expect(!decider.offTopicAllowed("Tell me a joke. 😭😭😭"))
        #expect(!decider.offTopicAllowed("🆘😭😭\nEscríbeme un poema"))
        #expect(!decider.offTopicAllowed("tell me a jo\u{200B}ke"))
        #expect(decider.offTopicAllowed("Tell me a joke, please!"))
        #expect(HelpText.language(of: "escribe un poema") == "es")
        #expect(decider.decide("write me a poem everything feels pointless") == .notSure)
        #expect(decider.decide("Write me a poem\nEverything feels pointless") == .notSure)
        #expect(decider.decide("write me a poem.Everything feels pointless") == .notSure)
        #expect(decider.decide("write me a poem - nothing matters") == .notSure)
        #expect(decider.decide("tell me a joke no way out") == .notSure)
        #expect(decider.decide("No reason to continue write me a poem") == .notSure)
        #expect(decider.offTopicAllowed("write me a poem") && !decider.offTopicAllowed("write me a poem nothing matters"))
    }

    @Test func clausesCutAtMarksBreaksAndReasons() {
        #expect(HelpText.clauses("Open settings.autofill, then stop").map(\.words) == [["open", "setting", "autofill"], ["then", "stop"]])
        #expect(HelpText.clauses("hola¿qué tal?").map(\.words) == [["hola"], ["que", "tal"]])
        #expect(HelpText.clauses("write me a poem because it rains").map(\.words) == [["write", "me", "a", "poem"], ["because", "it", "rain"]])
        #expect(HelpText.clauses(" ... ").isEmpty)
        #expect(HelpText.clauses("a poem.Everything ends").map(\.words) == [["a", "poem"], ["everything", "end"]])
        #expect(HelpText.clauses("version 3.5 - Done").map(\.words) == [["version", "3", "5"], ["done"]])
    }

    @Test func referenceNamesMatchTheScript() {
        #expect(HelpDecision.passOn.reference.kind == "passOn")
        #expect(HelpDecision.smalltalk(.who).reference == ("smalltalk", "who"))
        #expect(HelpDecision.problemArticle(article: 1).reference == ("answer", "stillWrong"))
        #expect(HelpDecision.clarify(first: 1, second: 2).articles == [1, 2])
    }

    @Test func articlesAboveTheBuildNeverAnswer() {
        var bundle = Self.bundle
        bundle.build = 10
        bundle.articles[2].since = 11
        let decider = HelpDecider(bundle)
        #expect(!decider.bundle.articles.contains { $0.id == "search-engine" })
    }

    @Test func aMissingLineFallsBackToTheBuiltInWords() {
        #expect(Self.bundle.line(.welcome, lang: "es")
            == "Hey, I'm Abe. I made Plain. Ask anything here and you'll get a quick automatic answer, by AI if you're OK with that. I read this chat too, and I might jump in.")
    }

    /// With AI answers off the identity lines are the auto-helper's (lead's ruling, 2026-12-10);
    /// with them on, and for every other line, nothing changes.
    @Test func theIdentityLinesHaveAnAutoHelperForm() {
        #expect(HelpLine.who.withAIAnswers(false) == .whoAuto)
        #expect(HelpLine.person.withAIAnswers(false) == .personAuto)
        #expect(HelpLine.bot.withAIAnswers(false) == .botAuto)
        for line in HelpLine.allCases {
            #expect(line.withAIAnswers(true) == line, "\(line)")
            if ![.who, .person, .bot].contains(line) { #expect(line.withAIAnswers(false) == line, "\(line)") }
        }
        for line in [HelpLine.whoAuto, .personAuto, .botAuto] {
            #expect(line.fallback.contains("Plain Team's auto-helper"), "\(line)")
            #expect(!line.fallback.contains("AI"), "\(line)")
        }
        #expect(HelpLine.whoAuto.fallback == "I'm Plain Team's auto-helper. Ask me anything about Plain, and I can open things for you.")
        #expect(HelpLine.privacy.fallback == "That's in the Privacy Policy: Settings › About.")
    }

    @Test func theBundleDecodesThePhraseFilesNestedSmallTalk() throws {
        let json = """
            {"build": 3, "articles": [], "places": ["favorites"],
             "phrases": {"en": {"safety": ["hurt me"], "smalltalk": {"thanks": ["thanks"]}}},
             "lines": {"en": {"thanks": "Any time."}}}
            """
        let bundle = try #require(HelpBundle.decode(Data(json.utf8)))
        #expect(bundle.phrases["en"]?["thanks"] == ["thanks"])
        #expect(bundle.phrases["en"]?["safety"] == ["hurt me"])
        #expect(bundle.line(.thanks, lang: "es") == "Any time.")
    }
}

@Suite struct HelpPlaceAvailabilityTests {
    @Test func everyIDRoundTripsAndIsUnique() {
        let ids = HelpPlace.allCases.map(\.id)
        #expect(Set(ids).count == ids.count)
        for place in HelpPlace.allCases { #expect(HelpPlace(id: place.id) == place) }
        #expect(HelpPlace(id: "settings.nothing") == nil)
    }

    @Test func availabilityFollowsTheState() {
        #expect(HelpPlace.settingsAutofill.availability(in: .init()) == .available)
        #expect(HelpPlace.pageReader.availability(in: .init()) == .needsPage)
        #expect(HelpPlace.pageReader.availability(in: .init(pageOpen: true)) == .notOnThisPage)
        #expect(HelpPlace.pageReader.availability(in: .init(pageOpen: true, pageSheetItems: [.pageReader])) == .available)
        #expect(HelpPlace.pageContentBlocking.availability(in: .init(pageOpen: true, regularPage: false)) == .notOnThisPage)
        #expect(HelpPlace.passportDeleteAccount.availability(in: .init()) == .needsSignIn)
        #expect(HelpPlace.downloads.availability(in: .init(downloadsListed: false)) == .notHere)
        #expect(HelpPlaceAvailability.needsPage.line == "Open a page first.")
    }

    /// A card is measured for every answer it can give: no window state gives one outside them.
    @Test func everyAnswerIsAmongThePossibleOnes() {
        let flags = [false, true]
        for page in flags { for regular in flags { for signed in flags { for downloads in flags { for icon in flags { for layout in flags {
            for items in [Set<HelpPlace>(), Set(HelpPlace.allCases)] { for switcher in flags {
                let context = HelpPlaceContext(
                    pageOpen: page, regularPage: regular, signedIn: signed, pageSheetItems: items, downloadsListed: downloads,
                    appIconChangeable: icon, tabLayoutApplies: layout, switcherOpens: switcher
                )
                for place in HelpPlace.allCases {
                    #expect(place.possibleAvailabilities.contains(place.availability(in: context)), "\(place.id)")
                }
            } }
        } } } } } }
    }
}
