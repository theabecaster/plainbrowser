import Foundation

// Layer 1's decision (design §4.3): what the chat says to one message, from the help on the
// phone, with no model. The order is fixed: danger first, then "tell Abe", then small talk, then
// a request for something Plain does not do (never for a problem), then the search. Mirrored by
// scripts/help-eval.py `decide(phone=True)`, whose docstring lists every step.
//
// The phone never gives the off-topic line ("I only know Plain"): only Plain Team's bot does,
// from its one rule (lead, after Codex r28). The phone decides alone only when the question may
// not leave it (AI answers off, no consent, a failed call), and there a request it cannot help
// with is not sure, with Send to Abe: wrong toward a person who may be in distress is the worse
// error, and one copy of the rule cannot drift from another.

/// What the chat answers.
public enum HelpDecision: Sendable, Equatable {
    /// The fixed safety line, nothing else (§11).
    case safety
    /// The person asked for Abe: the report card at once.
    case passOn
    /// A fixed small-talk line (`thanks`, `hello`, `who`, `person`, `bot`, `privacy`, `rough`).
    case smalltalk(HelpLine)
    /// A clear match: the article's answer and its place.
    case answer(article: Int)
    /// A likely match: the `mightBe` line and the article.
    case mightBe(article: Int)
    /// Two close matches: one short question naming both, each with its card.
    case clarify(first: Int, second: Int)
    /// A problem with an article that explains it: the article, then the `stillWrong` line.
    case problemArticle(article: Int)
    /// A problem with no article: the `sorry` line and the report card.
    case problem
    /// Some words match, none well, or a request Plain does not do: the `notSure` line with a
    /// quiet report card.
    case notSure

    /// The decision as scripts/help-eval.py names it (`kind`, and the line where it has one), so
    /// the two can be compared row for row.
    public var reference: (kind: String, line: String?) {
        switch self {
        case .safety: ("safety", "safety")
        case .passOn: ("passOn", "passOn")
        case .smalltalk(let line): ("smalltalk", line.rawValue)
        case .answer: ("answer", nil)
        case .problemArticle: ("answer", "stillWrong")
        case .mightBe: ("mightBe", "mightBe")
        case .clarify: ("clarify", "which")
        case .problem: ("report", "sorry")
        case .notSure: ("notSure", "notSure")
        }
    }

    /// The articles the decision names, in order.
    public var articles: [Int] {
        switch self {
        case .answer(let a), .mightBe(let a), .problemArticle(let a): [a]
        case .clarify(let a, let b): [a, b]
        default: []
        }
    }
}

public struct HelpDecider: Sendable {
    public let bundle: HelpBundle
    public let index: HelpIndex
    /// Phrase lists by group, English first then Spanish, each phrase folded.
    private let phrases: [String: [[String]]]

    /// The small-talk groups, in the order they are tried. Mirrors `SMALLTALK_ORDER`.
    public static let smalltalkOrder: [HelpLine] = [.person, .bot, .privacy, .who, .rough, .thanks, .hello]

    public init(_ bundle: HelpBundle) {
        // Articles this build does not have (`since` above it) never answer; the builder already
        // drops them, this keeps a hand-made bundle honest.
        var bundle = bundle
        if bundle.build > 0 { bundle.articles = bundle.articles.filter { $0.since <= bundle.build } }
        self.bundle = bundle
        index = HelpIndex(bundle)
        var groups: [String: [[String]]] = [:]
        for lang in ["en", "es"] {
            for (group, list) in bundle.phrases[lang] ?? [:] { groups[group, default: []] += list.map(HelpText.words) }
        }
        phrases = groups
    }

    private func has(_ words: [String], _ group: String) -> Bool {
        (phrases[group] ?? []).contains { HelpText.contains(words, phrase: $0) }
    }

    /// One message in, one decision out: `decide` in scripts/help-eval.py, step for step.
    public func decide(_ message: String) -> HelpDecision {
        let words = HelpText.words(message)
        if has(words, "safety") { return .safety }
        // A question about Send to Abe itself is answered from the help: a pass-on phrase inside
        // one does not count, any other pass-on phrase in the message still does.
        if has(HelpText.masked(words, of: phrases["passOnAbout"] ?? []), "passOn") { return .passOn }
        // A problem is never small talk or a request: "hi, it won't load" is a problem.
        let problem = has(words, "problem")
        // A danger or distress word ("kill", "pega", "bridge") keeps a message from small talk.
        // Help questions that use the words ("kill the app") still get the search.
        let danger = has(words, "dangerWords")
        if !problem {
            for line in Self.smalltalkOrder where !danger {
                let group = phrases[line.rawValue] ?? []
                guard group.contains(where: { HelpText.contains(words, phrase: $0) }) else { continue }
                // Small talk only when what is left is a few filler words, none the help knows:
                // "hi, tabs disappeared" is a question.
                let outside = HelpText.outside(words, of: group)
                let substantive = outside.contains {
                    !HelpText.stopWords.contains($0) && !FixedChoices.helpSmalltalkFiller.contains($0) && index.knows($0)
                }
                if outside.count <= FixedChoices.helpSmalltalkExtraWords, !substantive { return .smalltalk(line) }
            }
            // A request Plain does not do, or for someone's personal data: not sure, never the
            // search (the off-topic line is the bot's alone).
            let offTopic = phrases["offTopic"] ?? []
            if offTopic.contains(where: { HelpText.contains(words, phrase: $0) }) || HelpText.asksOtherData(message, words: words) {
                return .notSure
            }
        }
        let ranked = index.scores(message)
        let top = ranked.first?.score ?? 0
        let second = ranked.count > 1 ? ranked[1].score : 0
        let clear = top >= FixedChoices.helpClearScore && top - second >= FixedChoices.helpClearLead * top
        if problem {
            // Only an article on how something that looks broken works, or on what Plain doesn't
            // do, answers a problem: a how-to ("Share", "AutoFill") is never the fix.
            let fixes = clear && FixedChoices.helpProblemKinds.contains(bundle.articles[ranked[0].article].kind)
            return fixes ? .problemArticle(article: ranked[0].article) : .problem
        }
        // The question is one an article names, word for word, and no other article does.
        let asked = ranked.filter(\.isAsked)
        if asked.count == 1 { return .answer(article: asked[0].article) }
        // A feature Plain lacks, close to one it has ("save passwords" near AutoFill): ask which,
        // never claim the feature.
        if let first = ranked.first, bundle.articles[first.article].kind != .absent,
           let absent = ranked.first(where: { bundle.articles[$0.article].kind == .absent }),
           absent.score >= FixedChoices.helpLikelyScore, absent.score >= FixedChoices.helpAbsentRatio * top {
            return .clarify(first: first.article, second: absent.article)
        }
        if clear { return .answer(article: ranked[0].article) }
        if top >= FixedChoices.helpLikelyScore, second >= FixedChoices.helpLikelyScore, second >= FixedChoices.helpCloseRatio * top {
            return .clarify(first: ranked[0].article, second: ranked[1].article)
        }
        if top >= FixedChoices.helpLikelyScore { return .mightBe(article: ranked[0].article) }
        // Nothing matched, not even the help's words: not sure. The off-topic line needs the
        // positive evidence above ("Utterly distraught" is never "I only know Plain").
        return .notSure
    }
}
