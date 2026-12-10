import Foundation

// The help this build ships (`scripts/help-build.sh` → FeatureUI's `help.json`; design §5, §18).
// Plain values: decoded off the main thread once, then searched there too.

/// The whole help of one build.
public struct HelpBundle: Codable, Sendable, Equatable {
    public var build: Int
    public var articles: [HelpArticle]
    /// The catalog ids this build has (`HelpPlace`); an article's place outside it is dropped.
    public var places: [String]
    /// Phrase lists by language, then by group (`safety`, `passOn`, `problem`, `everyday`, and
    /// the small-talk groups `thanks`, `hello`, `who`, `person`, `rough`).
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
    }

    public var id: String
    public var title: String
    /// The title by language (the "which" question names two articles in the person's words).
    public var titles: [String: String]
    public var keys: [String: [String]]
    /// A catalog id (`HelpPlace`), or nil.
    public var place: String?
    public var kind: Kind
    public var since: Int
    public var answer: [String: String]
    public var body: [String: String]

    public init(id: String, title: String, keys: [String: [String]], place: String?, kind: Kind = .howto, since: Int = 0,
                answer: [String: String], body: [String: String]) {
        self.id = id
        self.title = title
        titles = ["en": title]
        self.keys = keys
        self.place = place
        self.kind = kind
        self.since = since
        self.answer = answer
        self.body = body
    }

    private enum CodingKeys: String, CodingKey { case id, title, titles, keys, place, kind, since, answer, body }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        titles = try c.decodeIfPresent([String: String].self, forKey: .titles) ?? ["en": title]
        keys = try c.decodeIfPresent([String: [String]].self, forKey: .keys) ?? [:]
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

    /// The place this article opens, when this build has it.
    public var helpPlace: HelpPlace? { place.flatMap(HelpPlace.init(id:)) }
}

/// The fixed lines of the chat (§2.4, §11), written in `docs/help/lines.json`. The defaults here
/// are the same words, for a build whose help file lacks one.
public enum HelpLine: String, Sendable, CaseIterable {
    case safety, offTopic, notSure, mightBe, sorry, stillWrong, thanks, hello, who, person, rough, passOn, sent, tooMany, tooManyAll
    case cantReach, welcome

    public var fallback: String {
        switch self {
        case .safety:
            "I'm sorry you're going through this. If you're in danger, call your local emergency number now, or a crisis line where you live. If someone in a chat is hurting you, tap their name at the top of the chat to Report or Block them."
        case .offTopic: "I only help with Plain. Anything there?"
        case .notSure: "Not sure. I can pass it to Abe."
        case .mightBe: "This might be it:"
        case .sorry: "Sorry about that. I can pass it to Abe."
        case .stillWrong: "Still wrong? Send it to Abe."
        case .thanks: "Any time."
        case .hello: "Hi. What can I help with in Plain?"
        case .who: "I'm Plain's automatic help. I answer from Plain's help and can open things for you. Abe reads what you send him."
        case .person: "I'm Plain's automatic help, not a person. When you need one, I'll pass it to Abe, and his replies show his name."
        case .rough: "Sorry it's been rough. What were you trying to do?"
        case .passOn: "Sure. Check this and tap Send to Abe."
        case .sent: "Sent. Abe reads these himself."
        case .tooMany: "You've sent a lot today. Try again tomorrow."
        case .tooManyAll: "Abe has a lot to read today. Try again tomorrow."
        case .cantReach: "Plain Team can't be reached safely. Update Plain."
        case .welcome:
            "Hi, I'm Abe, I made Plain. Questions here get an automatic answer, by AI if you allow it. If something's broken, tap Send to Abe and I'll read it myself."
        }
    }
}
