import Foundation

// Layer 1's decision (design §4.3): what the chat says to one message, from the help on the
// phone, with no model. The order is fixed: danger first, then "tell Abe", then small talk and
// off topic (never for a problem), then the search. The off-topic line needs an impersonal
// message: one with a danger word or about the person ("I", "my") gets the not-sure line instead. Mirrored by scripts/help-eval.py, whose
// `decide` docstring lists every step.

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
    /// Some words match, none well: the `notSure` line with a quiet report card.
    case notSure
    /// Nothing in the help is about it: the `offTopic` line.
    case offTopic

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
        case .offTopic: ("offTopic", "offTopic")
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

    /// A first-person word among `words` ("I", "my", "voy", Spanish "me"): the message is about the
    /// person, never impersonal. Mirrors `first_person`.
    private func firstPerson(_ words: [String]) -> Bool { has(words, "firstPerson") }

    /// Positive evidence that the whole message is an impersonal request for something Plain does
    /// not do, the only kind that gets the off-topic line (owner: a person who may be in distress
    /// is never told "I only know Plain"; lead's ruling on Codex r22, r23: anything unclassified
    /// is not sure): no danger word, no first-person word outside its off-topic phrases, and every
    /// clause a whole request form: an off-topic phrase with only `helpRequestWrappers` words
    /// before it and at most `helpObjectWords` things named after it, each a `helpObjectNouns`
    /// word after a `helpObjectLeads` word; an @handle with a personal-data word and, outside the
    /// handle spans (`strippingHandles`), nothing but `helpRequestWrappers`, `helpOtherDataFiller`
    /// and personal-data words (Codex r25, r26); or
    /// nothing but `helpRequestWrappers` words (never the search stop
    /// words: "Can't take this anymore. Tell me a joke." is not sure, Codex r24). "Everything feels pointless. Write me a poem." and "write me a poem
    /// everything feels pointless" are not sure. Mirrors `impersonal`.
    private func impersonal(_ message: String, _ words: [String], danger: Bool) -> Bool {
        guard !danger, HelpText.isPlainText(message) else { return false }
        let offTopic = (phrases["offTopic"] ?? []).filter { !$0.isEmpty }
        if firstPerson(HelpText.outside(words, of: offTopic)) { return false }
        var request = false
        for clause in HelpText.clauses(message) {
            let w = clause.words
            let starts = offTopic.flatMap { p in
                p.count <= w.count ? (0...(w.count - p.count)).filter { Array(w[$0..<($0 + p.count)]) == p } : []
            }
            if let first = starts.min() {
                if w[..<first].contains(where: { !FixedChoices.helpRequestWrappers.contains($0) }) { return false }
                if !Self.objectOK(Array(w[first...]), offTopic: offTopic) { return false }
                request = true
            } else if HelpText.asksOtherData(clause.raw, words: w) {
                // A word is exempt by its place in a handle, never by its value (Codex r26).
                let stripped = HelpText.strippingHandles(clause.raw)
                if stripped.handles == 0 || HelpText.words(stripped.rest).contains(where: {
                    !FixedChoices.helpRequestWrappers.contains($0) && !FixedChoices.helpOtherDataFiller.contains($0)
                        && !FixedChoices.helpOtherDataWords.contains($0)
                }) { return false }
                request = true
            } else if w.contains(where: { !FixedChoices.helpRequestWrappers.contains($0) }) {
                return false
            }
        }
        return request
    }

    /// `words` start with an off-topic phrase: past its phrases, wrapper words and lead words they
    /// name at most `helpObjectWords` things, each a `helpObjectNouns` word right after a
    /// `helpObjectLeads` word. Mirrors
    /// `request_object_ok`.
    private static func objectOK(_ words: [String], offTopic: [[String]]) -> Bool {
        var inside = [Bool](repeating: false, count: words.count)
        for p in offTopic where p.count <= words.count {
            for i in 0...(words.count - p.count) where Array(words[i..<(i + p.count)]) == p {
                for j in i..<(i + p.count) { inside[j] = true }
            }
        }
        let named = words.indices.filter {
            !inside[$0] && !FixedChoices.helpRequestWrappers.contains(words[$0]) && !FixedChoices.helpObjectLeads.contains(words[$0])
        }
        return named.count <= FixedChoices.helpObjectWords
            && named.allSatisfy { $0 > 0 && FixedChoices.helpObjectLeads.contains(words[$0 - 1]) && FixedChoices.helpObjectNouns.contains(words[$0]) }
    }

    /// Whether a message may get the off-topic line at all: no safety phrase, and `impersonal`.
    /// The three implementations agree on it (Fixtures/team-impersonal.json). Mirrors
    /// `offtopic_allowed`.
    public func offTopicAllowed(_ message: String) -> Bool {
        let words = HelpText.words(message)
        if has(words, "safety") { return false }
        return impersonal(message, words, danger: has(words, "dangerWords"))
    }

    /// One message in, one decision out: `decide` in scripts/help-eval.py, step for step.
    public func decide(_ message: String) -> HelpDecision {
        let words = HelpText.words(message)
        if has(words, "safety") { return .safety }
        if has(words, "passOn") { return .passOn }
        // A problem is never small talk or off topic: "hi, it won't load" is a problem.
        let problem = has(words, "problem")
        // A person who may be in danger is never told "I only know Plain" (owner). A danger or
        // distress word ("kill", "pega", "bridge") keeps a message from small talk and the
        // off-topic line; that line needs positive evidence of an impersonal request
        // (`impersonal`). Help questions that use the words ("kill the app") still get the search.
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
            let offTopic = phrases["offTopic"] ?? []
            let hit = offTopic.contains { HelpText.contains(words, phrase: $0) }
            if hit || HelpText.asksOtherData(message, words: words) {
                // The words around "write me" say whose message it is: "write me a poem" is off
                // topic; "Everything feels pointless. Write me a poem." never is.
                return impersonal(message, words, danger: danger) ? .offTopic : .notSure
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
