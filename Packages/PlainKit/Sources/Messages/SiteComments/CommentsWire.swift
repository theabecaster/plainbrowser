import BrowserCore
import Foundation

// Site Comments on the wire (docs/research/site-comments.md, section 11; docs/messages-api.md,
// "Site Comments"). Plain values, decoded off the main thread.

/// One comment or reply as the server answers it.
public struct Comment: Hashable, Sendable {
    public let id: UUID
    /// The author's account; nil for a deleted parent ("Deleted comment").
    public var authorID: String?
    /// Lowercase, without `@`.
    public var handle: String?
    /// Replies only: the top-level comment it is under.
    public var parentID: UUID?
    /// Replies only: the handle replied to, when that account still exists.
    public var replyToHandle: String?
    public var body: String
    public var created: Date
    public var likeCount: Int
    public var replyCount: Int
    public var isDeleted: Bool
    /// The friends this comment mentions, as the server stored them (comment mentions,
    /// docs/research/comment-mentions-design.md §1.1). Nil when the answer had no `mentions`
    /// member (the feature off, an older server): no card may go for it.
    public var mentions: [CommentMention]?
    /// The site's owner hid it: it is listed under "Hidden by" the site, not in the thread.
    public var isHidden: Bool

    public init(
        id: UUID, authorID: String?, handle: String?, parentID: UUID? = nil, replyToHandle: String? = nil, body: String,
        created: Date, likeCount: Int = 0, replyCount: Int = 0, isDeleted: Bool = false, mentions: [CommentMention]? = nil,
        isHidden: Bool = false
    ) {
        self.id = id
        self.authorID = authorID
        self.handle = handle
        self.parentID = parentID
        self.replyToHandle = replyToHandle
        self.body = body
        self.created = created
        self.likeCount = likeCount
        self.replyCount = replyCount
        self.isDeleted = isDeleted
        self.mentions = mentions
        self.isHidden = isHidden
    }
}

/// One stored mention of a comment (design §1.1): the friend's account, their current handle,
/// where the words `@handle` sit in the body (UTF-16 units), and the name the writer's phone knew
/// at Post. A missing name shows the handle.
public struct CommentMention: Hashable, Sendable {
    /// Lowercase.
    public var accountID: String
    /// The current handle, lowercase, without `@`.
    public var handle: String?
    public var start: Int
    public var length: Int
    public var name: String?

    public init(accountID: String, handle: String?, start: Int, length: Int, name: String?) {
        self.accountID = accountID
        self.handle = handle
        self.start = start
        self.length = length
        self.name = name
    }

    public var range: NSRange { NSRange(location: start, length: length) }
}

/// One mention a post sends (design §1.1, "On the wire"): the friend's account, the range of
/// their `@handle` in the body as sent (UTF-16 units), and their name when it passes the name
/// rules (`CommentMentionRules.sendableName`); never the handle as a name.
public struct CommentMentionOut: Hashable, Sendable {
    public var accountID: String
    public var start: Int
    public var length: Int
    public var name: String?

    public init(accountID: String, start: Int, length: Int, name: String?) {
        self.accountID = accountID
        self.start = start
        self.length = length
        self.name = name
    }
}

/// A thread's switch, from a read's `mode`.
public enum CommentsMode: String, Sendable {
    case open
    /// One comment per account every 10 minutes on this host.
    case slow
    /// The owner switched this host off.
    case off
    /// The site's owner asked for Site Comments off: the server's list, never a copy on the phone.
    case optedOut = "opted_out"
    /// The list shows; nobody posts, replies or likes.
    case readOnly = "read_only"
    case globalOff = "global_off"

    /// There is no thread to show.
    public var isOff: Bool { self == .off || self == .optedOut || self == .globalOff }
}

/// A read's answer.
public struct CommentsReadAnswer: Sendable {
    public var mode: CommentsMode
    /// Newest first.
    public var comments: [Comment]
    /// The next page's cursor; nil at the end.
    public var next: String?
    /// The first page only: older top-level comments as (author tag, comment id), newest first.
    public var index: [CommentIndexEntry]
    /// The thread's answer said `"mentions": true`: the server stores mentions now, so the field
    /// may offer them (design §1.1). False with the feature off or from an older server.
    public var mentionsOn = false
    /// The first page only: this server takes site claims. False from a server without them, and
    /// then nothing offers one.
    public var hasSiteTools = false
    /// The first page only: the site's owner can hide comments here (site claims, docs/research/
    /// site-claim-design.md §3.4). Never who.
    public var isClaimed = false
    /// The first page only: how many comments the owner hid.
    public var hiddenCount = 0
    /// The first page only: the comment the owner pinned. It also keeps its place in the pages.
    public var pinned: Comment?
}

/// A comment the site's owner hid; for a reply, with the comment it is under.
public struct CommentHiddenEntry: Sendable {
    public var comment: Comment
    public var parent: Comment?
}

/// What a site's owner does to one comment.
public enum CommentOwnerAct: String, Sendable { case hide, pin }

/// `one`'s answer: the comment, its parent for a reply, and the thread's mentions mark (`"mentions": true`; an older server's answer has none).
public struct CommentsOneAnswer: Sendable {
    public var comment: Comment
    public var parent: Comment?
    public var mentionsOn: Bool
}

/// One record of a first page's index: 4 bytes of the author's tag for this host, then the id.
public struct CommentIndexEntry: Hashable, Sendable {
    public let tag: UInt32
    public let id: UUID
}

/// Why a Site Comments call gave no answer.
public enum CommentsError: Error, Hashable, Sendable {
    /// No network, or the server did not answer.
    case offline
    /// The server answered something this build does not act on.
    case server
    /// There is no thread: host off, opted out, or off everywhere.
    case off(CommentsMode)
    case readOnly
    case notSignedIn
    case banned
    /// The comment, or its parent, is gone.
    case notFound
    case blockedText, linksNotAllowed, tooManyLinks, blockedLink, duplicate
    /// A limit, with the server's `retry_after_s`.
    case limited(seconds: Int)
}

/// One comment that shows this account's name (design §1.4a): its site, who wrote it (the
/// public handle) and when. Never the words, a page or a name.
public struct CommentNameRow: Identifiable, Equatable, Hashable, Sendable {
    public var commentID: UUID
    public var host: String
    public var authorHandle: String
    public var createdAt: Date
    public var id: UUID { commentID }

    public init(commentID: UUID, host: String, authorHandle: String, createdAt: Date) {
        self.commentID = commentID
        self.host = host
        self.authorHandle = authorHandle
        self.createdAt = createdAt
    }
}

/// A page of Your Name in Comments: its rows, the next page's cursor, and (first page only) how
/// many there are in all.
public struct CommentNamesPage: Equatable, Sendable {
    public var rows: [CommentNameRow]
    public var cursor: String?
    public var count: Int?

    public init(rows: [CommentNameRow], cursor: String? = nil, count: Int? = nil) {
        self.rows = rows
        self.cursor = cursor
        self.count = count
    }
}

enum CommentsWire {
    /// `GET /v1/comments/mentions`'s answer.
    struct Names: Decodable {
        struct Row: Decodable {
            let comment_id: String
            let host: String
            let author_handle: String
            let created_at: Int64
        }
        let mentions: [Row]
        let cursor: String?
        let count: Int?

        var page: CommentNamesPage {
            CommentNamesPage(
                rows: mentions.compactMap { row in
                    UUID(uuidString: row.comment_id).map {
                        CommentNameRow(commentID: $0, host: row.host, authorHandle: row.author_handle,
                                       createdAt: Date(timeIntervalSince1970: Double(row.created_at) / 1000))
                    }
                },
                cursor: cursor, count: count
            )
        }
    }

    struct Author: Decodable {
        let account_id: String
        let handle: String?
    }

    /// One element of a list, or nil when it does not decode: one broken mention never costs the
    /// comment.
    struct Lossy<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: any Decoder) throws { value = try? T(from: decoder) }
    }

    struct WireMention: Decodable {
        let account_id: String
        let handle: String?
        let s: Int
        let l: Int
        let name: String?
    }

    struct WireComment: Decodable {
        let id: String
        let author: Author?
        let parent_id: String?
        let reply_to_handle: String?
        let body: String?
        let created_at: Int64
        let like_count: Int?
        let reply_count: Int?
        let state: String?
        let mentions: [Lossy<WireMention>]?
        let hidden: Bool?

        var value: Comment? {
            guard let id = UUID(uuidString: id) else { return nil }
            let text = body ?? ""
            return Comment(
                id: id, authorID: author?.account_id.lowercased(), handle: author?.handle,
                parentID: parent_id.flatMap(UUID.init(uuidString:)), replyToHandle: reply_to_handle, body: text,
                created: Date(timeIntervalSince1970: Double(created_at) / 1000), likeCount: max(0, like_count ?? 0),
                replyCount: max(0, reply_count ?? 0), isDeleted: state == "deleted" || author == nil,
                mentions: mentions.map { CommentsWire.mentions($0.compactMap(\.value), body: text) }, isHidden: hidden == true
            )
        }
    }

    /// The stored mentions a reader can use: an account id, a range inside the body; at most
    /// `FixedChoices.commentMentionsPerComment`, one per account, none overlapping. Anything
    /// else is left out alone and its words show plain.
    static func mentions(_ wire: [WireMention], body: String) -> [CommentMention] {
        let units = body.utf16.count
        var out = [CommentMention]()
        var seen = Set<String>()
        for m in wire.prefix(FixedChoices.commentMentionsPerComment) {
            let account = m.account_id.lowercased()
            guard UUID(uuidString: account) != nil, m.s >= 0, m.l > 0, m.s <= units, m.l <= units - m.s,
                  seen.insert(account).inserted,
                  !out.contains(where: { m.s < $0.start + $0.length && $0.start < m.s + m.l })
            else { continue }
            let name = m.name.flatMap { $0.isEmpty ? nil : $0 }
            out.append(CommentMention(accountID: account, handle: m.handle?.lowercased(), start: m.s, length: m.l, name: name))
        }
        return out.sorted { $0.start < $1.start }
    }

    struct Read: Decodable {
        let mode: String
        let comments: [WireComment]?
        let next: String?
        let index: String?
        let mentions: Bool?
        let site_tools: Bool?
        let claimed: Bool?
        let hidden_count: Int?
        let pinned: Lossy<WireComment>?
    }

    /// `POST /v1/comments/hidden`.
    struct Hidden: Decodable {
        struct Entry: Decodable {
            let comment: WireComment
            let parent: WireComment?
        }
        let entries: [Lossy<Entry>]
        let next: String?
    }

    /// The answer to a hide or a pin.
    struct OwnerActed: Decodable {
        let hidden_count: Int
    }

    struct Replies: Decodable {
        let replies: [WireComment]
        let next: String?
    }

    struct Get: Decodable {
        let comments: [WireComment]
    }

    struct One: Decodable {
        let comment: WireComment
        let parent: WireComment?
        let mentions: Bool?
    }

    /// `GET /v1/comments/{id}/mine`.
    struct Mine: Decodable {
        let present: Bool
    }

    struct Like: Decodable {
        let like_count: Int
        let liked: Bool
    }

    /// `GET /v1/comments/liked`.
    struct Liked: Decodable {
        let liked: [String]
        let next: String?
    }

    struct Failure: Decodable {
        let error: String
        let retry_after_s: Int?
    }

    /// A post's `mentions` member (design §1.1): `name` only when there is one.
    static func json(_ mentions: [CommentMentionOut]) -> [[String: Any]] {
        mentions.map { m in
            var o: [String: Any] = ["account_id": m.accountID.lowercased(), "s": m.start, "l": m.length]
            if let name = m.name { o["name"] = name }
            return o
        }
    }

    /// The index's records: base64url without padding, 20 bytes each (tag, then id).
    static func index(_ text: String?) -> [CommentIndexEntry] {
        guard let text, let data = base64URL(text), data.count % 20 == 0 else { return [] }
        let bytes = [UInt8](data)
        return stride(from: 0, to: bytes.count, by: 20).map { start in
            let tag = bytes[start..<start + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            let b = Array(bytes[start + 4..<start + 20])
            let id = UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
            return CommentIndexEntry(tag: tag, id: id)
        }
    }

    static func base64URL(_ text: String) -> Data? {
        var s = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s.append("=") }
        return Data(base64Encoded: s)
    }

    /// The error a refused request names (docs/research/site-comments.md, section 11).
    static func error(status: Int, body: Data) -> CommentsError {
        let failure = try? JSONDecoder().decode(Failure.self, from: body)
        switch failure?.error {
        case "comments_off": return .off(.off)
        case "read_only": return .readOnly
        case "blocked_text", "malformed", "too_large": return .blockedText
        case "links_not_allowed": return .linksNotAllowed
        case "too_many_links": return .tooManyLinks
        case "blocked_link": return .blockedLink
        case "duplicate": return .duplicate
        case "rate_limited", "host_busy": return .limited(seconds: max(1, failure?.retry_after_s ?? 60))
        case "account_banned": return .banned
        case "not_found": return .notFound
        case "session_invalid", "device_required", "handle_required": return .notSignedIn
        default: return status == 404 ? .notFound : .server
        }
    }
}
