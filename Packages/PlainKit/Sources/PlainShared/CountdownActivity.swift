import Foundation
#if canImport(ActivityKit) && os(iOS)
import ActivityKit
#endif

// A countdown's Live Activity (docs/research/chat-timer-plan.md §5.2, §5.3, §9.1, §13.4): its
// attributes, what a push may carry (the key and the end, never words), and the record the app
// writes to the App Group that the view reads for the label and the buttons. The view reading the
// App Group was verified on a device on 2026-12-09 (§9.1 P2a).

#if canImport(ActivityKit) && os(iOS)
/// The attributes. `c` is the countdown's key (`CountdownBody.key`); a push from the server
/// carries exactly this, so the server and Apple's push service never see a label or a name.
public struct CountdownActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable, Sendable {
        /// The end, Unix seconds on this phone's clock (the app converts server time; a push
        /// carries the server's).
        public var e: Double
        /// 1 once zero passed (tier B's update at zero; the app sets it when it runs): "Now".
        public var z: Int?

        public init(e: Double, z: Int? = nil) {
            self.e = e
            self.z = z
        }

        public var end: Date { Date(timeIntervalSince1970: e) }
    }

    public var c: String

    public init(c: String) { self.c = c }
}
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

    public init(
        key: String, conversationID: String, messageID: String, label: String?, sender: String?, start: Double, canAnswer: Bool, answer: String?,
        rev: Int = 0, offset: Double = 0, accountTag: String? = nil, goingNames: [String] = [], isMine: Bool = false
    ) {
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
        case key, conversationID, messageID, label, sender, start, canAnswer, answer, rev, offset, accountTag, goingNames, isMine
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
    @MainActor public static var answer: ((_ key: String, _ answer: String) async -> Void)?
}
