import Foundation

// The help this build ships (`scripts/help-build.sh` → FeatureUI's `help.json`; design §5, §18).
// Plain values: decoded off the main thread once, then searched there too.

/// The whole help of one build.
public struct HelpBundle: Codable, Sendable, Equatable {
    public var build: Int
    public var articles: [HelpArticle]
    /// The catalog ids this build has (`HelpPlace`); an article's place outside it is dropped.
    public var places: [String]
    /// Phrase lists by language, then by group (`safety`, `passOn`, `problem`, `everyday`,
    /// `dangerWords` (single words that keep a message from small talk and off topic), and
    /// the small-talk groups `thanks`, `hello`, `who`, `person`, `bot`, `privacy`, `rough`).
    public var phrases: [String: [String: [String]]]
    /// The fixed lines by language, then by key (`HelpLine`).
    public var lines: [String: [String: String]]

    public init(build: Int, articles: [HelpArticle], places: [String] = [], phrases: [String: [String: [String]]] = [:],
                lines: [String: [String: String]] = [:]) {
        self.build = build
        self.articles = articles
        self.places = places
        self.phrases = phrases
        self.lines = lines
    }

    private enum CodingKeys: String, CodingKey { case build, articles, places, phrases, lines }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        build = try c.decodeIfPresent(Int.self, forKey: .build) ?? 0
        articles = try c.decode([HelpArticle].self, forKey: .articles)
        places = try c.decodeIfPresent([String].self, forKey: .places) ?? []
        // The phrase file groups small talk under `smalltalk`; flatten it to one level.
        if let raw = try c.decodeIfPresent([String: [String: PhraseGroup]].self, forKey: .phrases) {
            var out: [String: [String: [String]]] = [:]
            for (lang, groups) in raw {
                var flat: [String: [String]] = [:]
                for (name, group) in groups {
                    switch group {
                    case .list(let list): flat[name] = list
                    case .nested(let nested): for (inner, list) in nested { flat[inner] = list }
                    }
                }
                out[lang] = flat
            }
            phrases = out
        } else {
            phrases = [:]
        }
        lines = try c.decodeIfPresent([String: [String: String]].self, forKey: .lines) ?? [:]
    }

    private enum PhraseGroup: Decodable {
        case list([String])
        case nested([String: [String]])
        init(from decoder: any Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let list = try? c.decode([String].self) { self = .list(list) } else { self = .nested(try c.decode([String: [String]].self)) }
        }
    }

    /// The welcome in each language the help has it in (`lines.json`'s `welcome`).
    public var welcomes: [String: String] {
        lines.compactMapValues { $0[HelpLine.welcome.rawValue].flatMap { $0.isEmpty ? nil : $0 } }
    }

    /// A fixed line in `lang`, else English, else the built-in default (so a help file without
    /// lines still answers).
    public func line(_ key: HelpLine, lang: String) -> String {
        lines[lang]?[key.rawValue] ?? lines["en"]?[key.rawValue] ?? key.fallback
    }

    /// The bundle in the app (FeatureUI's resource); nil when it is missing or unreadable.
    public static func decode(_ data: Data) -> HelpBundle? {
        try? JSONDecoder().decode(HelpBundle.self, from: data)
    }
}

/// One article (§5.1).
public struct HelpArticle: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        /// How to do something.
        case howto
        /// Something Plain does not do, said plainly.
        case absent
        /// How something that looks broken works ("video won't play").
        case problem
        /// The privacy policy or terms in plain words.
        case privacy
        /// About Plain Team or Plain itself.
        case about
        /// A troubleshooting flow: a few checks, each with what its answers mean (Plain Team's AI
        /// walks it one step a turn; here it is an article like any other).
        case fix
    }

    public var id: String
    public var title: String
    /// The title by language (the "which" question names two articles in the person's words).
    public var titles: [String: String]
    public var keys: [String: [String]]
    /// Questions people ask that this article answers, by language: the search reads them.
    public var asks: [String: [String]]
    /// A catalog id (`HelpPlace`), or nil.
    public var place: String?
    public var kind: Kind
    public var since: Int
    public var answer: [String: String]
    public var body: [String: String]

    public init(id: String, title: String, keys: [String: [String]], asks: [String: [String]] = [:], place: String?, kind: Kind = .howto, since: Int = 0,
                answer: [String: String], body: [String: String]) {
        self.id = id
        self.title = title
        titles = ["en": title]
        self.keys = keys
        self.asks = asks
        self.place = place
        self.kind = kind
        self.since = since
        self.answer = answer
        self.body = body
    }

    private enum CodingKeys: String, CodingKey { case id, title, titles, keys, asks, place, kind, since, answer, body }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        titles = try c.decodeIfPresent([String: String].self, forKey: .titles) ?? ["en": title]
        keys = try c.decodeIfPresent([String: [String]].self, forKey: .keys) ?? [:]
        asks = try c.decodeIfPresent([String: [String]].self, forKey: .asks) ?? [:]
        let place = try c.decodeIfPresent(String.self, forKey: .place)
        self.place = place == "none" ? nil : place
        kind = (try? c.decodeIfPresent(Kind.self, forKey: .kind)) ?? .howto
        since = try c.decodeIfPresent(Int.self, forKey: .since) ?? 0
        answer = try c.decodeIfPresent([String: String].self, forKey: .answer) ?? [:]
        body = try c.decodeIfPresent([String: String].self, forKey: .body) ?? [:]
    }

    /// The title in `lang` when written, else English.
    public func title(in lang: String) -> String { titles[lang] ?? title }

    /// The reply shown, in `lang` when written, else English.
    public func answer(in lang: String) -> String { answer[lang] ?? answer["en"] ?? "" }

    /// The reply when the phone answers alone: an answer that ends by announcing a list ("A few
    /// things people love:") comes with it, the whole article.
    public func wholeAnswer(in lang: String) -> String {
        let short = answer(in: lang)
        guard short.hasSuffix(":"), let whole = answer[lang] == nil ? body["en"] : body[lang], !whole.isEmpty else { return short }
        return whole
    }

    /// The place this article opens, when this build has it.
    public var helpPlace: HelpPlace? { place.flatMap(HelpPlace.init(id:)) }
}

/// The fixed lines of the chat (§2.4, §11), written in `docs/help/lines.json`. The defaults here
/// are the same words, for a build whose help file lacks one.
public enum HelpLine: String, Sendable, CaseIterable {
    case safety, offTopic, notSure, mightBe, sorry, stillWrong, thanks, hello, who, person, bot, rough, passOn, sent, tooMany, tooManyAll
    case cantReach, welcome
    /// "Tell the team" while this account blocked Plain Team (owner, 2026-12-16).
    case blocked
    /// Plain Team's AI cannot answer now (no network, down, late): the phone gives no help answers
    /// of its own, only this, with Send to the Team (owner's words, 2026-12-17).
    case unavailable
    /// The identity lines with AI answers off: the phone answers, so it never says it is the AI
    /// (lead's ruling, 2026-12-10).
    case whoAuto, personAuto, botAuto
    /// "Which company gets my questions?": where the policy is, and nothing more (owner,
    /// 2026-12-10).
    case privacy

    /// The line to show when AI answers are off for this person: the identity lines' auto-helper
    /// form, every other line as it is.
    public func withAIAnswers(_ on: Bool) -> HelpLine {
        guard !on else { return self }
        switch self {
        case .who: return .whoAuto
        case .person: return .personAuto
        case .bot: return .botAuto
        default: return self
        }
    }

    public var fallback: String {
        switch self {
        case .safety:
            "I'm sorry you're going through this. If you're in danger, call your local emergency number now, or a crisis line near you. If someone in a chat is hurting you, tap their name at the top to Report or Block them."
        case .offTopic: "I only know Plain, sorry. Anything there?"
        case .notSure: "Not sure on that one. Try asking how to do something, like \"how do I reopen a closed tab?\" or \"where's Reader?\" Or I can share it with the team."
        case .mightBe: "Could be this one:"
        case .sorry: "Ah, sorry about that."
        case .stillWrong: "Still not right? Send it to the team."
        case .thanks: "Anytime."
        case .hello: "Hey! Ask me anything about Plain, like how to reopen a closed tab or what Reader does."
        case .who: "I'm the Plain Team AI. Ask me anything about Plain, and I can open things for you."
        case .person: "Nope, I'm the Plain Team AI. Want something shared with the team? Just say so."
        case .bot: "Yep, I'm the Plain Team AI. Want something shared with the team? Just say so."
        case .rough: "Sorry it's being a pain. What were you trying to do?"
        case .passOn: "Sure. Check this and tap Send to the Team."
        case .sent: "Done, I've shared it with the team."
        case .tooMany: "That's a lot for today. Try again tomorrow?"
        case .tooManyAll: "The team's got a lot to read today. Try again tomorrow?"
        case .cantReach: "Can't reach Plain Team safely right now. Update Plain and try again."
        case .blocked: "You blocked Plain Team. Unblock it in Info to send this to the team."
        case .whoAuto: "I'm Plain Team's auto-helper. Ask me anything about Plain, and I can open things for you."
        case .personAuto: "Nope, I'm Plain Team's auto-helper. Want something shared with the team? Just say so."
        case .botAuto: "Yep, I'm Plain Team's auto-helper. Want something shared with the team? Just say so."
        case .privacy: "That's in the Privacy Policy: Settings › About."
        case .unavailable: "Can't answer right now, sorry. You can still send it to the team:"
        case .welcome:
            "Hey, this is Plain Team. Ask anything about Plain."
        }
    }
}
