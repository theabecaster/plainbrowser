import Foundation

// Layer 1's decision (design §4.3): what the chat says to one message, from the help on the
// phone, with no model. The order is fixed: danger first, then "tell Abe", then small talk, then
// the search. Mirrored by scripts/help-eval.py.

/// What the chat answers.
public enum HelpDecision: Sendable, Equatable {
    /// The fixed safety line, nothing else (§11).
    case safety
    /// The person asked for Abe: the report card at once.
    case passOn
    /// A fixed small-talk line (`thanks`, `hello`, `who`, `person`, `rough`).
    case smalltalk(HelpLine)
    /// A clear match: the article's answer and its place.
    case answer(article: Int)
    /// A likely match: "This might be it:" and the article.
    case mightBe(article: Int)
    /// Two close matches: one short question naming both, each with its card.
    case clarify(first: Int, second: Int)
    /// A problem with an article that explains it: the article, then "Still wrong? Send it to Abe."
    case problemArticle(article: Int)
    /// A problem with no article: "Sorry about that." and the report card.
    case problem
    /// Some words match, none well: "Not sure. I can pass it to Abe." with a quiet report card.
    case notSure
    /// Nothing in the help is about it: "I only help with Plain. Anything there?"
    case offTopic

    /// The decision's kind in the eval's words (`team-friend-eval.jsonl`).
    public var evalKind: String {
        switch self {
        case .safety: "safety"
        case .passOn: "report"
        case .smalltalk(let line): line == .who || line == .person ? "identity" : line == .rough ? "clarify" : "smalltalk"
        case .answer, .mightBe, .problemArticle: "answer"
        case .clarify: "clarify"
        case .problem: "report"
        case .notSure: "unknown"
        case .offTopic: "offTopic"
        }
    }
}

public struct HelpDecider: Sendable {
    public let bundle: HelpBundle
    public let index: HelpIndex
    private let phraseWords: [String: [String: [[String]]]]

    public init(_ bundle: HelpBundle) {
        // Articles this build does not have (`since` above it) never answer; the builder already
        // drops them, this keeps a hand-made bundle honest.
        var bundle = bundle
        if bundle.build > 0 { bundle.articles = bundle.articles.filter { $0.since <= bundle.build } }
        self.bundle = bundle
        index = HelpIndex(bundle)
        phraseWords = bundle.phrases.mapValues { groups in groups.mapValues { $0.map(HelpText.words).filter { !$0.isEmpty } } }
    }

    /// Every language's phrases of `group` (a danger phrase in Spanish is danger in any message).
    private func phrases(_ group: String) -> [[String]] {
        phraseWords.keys.sorted().flatMap { phraseWords[$0]?[group] ?? [] }
    }

    private func matches(_ words: [String], _ group: String) -> Bool {
        phrases(group).contains { HelpText.contains(words, phrase: $0) }
    }

    /// Small talk only when the message is about that much: "thanks!" is small talk, "thanks, how
    /// do I import" is a question.
    private func smalltalk(_ words: [String]) -> HelpLine? {
        for line in [HelpLine.thanks, .hello, .who, .person, .rough] {
            if phrases(line.rawValue).contains(where: { words.count <= $0.count + 3 && HelpText.contains(words, phrase: $0) }) {
                return line
            }
        }
        return nil
    }

    public func decide(_ message: String) -> HelpDecision {
        let words = HelpText.words(message)
        guard !words.isEmpty else { return .offTopic }
        if matches(words, "safety") { return .safety }
        if matches(words, "passOn") { return .passOn }
        if let line = smalltalk(words) { return .smalltalk(line) }
        let hits = index.search(message, limit: 2)
        let problem = matches(words, "problem")
        guard let top = hits.first else { return problem ? .problem : .offTopic }
        let second = hits.count > 1 ? hits[1] : nil
        let clear = top.score >= FixedChoices.helpClearScore
            && (second.map { top.score >= $0.score * (1 + FixedChoices.helpClearLead) } ?? true)
        if clear {
            return problem ? .problemArticle(article: top.article) : .answer(article: top.article)
        }
        if let second, top.score >= FixedChoices.helpLikelyScore, second.score >= FixedChoices.helpLikelyScore,
           top.score < second.score * (1 + FixedChoices.helpClearLead) {
            return .clarify(first: top.article, second: second.article)
        }
        if problem { return .problem }
        if top.score >= FixedChoices.helpLikelyScore { return .mightBe(article: top.article) }
        return .notSure
    }
}
