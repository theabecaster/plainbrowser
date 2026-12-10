import Foundation

// Plain Team's wire shapes (docs/research/team-friend-design.md §18, §6.2, §9.7). Read leniently
// where a mistake costs nothing (a mark that does not parse is ignored and the text still shows)
// and bounded everywhere. Whether a mark is honoured is the receiver's call: only from the
// verified Plain Team account with the shipped account key (`FixedChoices.plainTeam`).

/// The `team` member of a `text` body from Plain Team.
public struct TeamMark: Sendable, Hashable, Codable {
    public enum By: String, Sendable, Codable { case assistant, owner }
    /// `notice`: a fixed line from Plain Team itself (a daily limit reached), shown as automatic.
    /// `chat`: Abe's own words in the chat, shown with no byline (owner, 2026-12-10).
    public enum Kind: String, Sendable, Codable { case welcome, answer, reply, fixed, notice, chat }

    public var by: By
    public var kind: Kind
    /// A catalog id (`HelpPlace`); kept as text: a build that does not know it shows no card.
    public var place: String?
    public var inReplyTo: String?
    /// A "fixed" line: the build that has the fix. The app shows it once its own build is at least this.
    public var fixedIn: Int?
    /// `report`: show the Send to Abe card under the text.
    public var offer: String?
    /// A welcome's notice level: 2 says Abe can read the chat (`TeamChat.readingNotice`).
    public var notice: Int?

    public init(by: By, kind: Kind, place: String? = nil, inReplyTo: String? = nil, fixedIn: Int? = nil, offer: String? = nil) {
        self.by = by
        self.kind = kind
        self.place = place
        self.inReplyTo = inReplyTo
        self.fixedIn = fixedIn
        self.offer = offer
    }

    /// The mark of a text body's bytes; nil when there is none or it does not read. The text itself
    /// is read by `Body.parse` as always: a bad mark never makes a body `malformed`.
    public static func of(textBody bytes: Data) -> TeamMark? {
        guard let json = try? StrictJSON.parse(bytes), let o = try? JSONObjectReader(json), (try? o.string("t")) == "text",
              let member = try? o.object("team")
        else { return nil }
        return TeamMark(member)
    }

    init?(_ o: JSONObjectReader) {
        guard (try? o.int("v")) == 1, let by = (try? o.string("by")).flatMap(By.init(rawValue:)),
              let kind = (try? o.string("kind")).flatMap(Kind.init(rawValue:))
        else { return nil }
        self.by = by
        self.kind = kind
        place = TeamBodies.shortString(o, "place", max: 64)
        inReplyTo = TeamBodies.shortString(o, "in_reply_to", max: 64)
        fixedIn = (try? o.int("fixed_in")).flatMap { $0 <= UInt64(Int.max) ? Int($0) : nil }
        offer = TeamBodies.shortString(o, "offer", max: 16)
        notice = (try? o.int("notice")).flatMap { $0 <= 1000 ? Int($0) : nil }
    }
}

/// An AI answer (`team_a`, class `control`): never a message, shown only by the device that asked.
public struct TeamAnswer: Sendable, Equatable {
    public var inReplyTo: String
    public var kind: String
    public var text: String
    public var place: String?
    public var offer: String?
    /// The server's word that the AI wrote it (`"ai": true`); a fixed line from the server is false.
    public var ai: Bool

    public init(inReplyTo: String, kind: String, text: String, place: String? = nil, offer: String? = nil, ai: Bool = false) {
        self.inReplyTo = inReplyTo
        self.kind = kind
        self.text = text
        self.place = place
        self.offer = offer
        self.ai = ai
    }

    /// A `team_a` body's bytes; nil for anything else or anything out of bounds.
    public static func parse(_ bytes: Data) -> TeamAnswer? {
        guard let json = try? StrictJSON.parse(bytes), let o = try? JSONObjectReader(json), (try? o.string("t")) == "team_a",
              (try? o.int("v")) == 1,
              let reply = TeamBodies.shortString(o, "in_reply_to", max: 64),
              let kind = TeamBodies.shortString(o, "kind", max: 16),
              let raw = try? o.string("text")
        else { return nil }
        let text = MessageText.sanitized(raw)
        guard (1...1000).contains(text.unicodeScalars.count) else { return nil }
        return TeamAnswer(
            inReplyTo: reply, kind: kind, text: text, place: TeamBodies.shortString(o, "place", max: 64),
            offer: TeamBodies.shortString(o, "offer", max: 16), ai: (try? o.bool("ai")) == true
        )
    }
}

/// Where a body sent to Plain Team stands on this device.
public enum TeamSendState: Sendable, Equatable {
    /// In the outbox: offline, or not tried yet.
    case pending
    /// The server took it.
    case taken
    /// The server refused it, or it could not be sealed to Plain Team's shipped key.
    case refused
}

/// A report, as the card showed it (§9.2): exactly what goes.
public struct TeamReport: Sendable, Equatable, Codable {
    public var id: String
    public var subject: String
    public var words: String
    public var version: String
    public var build: Int
    public var ios: String
    /// `phone-small`, `phone-large` or `tablet`: never the model.
    public var device: String
    public var lang: String

    public init(id: String, subject: String, words: String, version: String, build: Int, ios: String, device: String, lang: String) {
        self.id = id
        self.subject = subject
        self.words = words
        self.version = version
        self.build = build
        self.ios = ios
        self.device = device
        self.lang = lang
    }
}

/// The person's bodies to Plain Team (§18): `team_report`, `team_q`, `team_consent`. Class
/// `control`, notify `none`, sealed to Plain Team's devices only.
public enum TeamBodies {
    static func shortString(_ o: JSONObjectReader, _ name: String, max: Int) -> String? {
        guard let s = try? o.string(name), !s.isEmpty, s.unicodeScalars.count <= max else { return nil }
        return MessageText.sanitized(s)
    }

    static func clean(_ s: String, max: Int) -> String {
        let cleaned = MessageText.sanitized(s.precomposedStringWithCanonicalMapping)
        guard cleaned.unicodeScalars.count > max else { return cleaned }
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: cleaned.unicodeScalars.prefix(max))
        return String(scalars)
    }

    static func json(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
    }

    public static func report(_ r: TeamReport, subjectMax: Int, wordsMax: Int) -> Data {
        json([
            "t": "team_report", "v": 1, "id": r.id, "subject": clean(r.subject, max: subjectMax), "words": clean(r.words, max: wordsMax),
            "version": r.version, "build": r.build, "ios": r.ios, "device": r.device, "lang": r.lang, "contact": true,
        ])
    }

    /// - Parameter log: this device showed the welcome that says Abe can read the chat before the
    ///   question was asked: Plain Team keeps it and its answer for him.
    public static func question(
        id: String, text: String, build: Int, lang: String, provider: String, epoch: Int, expires: Int, max: Int, log: Bool = false
    ) -> Data {
        var body: [String: Any] = [
            "t": "team_q", "v": 1, "id": id, "text": clean(text, max: max), "build": build, "lang": lang, "provider": provider,
            "epoch": epoch, "expires": expires,
        ]
        if log { body["log"] = true }
        return json(body)
    }

    /// A question answered on the phone and the answer it showed, for Abe to read (`team_log`).
    /// `at` is when it was asked, in seconds.
    public static func log(id: String, question: String, answer: String, place: String?, at: Int, questionMax: Int, answerMax: Int) -> Data {
        var body: [String: Any] = [
            "t": "team_log", "v": 1, "id": id, "q": clean(question, max: questionMax), "a": clean(answer, max: answerMax), "at": at,
        ]
        if let place { body["place"] = place }
        return json(body)
    }

    public enum ConsentState: String, Sendable { case yes, no, off }

    public static func consent(provider: String, cardVersion: Int, state: ConsentState, epoch: Int) -> Data {
        json(["t": "team_consent", "v": 1, "provider": provider, "card_v": cardVersion, "state": state.rawValue, "epoch": epoch])
    }

    /// The kinds Plain Team's bodies use, for the receive path's checks.
    public static let personKinds: Set<String> = ["team_report", "team_q", "team_consent", "team_log"]
    public static let answerKind = "team_a"
}
