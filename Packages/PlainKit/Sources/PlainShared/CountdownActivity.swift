import BrowserCore
import Foundation
import Synchronization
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
        /// The revision of the App Group record Plain drew the card with (`CountdownActivityRecord.rev`),
        /// set only by Plain's own update; nil on what the server sends. The view never reads it: it
        /// is there so a card whose record changed (an answer tapped on it, the words or photo that
        /// came after its first draw) gets a content state that differs from the one it shows. iOS
        /// may keep drawing a card whose update carries the very same state and stamp (owner,
        /// 2026-12-18: In on a locked phone was taken, the card never showed it). Builds before it
        /// ignore it.
        public var d: Int?
        /// An answer tapped on the card that Plain is taking now ("in", "late", "out";
        /// countdown-answer-pending, owner 2026-12-19): set only by Plain's own update the moment
        /// the tap reaches it, before any pass or network work, and gone with the next update that
        /// draws the record. The card draws that answer waiting and the others calm. Never sent by
        /// the server; builds before it ignore it.
        public var p: String?
        /// When `p` was tapped, Unix seconds on this phone's clock: the waiting answer's bar fills
        /// from here by itself.
        public var t: Double?
        /// An answer Plain could not take ("in", "late", "out"): drawn with the failed mark for a
        /// moment, then cleared by Plain's next update. Never sent by the server.
        public var f: String?

        public init(e: Double, z: Int? = nil, w: Int64? = nil, k: String? = nil, d: Int? = nil) {
            self.e = e
            self.z = z
            self.w = w
            self.k = k
            self.d = d
        }

        private enum CodingKeys: String, CodingKey {
            case e, z, w, k, d, p, t, f
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            e = try container.decode(Double.self, forKey: .e)
            z = try container.decodeIfPresent(Int.self, forKey: .z)
            w = try container.decodeIfPresent(Int64.self, forKey: .w)
            // A pointer of the wrong shape is ignored, never a failed decode: the card then shows
            // the countdown it started for.
            k = (try? container.decodeIfPresent(String.self, forKey: .k)).flatMap { $0.isEmpty ? nil : $0 }
            // A mark of the wrong shape is ignored, never a failed decode.
            d = (try? container.decodeIfPresent(Int.self, forKey: .d)) ?? nil
            // Marks of the wrong shape are ignored: the card then draws as it is.
            p = CountdownCardPending.validAnswer((try? container.decodeIfPresent(String.self, forKey: .p)) ?? nil)
            t = (try? container.decodeIfPresent(Double.self, forKey: .t)) ?? nil
            f = CountdownCardPending.validAnswer((try? container.decodeIfPresent(String.self, forKey: .f)) ?? nil)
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

        /// Where the ring starts: the record's start; with no record yet, the card's stamp `w` when
        /// it lies before both the end and now (a card the server started: its first stamp is the
        /// moment it started, owner's ring finding 2026-12-15), else ten minutes before the end.
        /// A card Plain started itself always has its record first, and its stamp lies ahead of
        /// now on purpose, so it never takes the stamp.
        public func ringStart(for record: CountdownActivityRecord?, now: Date = Date()) -> Date {
            if let record { return Date(timeIntervalSince1970: record.start) }
            let end = wallEnd(for: nil)
            if let w, case let stamp = Date(timeIntervalSince1970: Double(w)), stamp < end, stamp <= now {
                return stamp
            }
            return end.addingTimeInterval(-600)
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
    /// Who the card is from, drawn in its ring: only with the words, nil without them.
    public var face: CountdownCardFace?
    /// Only on the record of a replaced countdown whose card waits for its server to move it to
    /// `key` (owner, 2026-12-15): `key`'s end, Unix seconds on the server's clock. The card draws
    /// it instead of its own content's `e`, which is still the replaced countdown's.
    public var end: Double?
    /// When the countdown is over, Unix seconds on the server's clock (its card's own end: zero,
    /// then the 15 minutes of "Now"); past it the record is deleted at the next run of Plain or
    /// the notification extension. Nil on records written before ends were kept.
    public var over: Double?
    /// The sender's account ID: a newer countdown of theirs in the chat replaces this one.
    public var senderID: String?
    /// The +5 pushes counted into `over` (row seqs), so one delivered twice counts once.
    public var extendSeqs: [UInt64]?
    /// Written by the notification extension, not yet by Plain.
    public var fromExtension: Bool?

    public init(
        key: String, conversationID: String, messageID: String, label: String?, sender: String?, start: Double, canAnswer: Bool, answer: String?,
        rev: Int = 0, offset: Double = 0, accountTag: String? = nil, goingNames: [String] = [], isMine: Bool = false,
        shortLabel: String? = nil,
        face: CountdownCardFace? = nil, end: Double? = nil
    ) {
        self.shortLabel = shortLabel
        self.end = end
        self.face = face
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
        case key, conversationID, messageID, label, sender, start, canAnswer, answer, rev, offset, accountTag, goingNames, isMine, shortLabel, face, end
        case over, senderID, extendSeqs, fromExtension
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
        // A face of the wrong shape is dropped, never a failed decode: the card then shows the
        // ring alone.
        face = (try? c.decodeIfPresent(CountdownCardFace.self, forKey: .face)) ?? nil
        end = try? c.decodeIfPresent(Double.self, forKey: .end)
        over = try? c.decodeIfPresent(Double.self, forKey: .over)
        senderID = try? c.decodeIfPresent(String.self, forKey: .senderID)
        extendSeqs = try? c.decodeIfPresent([UInt64].self, forKey: .extendSeqs)
        fromExtension = try? c.decodeIfPresent(Bool.self, forKey: .fromExtension)
    }

    /// Past its card's own end (the end it draws, then the 15 minutes of "Now"), on the server's
    /// clock through this record's offset: the card draws no words, name or picture from it any
    /// more, and the record waits only for its deletion.
    public func isOver(
        _ state: CountdownActivityAttributes.ContentState, attributes: CountdownActivityAttributes, now: Date = Date()
    ) -> Bool {
        let end = drawnState(state, attributes: attributes).e + Double(FixedChoices.messagesCountdownSettle)
        return now.timeIntervalSince1970 + offset >= end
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

/// Who a countdown is from, as its card draws it (owner, 2026-12-15: "show the person who sent
/// the message ... in the middle of the countdown progress circle put the senders plain profile
/// image"). Written only with the words: hidden chats, Show Previews Never, and no record carry
/// none.
public struct CountdownCardFace: Codable, Hashable, Sendable {
    /// The photo's thumbnail in `CountdownCardPhotos` (the source photo's SHA-256, hex); nil: the
    /// initial on the person's wash, as the chat shows someone with no photo.
    public var photo: String?
    /// The name's first letter, upper case ("?" for no name), as the chat's avatar.
    public var initial: String
    /// The person's wash, an index into `CountdownCardStyle.washes` (the chat's own choice).
    public var wash: Int
    /// The group's name, for a countdown in a group; nil in a one-to-one chat.
    public var group: String?
    /// Show Previews is When Unlocked: the words and the face are marked private, so the system
    /// shows them only while the phone is unlocked, as it does a notification's preview.
    public var sensitive: Bool

    public init(photo: String?, initial: String, wash: Int, group: String?, sensitive: Bool) {
        self.photo = photo
        self.initial = initial
        self.wash = wash
        self.group = group
        self.sensitive = sensitive
    }

    /// The chat's initial for a name: its first character, upper case; "?" when empty.
    public static func initial(of name: String) -> String {
        name.first.map { String($0).uppercased() } ?? "?"
    }

    /// The chat's wash for an account id (`MessagesDesign.avatarTint`): the same person gets the
    /// same colour on the card as in the chat. 0 for an id that is not a UUID.
    public static func wash(forAccount id: String) -> Int {
        guard let u = UUID(uuidString: id)?.uuid else { return 0 }
        return (Int(u.15) &+ Int(u.14) &+ Int(u.7)) % CountdownCardStyle.washes.count
    }
}

/// The card photos in the App Group: one folder per account tag, each photo a small square JPEG
/// named by its source photo's id (`<appGroup>/countdowns/photos/<accountTag>/<id>.jpg`). Written
/// only by the code that writes the records, and exactly the photos the records name: a photo
/// leaves with its record, at Sign Out and at account deletion. The widget reads only the folder
/// of the card's own account tag, so a photo is never drawn for another account.
public enum CountdownCardPhotos {
    public static var directoryURL: URL? {
        AppGroup.containerURL?.appending(path: "countdowns", directoryHint: .isDirectory).appending(path: "photos", directoryHint: .isDirectory)
    }

    /// The folder for a records file at `recordsURL` (`countdowns.json`'s sibling `countdowns/photos`).
    public static func directory(forRecordsFile recordsURL: URL?) -> URL? {
        recordsURL?.deletingLastPathComponent()
            .appending(path: "countdowns", directoryHint: .isDirectory)
            .appending(path: "photos", directoryHint: .isDirectory)
    }

    /// True for a name made only of the characters an account tag (base64url) or a photo id
    /// (hex) has, so no record can point outside its folder.
    public static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 128
            && name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "-" || $0 == "_" }
    }

    /// The thumbnail's file for one account's photo, or nil for an unsafe tag or id.
    public static func url(in directory: URL?, accountTag: String?, photo: String?) -> URL? {
        guard let directory, let accountTag, let photo, isSafeName(accountTag), isSafeName(photo) else { return nil }
        return directory.appending(path: accountTag, directoryHint: .isDirectory).appending(path: photo + ".jpg")
    }

    /// The thumbnail a card draws: only from the card's own account's folder.
    public static func url(accountTag: String?, photo: String?) -> URL? {
        url(in: directoryURL, accountTag: accountTag, photo: photo)
    }

    /// Removes every photo in `directory` that `keep` (account tag, photo id) does not name, and
    /// every account folder left empty; the whole folder when nothing is kept. False when a photo
    /// that should go is still there (the caller owes it and tries again).
    @discardableResult
    public static func prune(in directory: URL?, keeping keep: Set<CountdownCardPhotoName>) -> Bool {
        guard let directory else { return true }
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return true }
        guard !keep.isEmpty else {
            try? fm.removeItem(at: directory)
            return !fm.fileExists(atPath: directory.path)
        }
        // A folder that cannot be listed is never taken for empty: nothing in it is removed, and
        // the caller owes it (a photo a record still uses must never go).
        guard let tags = try? fm.contentsOfDirectory(atPath: directory.path) else { return false }
        var clean = true
        for tag in tags where !tag.hasPrefix(".") {
            let folder = directory.appending(path: tag, directoryHint: .isDirectory)
            guard let files = try? fm.contentsOfDirectory(atPath: folder.path) else {
                clean = false
                continue
            }
            var left = 0
            for file in files {
                let id = file.hasSuffix(".jpg") ? String(file.dropLast(4)) : ""
                if keep.contains(CountdownCardPhotoName(accountTag: tag, photo: id)) {
                    left += 1
                } else {
                    let url = folder.appending(path: file)
                    try? fm.removeItem(at: url)
                    if fm.fileExists(atPath: url.path) { clean = false; left += 1 }
                }
            }
            if left == 0 { try? fm.removeItem(at: folder) }
        }
        return clean
    }

    /// The photos a set of records names.
    public static func names(in records: some Sequence<CountdownActivityRecord>) -> Set<CountdownCardPhotoName> {
        Set(records.compactMap { r in
            guard let tag = r.accountTag, let photo = r.face?.photo, isSafeName(tag), isSafeName(photo) else { return nil }
            return CountdownCardPhotoName(accountTag: tag, photo: photo)
        })
    }
}

/// One card photo: whose account folder, and which photo.
public struct CountdownCardPhotoName: Hashable, Sendable {
    public var accountTag: String
    public var photo: String

    public init(accountTag: String, photo: String) {
        self.accountTag = accountTag
        self.photo = photo
    }
}

/// The records file. Small (two cards at most, a handful of recent ones), read whole.
public enum CountdownActivityRecords {
    public static var fileURL: URL? { AppGroup.containerURL?.appending(path: "countdowns.json") }
    static var url: URL? { fileURL }

    /// The records, decoded once per version of the file: the Live Activity draws its Lock Screen
    /// card and its island from one context on every render, and the file changes only when the
    /// app writes it (bug audit M5). A `stat` tells a new file from the cached one.
    public static func read() -> [String: CountdownActivityRecord] {
        guard let url else { return [:] }
        return read(at: url)
    }

    static func read(at url: URL) -> [String: CountdownActivityRecord] {
        guard let version = FileVersion(url) else { return [:] }
        if let hit = cache.withLock({ $0?.url == url && $0?.version == version ? $0?.records : nil }) { return hit }
        guard let data = try? Data(contentsOf: url) else { return [:] }
        let records = (try? JSONDecoder().decode([String: CountdownActivityRecord].self, from: data)) ?? [:]
        decodes.add(1, ordering: .relaxed)
        // Cached under the version read before the bytes: a write in between gives a newer
        // version, so the next read decodes again.
        cache.withLock { $0 = (url, version, records) }
        return records
    }

    /// The file's identity and change stamp: an atomic write replaces the file (a new inode),
    /// and an edit in place changes its size or modification time.
    struct FileVersion: Equatable {
        var inode: UInt64
        var size: Int64
        var seconds: Int
        var nanoseconds: Int

        init?(_ url: URL) {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            inode = UInt64(info.st_ino)
            size = Int64(info.st_size)
            seconds = Int(info.st_mtimespec.tv_sec)
            nanoseconds = Int(info.st_mtimespec.tv_nsec)
        }
    }

    private static let cache = Mutex<(url: URL, version: FileVersion, records: [String: CountdownActivityRecord])?>(nil)
    /// How many times the file was decoded (tests).
    static let decodes = Atomic<Int>(0)

    public static func record(_ key: String) -> CountdownActivityRecord? { read()[key] }

    /// Returns the record for `key` only when its `accountTag` is non-empty and matches
    /// `cardAccountTag` (`attributes.a`); otherwise returns `nil` so the card renders generically
    /// with no label, sender, or buttons (§13.4).
    public static func record(_ key: String, accountTag cardAccountTag: String?) -> CountdownActivityRecord? {
        guard let record = read()[key], record.matches(cardAccountTag: cardAccountTag) else { return nil }
        return record
    }

    /// The record a card draws: `record(_:accountTag:)`, and none once it is over (`isOver`).
    public static func drawn(
        for state: CountdownActivityAttributes.ContentState, attributes: CountdownActivityAttributes, now: Date = Date()
    ) -> CountdownActivityRecord? {
        guard let record = record(state.key(for: attributes), accountTag: attributes.a),
              !record.isOver(state, attributes: attributes, now: now)
        else { return nil }
        return record
    }

    /// The soonest moment, on this phone's clock, when one of `records` that is not over yet will
    /// be: Plain asks iOS to wake it then (a help, never a promise), to delete it.
    public static func nextOver(in records: [String: CountdownActivityRecord], now: Date = Date()) -> Date? {
        records.values.compactMap { r -> Date? in
            // One written before ends were kept: its card's longest life.
            let wall = r.over.map { Date(timeIntervalSince1970: $0 - r.offset) }
                ?? Date(timeIntervalSince1970: r.start + Double(FixedChoices.messagesCountdownCardLife))
            return wall > now ? wall : nil
        }.min()
    }

    /// Replaces the whole set: the app writes exactly the countdowns it shows, so a record goes
    /// with its card (§14.8 G9: the label leaves the App Group at every end).
    public static func write(_ records: [String: CountdownActivityRecord]) {
        guard let url else { return }
        CountdownCardPhotos.prune(in: CountdownCardPhotos.directoryURL, keeping: CountdownCardPhotos.names(in: records.values))
        if records.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        guard let data = try? JSONEncoder().encode(records) else { return }
        try? CountdownCardFiles.writeAtomically(data, to: url)
    }
}

/// The card's buttons run in the app's process (`LiveActivityIntent`); the app sets this at
/// launch, before any intent can run.
public enum CountdownActivityActions {
    @MainActor public static var answer: (@MainActor (_ key: String, _ answer: String, _ accountTag: String?) async -> Void)?
    /// A tap on a card drawn with an answer waiting (countdown-answer-pending): it does nothing,
    /// but the tapped toggle drew itself on, so the app draws the card again.
    @MainActor public static var tappedDuringWait: (@MainActor (_ key: String, _ accountTag: String?) async -> Void)?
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
    /// `Palette.avatarWashes` (day, night): the wash behind a person's initial when they have no
    /// photo, the same one the chat gives them (`CountdownCardFace.wash(forAccount:)`).
    public static let washes: [(day: UInt32, night: UInt32)] = [
        (0xCFE0FF, 0x254A85), (0xC5F2EA, 0x1C5A5A), (0xFFD9D2, 0x6E3A3C), (0xFFE3C7, 0x6A4A32), (0xE2DBFF, 0x443C86),
    ]
    public static var pressScale: Double { FixedChoices.messagesCountdownCardPressScale }
    public static var pressSeconds: Double { FixedChoices.messagesCountdownCardPressSeconds }
    /// The answers that step back while another waits: the whole capsule, emoji included, at
    /// this opacity (the chat's `Motion.answerWaitCalm`).
    public static let calmOpacity = 0.45
    /// A held answer (tapped, waiting): the chosen gradient's colors at this opacity under a
    /// full-strength 1.5 pt edge of them, and its emoji this much larger. Strong enough to read
    /// at a glance, plainly not the solid chosen fill (design review 2026-12-19).
    public static let heldWash = 0.38
    public static let heldEmojiScale = 1.18
    public static var pendingSeconds: Double { FixedChoices.messagesCountdownAnswerPendingSeconds }
    public static var failedSeconds: Double { FixedChoices.messagesCountdownAnswerFailedSeconds }
    public static var ringSide: Double { FixedChoices.messagesCountdownCardRingSide }
    public static var islandRingSide: Double { FixedChoices.messagesCountdownCardIslandRingSide }
    public static var compactRingSide: Double { FixedChoices.messagesCountdownCardCompactRingSide }
    public static var ringLine: Double { FixedChoices.messagesCountdownCardRingLine }
    public static var compactRingLine: Double { FixedChoices.messagesCountdownCardCompactRingLine }
    public static var photoGap: Double { FixedChoices.messagesCountdownCardPhotoGap }
    public static var groupLineChars: Int { FixedChoices.messagesCountdownCardGroupLineChars }
    public static var islandGroupLineChars: Int { FixedChoices.messagesCountdownCardIslandGroupLineChars }
}
