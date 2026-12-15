import BrowserCore
import Foundation
#if canImport(ActivityKit) && os(iOS)
import ActivityKit
#endif

// A countdown's Live Activity (docs/research/chat-timer-plan.md §5.2, §5.3, §9.1, §13.4): its
// attributes, what a push may carry (the key, account tag, origin, and server-time end/zero/stamp,
// never words), and the record the app writes to the App Group that the view reads for the label,
// clock offset, and buttons. The view reading the App Group was verified on a device on 2026-12-09
// (§9.1 P2a).

/// The attributes (§5.3, §13.4). `c` is the countdown's key (`CountdownBody.key`), `a` is the
/// per-install `accountTag` of the account the card belongs to, and `o` is its origin (`"p"` for a
/// server push-to-start, `"l.<id>"` for a locally started card with `<id>` the start intent Plain
/// recorded before the request, G13). Neither the server nor Apple's push service ever sees words
/// or names.
public struct CountdownActivityAttributes: Codable, Hashable, Sendable {
    /// Origin marker for a server-started pushed card (§5.3, §13.4, §13.5).
    public static let originPushed = "p"
    /// Origin prefix for a locally started card (`"l.<id>"`; §13.4, G13).
    public static let originLocalPrefix = "l."

    public struct ContentState: Codable, Hashable, Sendable {
        /// The end, Unix seconds in **server time** for every card (pushed and local; §5.3, §13.4).
        /// Views convert to phone wall time with `CountdownActivityRecord.offset` via
        /// `wallEnd(for:)` / `wallEndSeconds(serverEndSeconds:offsetSeconds:)`.
        public var e: Double
        /// `0` while running, `1` once zero passed ("Now"). Optional on decode so pre-L2 cards
        /// without `z` still decode; Plain always writes `0` or `1` (§5.3, §13.4).
        public var z: Int?
        /// Content stamp in whole Unix seconds (pushed: publisher's monotonic stamp equal to
        /// `aps.timestamp`; local: verification stamp `w` or initial `w - 1`; §13.4 Stamps).
        /// Optional on decode so pre-L2 cards without `w` still decode. The view never reads `w`.
        public var w: Int64?
        /// The countdown this card shows now when it is not `attributes.c`: a sender's new
        /// countdown replaced the one the card started for, and the same card changed in place to
        /// it (owner, 2026-12-15). Absent on every other card, and on builds before b77, which
        /// ignore it. Read only through `key(for:)`.
        public var k: String?

        public init(e: Double, z: Int? = nil, w: Int64? = nil, k: String? = nil) {
            self.e = e
            self.z = z
            self.w = w
            self.k = k
        }

        private enum CodingKeys: String, CodingKey {
            case e, z, w, k
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            e = try container.decode(Double.self, forKey: .e)
            z = try container.decodeIfPresent(Int.self, forKey: .z)
            w = try container.decodeIfPresent(Int64.self, forKey: .w)
            // A pointer of the wrong shape is ignored, never a failed decode: the card then shows
            // the countdown it started for.
            k = (try? container.decodeIfPresent(String.self, forKey: .k)).flatMap { $0.isEmpty ? nil : $0 }
        }

        /// The key of the countdown this card shows: the pointer when there is one, else the
        /// card's own `c`.
        public func key(for attributes: CountdownActivityAttributes) -> String {
            k ?? attributes.c
        }

        /// Converts server-time `e` (Unix seconds) to this phone's wall clock using the App Group
        /// record's `offset` (server minus wall, seconds; §13.4). Absent record or offset 0 keeps
        /// `e` as is.
        public static func wallEndSeconds(serverEndSeconds e: Double, offsetSeconds offset: Double?) -> Double {
            e - (offset ?? 0)
        }

        /// Wall-clock end `Date` computed from server-time `e` and `offsetSeconds` (server minus
        /// wall, seconds; 0 when nil). Never reads `w`.
        public func wallEnd(offsetSeconds: Double? = nil) -> Date {
            Date(timeIntervalSince1970: Self.wallEndSeconds(serverEndSeconds: e, offsetSeconds: offsetSeconds))
        }

        /// Wall-clock end `Date` computed from server-time `e` and `record?.offset` (0 without a
        /// record; §13.4). Never reads `w`.
        public func wallEnd(for record: CountdownActivityRecord?) -> Date {
            wallEnd(offsetSeconds: record?.offset)
        }
    }

    public var c: String
    /// Per-install `accountTag` of the account this card belongs to (`nil` on pre-L2 cards; §13.4).
    public var a: String?
    /// Card origin (`"p"` pushed, `"l.<id>"` local; `nil` on pre-L2 cards, treated as pushed; §13.4).
    public var o: String?

    public init(c: String, a: String? = nil, o: String? = nil) {
        self.c = c
        self.a = a
        self.o = o
    }

    private enum CodingKeys: String, CodingKey {
        case c, a, o
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        c = try container.decode(String.self, forKey: .c)
        a = try container.decodeIfPresent(String.self, forKey: .a)
        o = try container.decodeIfPresent(String.self, forKey: .o)
    }

    /// Formats a local card's origin `"l.<startIntentID>"` (§13.4, G13).
    public static func localOrigin(startIntentID: String) -> String {
        originLocalPrefix + startIntentID
    }

    /// Extracts `<id>` from a local origin `"l.<id>"`, or `nil` for pushed/missing/empty origins.
    public static func parseLocalStartIntentID(from origin: String?) -> String? {
        guard let origin, origin.hasPrefix(originLocalPrefix) else { return nil }
        let intentID = String(origin.dropFirst(originLocalPrefix.count))
        return intentID.isEmpty ? nil : intentID
    }
}

#if canImport(ActivityKit) && os(iOS)
extension CountdownActivityAttributes: ActivityAttributes {}
#endif

/// What the app tells the Live Activity's view about one countdown (the App Group's
/// `countdowns.json`). Written only by the app, after the same redaction rule as the Lock Screen's
/// (§14.8 R17): with previews not Always, or for a hidden message, `label` and `sender` are nil.
public struct CountdownActivityRecord: Codable, Hashable, Sendable {
    public var key: String
    public var conversationID: String
    public var messageID: String
    /// The words; nil: "Countdown".
    public var label: String?
    public var sender: String?
    /// When it started, Unix seconds on this phone's clock: the ring is the share gone.
    public var start: Double
    /// The buttons show: a recipient's card while it runs.
    public var canAnswer: Bool
    /// This person's answer ("in", "late", "out"), checked on the card.
    public var answer: String?
    /// Monotonic record revision written by the countdown effects runner (§13.4).
    public var rev: Int
    /// Server clock minus wall clock in seconds, so a view can place server-time `e` on wall time.
    public var offset: Double
    /// Per-install `accountTag` of the account that owns this record (nil on pre-L2 records).
    public var accountTag: String?
    /// Names of people currently marked In (only when unredacted; empty when redacted).
    public var goingNames: [String]
    /// Whether this countdown was sent by the signed-in account.
    public var isMine: Bool
    /// The card's words when `label` is too long (the on-device model's short text, or `label`
    /// cut at a word); nil when `label` fits or is redacted. Written by the app, never the widget.
    public var shortLabel: String?
    /// Only on the record of a replaced countdown whose card waits for its server to move it to
    /// `key` (owner, 2026-12-15): `key`'s end, Unix seconds on the server's clock. The card draws
    /// it instead of its own content's `e`, which is still the replaced countdown's.
    public var end: Double?

    public init(
        key: String, conversationID: String, messageID: String, label: String?, sender: String?, start: Double, canAnswer: Bool, answer: String?,
        rev: Int = 0, offset: Double = 0, accountTag: String? = nil, goingNames: [String] = [], isMine: Bool = false,
        shortLabel: String? = nil, end: Double? = nil
    ) {
        self.shortLabel = shortLabel
        self.end = end
        self.key = key
        self.conversationID = conversationID
        self.messageID = messageID
        self.label = label
        self.sender = sender
        self.start = start
        self.canAnswer = canAnswer
        self.answer = answer
        self.rev = rev
        self.offset = offset
        self.accountTag = accountTag
        self.goingNames = goingNames
        self.isMine = isMine
    }

    private enum CodingKeys: String, CodingKey {
        case key, conversationID, messageID, label, sender, start, canAnswer, answer, rev, offset, accountTag, goingNames, isMine, shortLabel, end
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        conversationID = try c.decode(String.self, forKey: .conversationID)
        messageID = try c.decode(String.self, forKey: .messageID)
        label = try c.decodeIfPresent(String.self, forKey: .label)
        sender = try c.decodeIfPresent(String.self, forKey: .sender)
        start = try c.decode(Double.self, forKey: .start)
        canAnswer = try c.decode(Bool.self, forKey: .canAnswer)
        answer = try c.decodeIfPresent(String.self, forKey: .answer)
        rev = try c.decodeIfPresent(Int.self, forKey: .rev) ?? 0
        offset = try c.decodeIfPresent(Double.self, forKey: .offset) ?? 0
        accountTag = try c.decodeIfPresent(String.self, forKey: .accountTag)
        goingNames = try c.decodeIfPresent([String].self, forKey: .goingNames) ?? []
        isMine = try c.decodeIfPresent(Bool.self, forKey: .isMine) ?? false
        shortLabel = try c.decodeIfPresent(String.self, forKey: .shortLabel)
        end = try? c.decodeIfPresent(Double.self, forKey: .end)
    }

    /// The content state a card draws with this record: its own, except on a card that still
    /// shows a replaced countdown (`key` is another countdown) while it waits to be moved, which
    /// draws `key`'s end and running.
    public func drawnState(
        _ state: CountdownActivityAttributes.ContentState, attributes: CountdownActivityAttributes
    ) -> CountdownActivityAttributes.ContentState {
        guard let end, key != state.key(for: attributes) else { return state }
        var shown = state
        shown.e = end
        shown.z = 0
        return shown
    }

    /// The card's title: the short text when the message is too long, else the message.
    public var cardLabel: String? { shortLabel ?? label }

    /// True only when both tags are non-empty and equal (§13.4). Shared by the widget's record
    /// lookup and the app's Live Activity button intent revalidation so two accounts in the same
    /// group never render or answer each other's cards.
    public static func matchesAccountTag(_ accountTag: String?, cardAccountTag: String?) -> Bool {
        guard let accountTag, !accountTag.isEmpty, let cardAccountTag, !cardAccountTag.isEmpty else {
            return false
        }
        return accountTag == cardAccountTag
    }

    /// True only when this record's `accountTag` is non-empty and equals `cardAccountTag` (§13.4).
    public func matches(cardAccountTag: String?) -> Bool {
        Self.matchesAccountTag(accountTag, cardAccountTag: cardAccountTag)
    }
}

/// The records file. Small (two cards at most, a handful of recent ones), read whole.
public enum CountdownActivityRecords {
    public static var fileURL: URL? { AppGroup.containerURL?.appending(path: "countdowns.json") }
    static var url: URL? { fileURL }

    public static func read() -> [String: CountdownActivityRecord] {
        guard let url, let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: CountdownActivityRecord].self, from: data)) ?? [:]
    }

    public static func record(_ key: String) -> CountdownActivityRecord? { read()[key] }

    /// Returns the record for `key` only when its `accountTag` is non-empty and matches
    /// `cardAccountTag` (`attributes.a`); otherwise returns `nil` so the card renders generically
    /// with no label, sender, or buttons (§13.4).
    public static func record(_ key: String, accountTag cardAccountTag: String?) -> CountdownActivityRecord? {
        guard let record = read()[key], record.matches(cardAccountTag: cardAccountTag) else { return nil }
        return record
    }

    /// Replaces the whole set: the app writes exactly the countdowns it shows, so a record goes
    /// with its card (§14.8 G9: the label leaves the App Group at every end).
    public static func write(_ records: [String: CountdownActivityRecord]) {
        guard let url else { return }
        if records.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        guard let data = try? JSONEncoder().encode(records) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// The card's buttons run in the app's process (`LiveActivityIntent`); the app sets this at
/// launch, before any intent can run.
public enum CountdownActivityActions {
    @MainActor public static var answer: (@MainActor (_ key: String, _ answer: String, _ accountTag: String?) async -> Void)?
}

/// The countdown card's look, for the widget extension (which reads `FixedChoices` only through
/// here): Paper & Lagoon (Brand/identity.md), mirrored from DesignSystem's `Palette` so the
/// extension needs no UIKit module. Each value names its Palette source.
public enum CountdownCardStyle {
    /// `Palette.Mark.paper` / the background's night (`Palette.background`): the card is paper by
    /// day and Deep Lagoon by night, as Plain's sheets.
    public static let paper: UInt32 = 0xFFF6E6
    public static let night: UInt32 = 0x0A2133
    /// `Palette.ink`: Deep Lagoon ink on paper, Paper ink by night.
    public static let inkDay: UInt32 = 0x0A2133
    public static let inkNight: UInt32 = 0xFFF6E6
    /// `Palette.accent` by day, `Palette.accentOnGlass` night (#8DB6FF): Lagoon on paper, the
    /// lighter Lagoon on deep lagoon and on the island's black, both above 3:1 for the ring.
    public static let lagoonDay: UInt32 = 0x2973FF
    public static let lagoonNight: UInt32 = 0x8DB6FF
    /// `Palette.coral`: the one thing that matters on the card, the moment it reaches Now.
    public static let coral: UInt32 = 0xFF6E5E
    /// `Palette.mint`: the ring's track tint, the brand's progress language (mint into blue).
    public static let mint: UInt32 = 0x33DBC7
    public static var pressScale: Double { FixedChoices.messagesCountdownCardPressScale }
    public static var pressSeconds: Double { FixedChoices.messagesCountdownCardPressSeconds }
}
