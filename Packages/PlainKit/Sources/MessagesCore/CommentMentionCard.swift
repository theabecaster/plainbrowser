import BrowserCore
import Foundation

/// A card's `mention` member (docs/research/comment-mentions-design.md §2.1): the card tells its
/// recipient they were mentioned in the comment its `url` names. Builds before it ignore the
/// member (protocol §9: unknown members are ignored) and show an ordinary comment card.
public struct CardMention: Equatable, Sendable {
    /// The body member.
    public static let member = "mention"

    /// The `page` member as sent, when it is a string. Never used before
    /// `CommentMentionRules.page(_:host:)` accepts it.
    public let page: String?

    public init(page: String?) {
        self.page = page
    }

    /// Nil unless `json` is an object. A `page` of another type reads as none: inside `mention`,
    /// a wrong type never makes the body `malformed`.
    init?(json: JSONValue) {
        guard case .object = json else { return nil }
        if case .string(let s)? = json.member("page") { page = s } else { page = nil }
    }
}

/// What a mention card opens: the comment's thread, the comment, and the page when it passed.
public struct CommentMentionTarget: Equatable, Sendable {
    public var host: String
    public var comment: UUID
    /// The exact page the writer kept; nil opens `https://<host>/`.
    public var page: URL?

    public init(host: String, comment: UUID, page: URL?) {
        self.host = host
        self.comment = comment
        self.page = page
    }

    /// `<host>/<comment id>`: the notification row's `plain.cm` (design §3).
    public var routeKey: String { host + "/" + comment.uuidString.lowercased() }

    /// Reads a `plain.cm` value back; nil for anything Plain did not write.
    public static func parse(routeKey: String) -> (host: String, comment: UUID)? {
        let parts = routeKey.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, CommentHost.isKey(String(parts[0])), let id = UUID(uuidString: String(parts[1])),
              id.uuidString.lowercased() == parts[1] else { return nil }
        return (String(parts[0]), id)
    }
}

/// The sender's and the recipient's rules for a mention card (design §2.1). Pure: no clock, no
/// files, no network. The recipient never fetches anything to check a card.
public enum CommentMentionRules {
    /// A page both sides accept: a string of printable ASCII (an address as Plain sends one; a
    /// string the URL parser would have to escape is not), `https`, at most
    /// `FixedChoices.commentMentionPageBytes` bytes, no user name or password, no fragment, and
    /// in the comment's own thread (`CommentHost.key` equal to `host`). Nil otherwise: the card
    /// then opens the host's root.
    public static func page(_ raw: String?, host: String) -> URL? {
        guard let raw, !raw.isEmpty, raw.utf8.count <= FixedChoices.commentMentionPageBytes,
              raw.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }), !raw.contains("#"),
              let url = URL(string: raw), url.scheme?.lowercased() == "https", url.absoluteString == raw,
              url.user(percentEncoded: true) == nil, url.password(percentEncoded: true) == nil, url.fragment(percentEncoded: true) == nil,
              CommentHost.key(for: url) == host
        else { return nil }
        return url
    }

    /// The `page` a writer's phone sends (design §2.1, D3): the address it was given (already
    /// cleaned as Send in Plain cleans one, the article's under Reader), when it passes `page`.
    /// A private tab never gives one: Site Comments has no private thread.
    public static func sendablePage(_ url: URL?, host: String, isPrivate: Bool) -> String? {
        guard !isPrivate, let url else { return nil }
        let raw = url.absoluteString
        return page(raw, host: host) == nil ? nil : raw
    }

    /// Rules (a) and (b): the card's `url` names a comment (`SiteCommentLink.target`) and it
    /// carries `mention` as an object. Its `page` only when `page(_:host:)` accepts it. Rule (c),
    /// the conversation, is the caller's (`isMentionCard`).
    public static func target(of card: CardData) -> CommentMentionTarget? {
        guard let mention = card.mention, let url = URL(string: card.url), let named = SiteCommentLink.target(of: url) else { return nil }
        return CommentMentionTarget(host: named.host, comment: named.comment, page: page(mention.page, host: named.host))
    }

    /// The same, from what a store keeps of a card: its `url` and its `mention` member.
    public static func target(url: String?, mention: CardMention?) -> CommentMentionTarget? {
        guard let mention, let url = url.flatMap(URL.init(string:)), let named = SiteCommentLink.target(of: url) else { return nil }
        return CommentMentionTarget(host: named.host, comment: named.comment, page: page(mention.page, host: named.host))
    }

    /// Rule (c): a mention card only in an accepted DM, never a request either way, from a sender
    /// who is not blocked. Anything else, a group included, is an ordinary comment card.
    public static func isMentionCard(isDM: Bool, isAccepted: Bool, isRequest: Bool, senderBlocked: Bool) -> Bool {
        isDM && isAccepted && !isRequest && !senderBlocked
    }

    /// The name a post sends for a mention (design §1.1, "Name rules"; the server's
    /// `mentionNameOK`): 1 to `FixedChoices.commentMentionNameScalars` scalars, no white space at
    /// an end, one line, no forbidden character, no link as comments read links. Nil sends no
    /// `name` (readers then see `@handle`); the handle is never sent as a name.
    public static func sendableName(_ name: String?) -> String? {
        guard let name, !name.isEmpty, name.unicodeScalars.count <= FixedChoices.commentMentionNameScalars,
              let first = name.unicodeScalars.first, let last = name.unicodeScalars.last,
              !first.properties.isWhitespace, !last.properties.isWhitespace,
              !name.unicodeScalars.contains(where: isForbiddenInName), CommentLinks.links(in: name).isEmpty
        else { return nil }
        return name
    }

    /// A line break, a control or a direction mark: the server's `forbiddenRune`, plus every
    /// line end, since a name is one line.
    private static func isForbiddenInName(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x0A, 0x2028, 0x2029: true
        case 0x00...0x1F, 0x7F...0x9F: true
        case 0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFEFF: true
        default: false
        }
    }

    /// A card for a comment older than `FixedChoices.commentMentionWindow` (by its UUIDv7 time)
    /// must not wake anyone: its row is passive and silent (design §2.2 step 4).
    public static func isLate(comment: UUID, nowMs: UInt64) -> Bool {
        guard let id = ID16(uuidString: comment.uuidString.lowercased()), let made = Identifiers.clientIDTimestamp(id) else { return false }
        return nowMs > made && nowMs - made > UInt64(FixedChoices.commentMentionWindow * 1000)
    }
}
