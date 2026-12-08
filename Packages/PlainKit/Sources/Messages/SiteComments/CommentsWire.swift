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

    public init(
        id: UUID, authorID: String?, handle: String?, parentID: UUID? = nil, replyToHandle: String? = nil, body: String,
        created: Date, likeCount: Int = 0, replyCount: Int = 0, isDeleted: Bool = false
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

enum CommentsWire {
    struct Author: Decodable {
        let account_id: String
        let handle: String?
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

        var value: Comment? {
            guard let id = UUID(uuidString: id) else { return nil }
            return Comment(
                id: id, authorID: author?.account_id.lowercased(), handle: author?.handle,
                parentID: parent_id.flatMap(UUID.init(uuidString:)), replyToHandle: reply_to_handle, body: body ?? "",
                created: Date(timeIntervalSince1970: Double(created_at) / 1000), likeCount: max(0, like_count ?? 0),
                replyCount: max(0, reply_count ?? 0), isDeleted: state == "deleted" || author == nil
            )
        }
    }

    struct Read: Decodable {
        let mode: String
        let comments: [WireComment]?
        let next: String?
        let index: String?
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
