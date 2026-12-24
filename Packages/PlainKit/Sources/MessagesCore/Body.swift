import Foundation

/// Text rules of protocol §9: NFC, no C0 or C1 controls except U+000A, no bidi controls. Senders
/// apply them before sealing and recipients before display; length limits count Unicode scalars
/// after that.
public enum MessageText {
    static func isStripped(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x0A: false
        case 0x00...0x1F, 0x80...0x9F: true
        case 0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069: true
        default: false
        }
    }

    public static func sanitized(_ s: String) -> String {
        var scalars = String.UnicodeScalarView()
        for u in s.unicodeScalars where !isStripped(u) { scalars.append(u) }
        return String(scalars).precomposedStringWithCanonicalMapping
    }

    /// Whether `text` holds `@handle` as protocol §8 "When `ping` stands" defines a mention:
    /// matched ASCII case-insensitively, preceded by the start or a character outside `[a-z0-9._]`,
    /// followed by the end or a character outside `[a-z0-9_]` (so a `.` after the handle ends the mention).
    public static func mentions(handle: String, in text: String) -> Bool {
        let needle = Array(("@" + handle).utf8).map(lower)
        guard needle.count > 1 else { return false }
        let hay = Array(text.utf8)
        guard hay.count >= needle.count else { return false }
        func isHandleByte(_ b: UInt8, dot: Bool) -> Bool {
            let c = lower(b)
            return (c >= UInt8(ascii: "a") && c <= UInt8(ascii: "z")) || (c >= UInt8(ascii: "0") && c <= UInt8(ascii: "9"))
                || c == UInt8(ascii: "_") || (dot && c == UInt8(ascii: "."))
        }
        for start in 0...(hay.count - needle.count) {
            guard (0..<needle.count).allSatisfy({ lower(hay[start + $0]) == needle[$0] }) else { continue }
            if start > 0, isHandleByte(hay[start - 1], dot: true) { continue }
            let end = start + needle.count
            if end < hay.count, isHandleByte(hay[end], dot: false) { continue }
            return true
        }
        return false
    }

    private static func lower(_ b: UInt8) -> UInt8 {
        b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z") ? b + 32 : b
    }
}

/// An attachment ref (protocol §9).
public struct AttachmentRef: Equatable, Sendable {
    public enum MediaType: String, Sendable {
        case heic = "image/heic", jpeg = "image/jpeg", png = "image/png", mp4 = "video/mp4"
    }

    public let id: ID16
    public let key: Data
    public let sha256: Bytes32
    public let size: UInt64
    public let type: MediaType
    public let w: UInt64
    public let h: UInt64
    public let durationMs: UInt64?
    public let expiresAt: UInt64
    public let thumb: Data?

    static let maxThumbBytes = 2048

    init(_ o: JSONObjectReader) throws {
        id = try o.id("id")
        key = try o.bytes32("key").raw
        sha256 = try o.bytes32("sha256")
        size = try o.int("size")
        guard let type = MediaType(rawValue: try o.string("type")) else { throw BodyError.malformed }
        self.type = type
        w = try o.int("w")
        h = try o.int("h")
        // `duration_ms` (video): required for a video, absent otherwise is fine.
        durationMs = type == .mp4 ? try o.int("duration_ms") : try o.optional("duration_ms", o.int)
        expiresAt = try o.int("expires_at")
        if let text = try o.optional("thumb", o.string) {
            // Standard base64 here (the spec says "base64", not base64url).
            guard let d = Data(base64Encoded: text), d.count <= Self.maxThumbBytes else { throw BodyError.malformed }
            thumb = d
        } else {
            thumb = nil
        }
    }
}

/// A file ref (protocol §9 `file`): an attachment of any type, with the name the sender gave it.
/// The same encryption and framing as an attachment ref; no picture members.
public struct FileRef: Equatable, Sendable {
    public let id: ID16
    public let key: Data
    public let sha256: Bytes32
    /// Encrypted bytes, as in an attachment ref.
    public let size: UInt64
    /// A MIME type, `type/subtype`, lowercase, ≤ 127 bytes. Only ever a hint for the icon and the
    /// viewer: the recipient never runs or renders a file by it.
    public let type: String
    /// The file's name, sanitized (§9 text rules), with no `/`, `\` or `:` and no leading dot.
    public let name: String
    public let expiresAt: UInt64

    public static func isMIMETypeString(_ s: String) -> Bool {
        let bytes = Array(s.utf8)
        guard (3...MessagesRules.maxMimeTypeBytes).contains(bytes.count), let slash = bytes.firstIndex(of: UInt8(ascii: "/")),
              slash > 0, slash < bytes.count - 1, bytes.filter({ $0 == UInt8(ascii: "/") }).count == 1
        else { return false }
        // RFC 6838 restricted names, lowercase.
        return bytes.allSatisfy { b in
            (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z")) || (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
                || "/!#$&-^_.+".utf8.contains(b)
        }
    }

    /// Whether a sanitized name is one a recipient can show and save as it is.
    public static func isFileName(_ name: String) -> Bool {
        guard (1...MessagesRules.maxFileNameScalars).contains(name.unicodeScalars.count), !name.hasPrefix("."),
              name.trimmingCharacters(in: .whitespaces) == name
        else { return false }
        return !name.contains(where: { $0 == "/" || $0 == "\\" || $0 == ":" || $0 == "\n" })
    }

    init(_ o: JSONObjectReader) throws {
        id = try o.id("id")
        key = try o.bytes32("key").raw
        sha256 = try o.bytes32("sha256")
        size = try o.int("size")
        let type = try o.string("type")
        guard Self.isMIMETypeString(type) else { throw BodyError.malformed }
        self.type = type
        let name = MessageText.sanitized(try o.string("name"))
        guard Self.isFileName(name) else { throw BodyError.malformed }
        self.name = name
        expiresAt = try o.int("expires_at")
    }
}

public struct CardData: Equatable, Sendable {
    public let url: String
    public let title: String?
    public let caption: String?
    public let author: String?
    public let handle: String?
    public let image: AttachmentRef?
    public let video: Bool?
    public let durationMs: UInt64?
    public let pages: UInt64?
    /// `mention` (comment mentions, docs/research/comment-mentions-design.md §2.1): present, the
    /// card says "you were mentioned in this comment". Nil when absent or not an object: a wrong
    /// type here never makes the body `malformed`, the card is then an ordinary one.
    public let mention: CardMention?

    /// "A `card` with only `url` (and `text`) is a card still being built."
    public var isOnlyURL: Bool {
        title == nil && caption == nil && author == nil && handle == nil && image == nil && video == nil
            && durationMs == nil && pages == nil
    }

    init(_ o: JSONObjectReader) throws {
        url = try o.string("url")
        guard url.utf8.count <= 2048, url.hasPrefix("https://"), url.utf8.count > 8,
              let parsed = URLComponents(string: url), parsed.scheme == "https", !(parsed.host ?? "").isEmpty
        else { throw BodyError.malformed }
        title = try o.optional("title") { try Body.text(o, $0, max: 300, min: 0) }
        caption = try o.optional("caption") { try Body.text(o, $0, max: 1000, min: 0) }
        author = try o.optional("author") { try Body.text(o, $0, max: 100, min: 0) }
        handle = try o.optional("handle") { try Body.text(o, $0, max: 100, min: 0) }
        image = try o.optional("image") { try AttachmentRef(try o.object($0)) }
        video = try o.optional("video", o.bool)
        durationMs = try o.optional("duration_ms", o.int)
        pages = try o.optional("pages", o.int)
        mention = o.value.member(CardMention.member).flatMap(CardMention.init(json:))
    }
}

public enum BodyError: Error, Equatable, Sendable { case malformed }

/// The kinds of protocol §9, by the member `t`.
public enum BodyKind: String, Sendable, CaseIterable {
    case text, card, media, file, reaction, edit, unsend, receipt
    case groupMeta = "group_meta"
    case profile
    case resendRequest = "resend_request"
    case resend, sync, typing

    /// A kind that is a message of its own, as opposed to an effect on one or a control.
    public var isMessage: Bool { self == .text || self == .card || self == .media || self == .file }
}

/// A parsed body (protocol §9). Parsing applies the JSON rules and each kind's member table; a
/// body that breaks either is `malformed`.
public enum Body: Equatable, Sendable {
    case text(text: String, mentions: [ID16])
    case card(CardData, text: String?)
    case media(items: [AttachmentRef], text: String?)
    /// A document (2026-12-07). A build before it shows "This message needs a newer version of
    /// Plain." (§9: an unknown `t` in class `message`).
    case file(FileRef, text: String?)
    case reaction(target: ID16, targetAuthor: ID16, emoji: String, remove: Bool)
    case editText(target: ID16, text: String)
    case editCard(target: ID16, CardData)
    case unsend(target: ID16, targetSeq: UInt64, previous: UnsendPrevious?)
    /// `seq`: a group's `read` only (2026-12-09, group-seen): the conversation `seq` of the
    /// newest message read, the reader's position for every member. Builds before it ignore it.
    case receipt(state: ReceiptState, targets: [ID16], seq: UInt64?)
    case groupMeta(commit: Bytes32, change: GroupMetaChange)
    case profile(name: String, photo: ProfilePhoto)
    case resendRequest(targets: [ID16])
    case resend(ResendOriginal)
    case sync(SyncOp)
    case typing(on: Bool)
    /// A `t` this version does not know (the matrix of §8 says what happens to it).
    case unknown(kind: String)

    public enum ReceiptState: String, Sendable { case delivered, read }

    /// What a `group_meta` changes (protocol §9 `group_meta`): the group's name, or its photo.
    /// One body says one of them, so a name and a photo changed at the same moment by two members
    /// both stand. A body with `name` is the name (the shape every build reads); one without it
    /// is the photo, which a build before group photos refuses as `malformed` and so leaves alone.
    public enum GroupMetaChange: Equatable, Sendable {
        /// Empty: the name was cleared. `of` as for the photo: nil for a change; set, the body
        /// only says the name again (to someone added, to a new phone) and is ordered at that
        /// `seq`, so a name said again late never undoes a newer one.
        case name(String, of: UInt64?)
        /// A photo to fetch, and the SHA-256 of its bytes: the photo's own name, the same when
        /// the same picture is uploaded again under another ref.
        /// `of`: nil for a change. Set, the body only says again what the change at that `seq`
        /// said (to someone added, to a new phone): it is ordered at that `seq`, never above
        /// its own envelope's, so a repeat that arrives late never undoes a newer change.
        case photo(AttachmentRef, hash: Bytes32, of: UInt64?)
        case noPhoto(of: UInt64?)
        /// An ask for the photo, as a build of 2026-12-09 sent it. Read so that it is not
        /// `malformed`, and ignored: nothing asks now and nobody answers.
        case wantPhoto
    }

    /// What a `profile` says about the sender's photo (protocol §9 `profile`): a photo to fetch,
    /// none (`no_avatar`: the sender removed it), or nothing (a profile sent before its photo
    /// could go, or by a build without photos): the photo shown stays.
    public enum ProfilePhoto: Equatable, Sendable {
        case photo(AttachmentRef)
        case none
        case unchanged
    }

    public struct UnsendPrevious: Equatable, Sendable {
        public let seq: UInt64
        public let sender: ID16
        public let text: String
    }

    public struct ResendOriginal: Equatable, Sendable {
        public let clientID: ID16
        public let senderTs: UInt64
        public let membershipVersion: UInt64
        public let envelopeClass: EnvelopeClass
        public let notify: Notify
        public let reply: ReplyTarget?
        /// The original body's exact bytes.
        public let body: Data
    }

    public enum SyncOp: Equatable, Sendable {
        /// `deleteID`: the delete's own id (review r28), the same in the settings record's
        /// `cleared_by`, so a device that sees one delete twice (record and sync, in either order)
        /// erases the Plain Team help log once. Absent from older senders.
        case deleteConversation(conversation: ID16, throughSeq: UInt64, deleteID: ID16? = nil)
        case markUnread(conversation: ID16, unread: Bool)
        case prefs(readReceipts: Bool)
    }

    /// A message's text or caption: what its mention ranges count.
    public var messageText: String? {
        switch self {
        case .text(let t, _): t
        case .card(_, let t), .media(_, let t), .file(_, let t): t
        default: nil
        }
    }

    public var kind: BodyKind? {
        switch self {
        case .text: .text
        case .card: .card
        case .media: .media
        case .file: .file
        case .reaction: .reaction
        case .editText, .editCard: .edit
        case .unsend: .unsend
        case .receipt: .receipt
        case .groupMeta: .groupMeta
        case .profile: .profile
        case .resendRequest: .resendRequest
        case .resend: .resend
        case .sync: .sync
        case .typing: .typing
        case .unknown: nil
        }
    }

    /// A string member, sanitized, with its length in Unicode scalars inside `min...max`.
    static func text(_ o: JSONObjectReader, _ name: String, max: Int, min: Int = 1) throws -> String {
        let s = MessageText.sanitized(try o.string(name))
        guard (min...max).contains(s.unicodeScalars.count) else { throw BodyError.malformed }
        return s
    }

    private static func uniqueIDs(_ o: JSONObjectReader, _ name: String, _ range: ClosedRange<Int>) throws -> [ID16] {
        let ids = try o.ids(name)
        guard range.contains(ids.count), Set(ids).count == ids.count else { throw BodyError.malformed }
        return ids
    }

    public static func parse(_ bytes: Data) throws(BodyError) -> Body {
        do {
            return try parse(try StrictJSON.parse(bytes))
        } catch {
            throw .malformed
        }
    }

    /// Parses a body from an already-parsed `StrictJSON` value without re-parsing the raw bytes.
    public static func parse(_ json: JSONValue) throws(BodyError) -> Body {
        do {
            // "A fraction or exponent is `malformed`": in any member, known or ignored.
            guard !json.hasOtherNumber else { throw BodyError.malformed }
            return try parse(try JSONObjectReader(json))
        } catch {
            throw .malformed
        }
    }

    private static func parse(_ o: JSONObjectReader) throws -> Body {
        let t = try o.string("t")
        guard let kind = BodyKind(rawValue: t) else {
            return .unknown(kind: t)
        }
        switch kind {
        case .text:
            return .text(
                text: try text(o, "text", max: MessagesRules.maxTextScalars),
                mentions: try o.optional("mentions") { try uniqueIDs(o, $0, 0...32) } ?? []
            )
        case .card:
            return .card(try CardData(o), text: try o.optional("text") { try text(o, $0, max: MessagesRules.maxTextScalars, min: 0) })
        case .media:
            let items = try o.array("items").map { try AttachmentRef(try JSONObjectReader($0)) }
            guard (1...10).contains(items.count) else { throw BodyError.malformed }
            return .media(items: items, text: try o.optional("text") { try text(o, $0, max: MessagesRules.maxTextScalars, min: 0) })
        case .file:
            return .file(
                try FileRef(try o.object("file")), text: try o.optional("text") { try text(o, $0, max: MessagesRules.maxTextScalars, min: 0) }
            )
        case .reaction:
            let raw = MessageText.sanitized(try o.string("emoji"))
            // "One grapheme, ≤ 32 bytes"; a recipient that sees more than one shows the first.
            // That grapheme must be an emoji (any-emoji-reactions): letters or words are malformed.
            guard raw.utf8.count <= 32, let first = raw.first, ReactionEmoji.isEmoji(first) else { throw BodyError.malformed }
            return .reaction(
                target: try o.id("target"), targetAuthor: try o.id("target_author"), emoji: String(first),
                remove: try o.bool("remove")
            )
        case .edit:
            let target = try o.id("target")
            switch try o.string("mode") {
            case "text": return .editText(target: target, text: try text(o, "text", max: MessagesRules.maxTextScalars))
            case "card_data": return .editCard(target: target, try CardData(o))
            default: throw BodyError.malformed
            }
        case .unsend:
            let previous = try o.optional("previous") { name -> UnsendPrevious in
                let p = try o.object(name)
                let text = MessageText.sanitized(try p.string("text"))
                guard text.utf8.count <= 500 else { throw BodyError.malformed }
                return UnsendPrevious(seq: try p.int("seq"), sender: try p.id("sender"), text: text)
            }
            return .unsend(target: try o.id("target"), targetSeq: try o.int("target_seq"), previous: previous)
        case .receipt:
            guard let state = ReceiptState(rawValue: try o.string("state")) else { throw BodyError.malformed }
            // A position is a message's `seq`, never 0, and only a `read` has one.
            let seq = try o.optional("seq", o.int)
            if let seq, seq == 0 || state != .read { throw BodyError.malformed }
            return .receipt(state: state, targets: try uniqueIDs(o, "targets", 1...100), seq: seq)
        case .groupMeta:
            let commit = try o.bytes32("commit")
            // A `photo` is an attachment ref wherever it stands (a build before group photos
            // refused a name whose `photo` was not one; this build agrees with it).
            let photo = try o.optional("photo") { try AttachmentRef(try o.object($0)) }
            let of = try o.optional("of", o.int)
            if let of, of == 0 { throw BodyError.malformed }
            if let name = try o.optional("name", { try text(o, $0, max: 64, min: 0) }) {
                return .groupMeta(commit: commit, change: .name(name, of: of))
            }
            if try o.optional("no_photo", o.bool) == true { return .groupMeta(commit: commit, change: .noPhoto(of: of)) }
            if try o.optional("want_photo", o.bool) == true { return .groupMeta(commit: commit, change: .wantPhoto) }
            // Neither a name nor a word about the photo says nothing.
            guard let photo else { throw BodyError.malformed }
            return .groupMeta(commit: commit, change: .photo(photo, hash: try o.bytes32("photo_hash"), of: of))
        case .profile:
            let name = try text(o, "name", max: 64, min: 0)
            if let ref = try o.optional("avatar", { try AttachmentRef(try o.object($0)) }) { return .profile(name: name, photo: .photo(ref)) }
            return .profile(name: name, photo: try o.optional("no_avatar", o.bool) == true ? .none : .unchanged)
        case .resendRequest:
            return .resendRequest(targets: try uniqueIDs(o, "targets", 1...20))
        case .resend:
            let r = try o.object("original")
            guard let c = EnvelopeClass(wireName: try r.string("class")), let n = Notify(wireName: try r.string("notify"))
            else { throw BodyError.malformed }
            let reply = try r.optional("reply") { name -> ReplyTarget in
                let p = try r.object(name)
                return ReplyTarget(clientID: try p.id("client_id"), senderAccount: try p.id("sender_account"))
            }
            let body = try r.data("body_b64")
            let clientID = try r.id("client_id")
            let ts = try r.int("sender_ts")
            // The original was an envelope: its body was 1 to 15,000 bytes and its time its id's.
            guard (1...MessagesRules.maxBodyBytes).contains(body.count), Identifiers.clientIDTimestamp(clientID) == ts
            else { throw BodyError.malformed }
            return .resend(
                ResendOriginal(
                    clientID: clientID, senderTs: ts, membershipVersion: try r.int("membership_version"),
                    envelopeClass: c, notify: n, reply: reply, body: body
                )
            )
        case .sync:
            switch try o.string("op") {
            case "delete_conversation":
                return .sync(.deleteConversation(
                    conversation: try o.id("conversation_id"), throughSeq: try o.int("through_seq"),
                    deleteID: o.has("delete_id") ? try o.id("delete_id") : nil
                ))
            case "mark_unread":
                return .sync(.markUnread(conversation: try o.id("conversation_id"), unread: try o.bool("unread")))
            case "prefs":
                return .sync(.prefs(readReceipts: try o.bool("read_receipts")))
            default: throw BodyError.malformed
            }
        case .typing:
            return .typing(on: try o.bool("on"))
        }
    }
}

/// The complete kind, class and `notify` matrix of protocol §8. Any combination outside it is
/// `malformed`.
public enum EnvelopeMatrix {
    public static func allows(kind: BodyKind?, envelopeClass c: EnvelopeClass, notify n: Notify) -> Bool {
        guard let kind else {
            // An unknown kind.
            switch c {
            case .message: return n == .normal || n == .none
            case .control, .selfCopy: return n == .none
            case .ephemeral: return false
            }
        }
        switch (kind, c) {
        case (.typing, .ephemeral): return n == .none
        case (.typing, _), (_, .ephemeral): return false
        case (.sync, .selfCopy): return n == .none
        case (.sync, _): return false
        case (.resendRequest, .control), (.resend, .control): return n == .none
        case (.resendRequest, _), (.resend, _): return false
        case (_, .selfCopy): return n == .none
        case (.text, .message), (.card, .message), (.media, .message), (.file, .message): return n == .normal || n == .ping
        case (.reaction, .message): return n == .quiet || n == .none
        case (.unsend, .control): return n == .retract || n == .none
        case (.edit, .control), (.receipt, .control), (.groupMeta, .control), (.profile, .control): return n == .none
        default: return false
        }
    }

    /// What the server accepts for a class without seeing the kind (wire §5 check 1).
    public static func serverAllows(envelopeClass c: EnvelopeClass, notify n: Notify) -> Bool {
        switch c {
        case .message: n != .retract
        case .control: n == .none || n == .retract
        case .selfCopy, .ephemeral: n == .none
        }
    }

    /// "When `ping` stands": a recipient keeps `ping` only for a reply to its own message, a
    /// mention that names its account and spells its current handle, or a valid mention range
    /// (`MessageMentions`) that names its account (2026-12-09, group mentions). It never raises
    /// a value.
    ///
    /// - Parameters:
    ///   - ownName: the account's current shown name: a range alerts only when its words are
    ///     that name or `@` and the handle (`MessageMentions.wordsName`).
    ///   - mentionRanges: the body's accepted ranges (`MessageMentions.ranges(inBody:)`).
    ///   - isGroup: ranges count only in a group; a DM's are plain text.
    public static func effectiveNotify(
        _ notify: Notify, header: EnvelopeHeader, body: Body, ownAccount: ID16, ownHandle: String?, ownName: String? = nil,
        mentionRanges: [MentionRange] = [], isGroup: Bool = true
    ) -> Notify {
        guard notify == .ping else { return notify }
        if header.reply?.senderAccount == ownAccount { return .ping }
        // A DM's mentions never alert: the message is already to the reader (design §4.3).
        guard isGroup, header.senderAccount != ownAccount, let text = body.messageText else { return .normal }
        // One set for the old `@handle` rule and the new ranges (design §4.3): an `@handle`
        // inside a web address, or under a range naming someone else, does not alert.
        var listed = [ID16]()
        if case .text(_, let mentions) = body, mentions.contains(ownAccount) { listed = [ownAccount] }
        let ranges = MessageMentions.readerRanges(
            supplied: mentionRanges, text: text, listed: listed, handles: { _ in ownHandle }
        )
        if MessageMentions.mentionsReader(ranges, text: text, account: ownAccount, name: ownName, handle: ownHandle) { return .ping }
        return .normal
    }
}
