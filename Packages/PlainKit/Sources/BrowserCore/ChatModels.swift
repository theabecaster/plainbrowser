import Foundation

// Site chat (docs/research/site-chat.md): the plain values the client (Chat), the chat screen
// (FeatureUI) and the shell share. They follow the wire contract (docs/research/site-chat-api.md)
// field for field, with Swift names; the Chat target decodes the JSON into them. Times are `Date`s
// made from the contract's milliseconds since 1970.

/// A thread as the site's room lists it: enough to label a row and open it.
public struct ChatThreadSummary: Sendable, Equatable, Hashable, Identifiable {
    public enum Kind: Sendable, Equatable, Hashable {
        /// The site's own thread (`nytimes.com`).
        case site
        /// One page of the site.
        case page
    }

    /// The server's thread id: 10 characters of `[0-9A-Za-z]`.
    public let id: String
    public var kind: Kind
    /// The site key the thread belongs to.
    public var site: String
    /// The page's title; nil for the site thread or when the first poster's page had none.
    public var title: String?
    /// The page's address to show; nil for a page whose address must not be published.
    public var displayURL: String?
    public var lastMessageAt: Date
    public var messageCount: Int
    public var posterCount: Int

    public init(
        id: String, kind: Kind, site: String, title: String? = nil, displayURL: String? = nil,
        lastMessageAt: Date, messageCount: Int, posterCount: Int
    ) {
        self.id = id
        self.kind = kind
        self.site = site
        self.title = title
        self.displayURL = displayURL
        self.lastMessageAt = lastMessageAt
        self.messageCount = messageCount
        self.posterCount = posterCount
    }
}

/// A thread opened by id: its summary plus what decides how it shows.
public struct ChatThread: Sendable, Equatable, Identifiable {
    public enum State: Sendable, Equatable {
        /// Open for reading and, from phase 2, posting.
        case live
        /// Readable, closed to new posts.
        case locked
        /// Taken down; nothing in it shows.
        case removed
    }

    public var summary: ChatThreadSummary
    public var state: State
    /// Whether the site's room lists it (after a second person posts; never for person pages).
    public var isListed: Bool
    public var createdAt: Date

    public var id: String { summary.id }

    public init(summary: ChatThreadSummary, state: State, isListed: Bool, createdAt: Date) {
        self.summary = summary
        self.state = state
        self.isListed = isListed
        self.createdAt = createdAt
    }
}

/// Who wrote a message: a handle, nothing else.
public struct ChatAuthor: Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public var handle: String

    public init(id: String, handle: String) {
        self.id = id
        self.handle = handle
    }
}

/// One message in a thread.
public struct ChatMessage: Sendable, Equatable, Identifiable {
    /// The message's place in its thread: starts at 1 and rises by one per message.
    public let seq: Int
    /// Nil for a deleted account and for a deleted message.
    public var author: ChatAuthor?
    /// Nil when the message is deleted.
    public var body: String?
    public var createdAt: Date
    /// The top-level message this one answers, by `seq`; nil for a top-level message.
    public var replyTo: Int?
    public var isDeleted: Bool
    /// Reports put it behind a tap; the body is still there.
    public var isHidden: Bool

    public var id: Int { seq }

    public init(
        seq: Int, author: ChatAuthor?, body: String?, createdAt: Date, replyTo: Int? = nil,
        isDeleted: Bool = false, isHidden: Bool = false
    ) {
        self.seq = seq
        self.author = author
        self.body = body
        self.createdAt = createdAt
        self.replyTo = replyTo
        self.isDeleted = isDeleted
        self.isHidden = isHidden
    }
}

/// What a tap on Chat gets for a site (`GET /v1/s/{site}`): the site thread, the listed page
/// threads, and a lookup from each live page thread's `urlHash` to its id. The app hashes its own
/// page key and looks it up here, so the server never learns the page.
public struct ChatSiteRoom: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        case open
        /// The owner opted out, or the site is in a blocked category. A blocked room is empty.
        case blocked
    }

    public var site: String
    public var state: State
    public var siteThread: ChatThreadSummary?
    /// Listed page threads, newest activity first.
    public var threads: [ChatThreadSummary]
    /// Every page thread on the site that is not removed (live or locked), listed or not, up to
    /// the server's 2,000 most active: lowercase hex `urlHash` to thread id.
    public var pageHashes: [String: String]

    public init(
        site: String, state: State, siteThread: ChatThreadSummary? = nil, threads: [ChatThreadSummary] = [],
        pageHashes: [String: String] = [:]
    ) {
        self.site = site
        self.state = state
        self.siteThread = siteThread
        self.threads = threads
        self.pageHashes = pageHashes
    }

    /// The thread id for a page, by its `urlHash` (any case); nil when the page has no thread.
    public func threadID(forURLHash urlHash: String) -> String? {
        pageHashes[urlHash.lowercased()]
    }

    /// Whether there is anything to read: false for a blocked room and for a site nobody talked on.
    public var hasThreads: Bool {
        siteThread != nil || !threads.isEmpty || !pageHashes.isEmpty
    }
}

/// One page of a thread's messages (`GET /v1/t/{id}`), ascending by `seq`.
public struct ChatThreadPage: Sendable, Equatable {
    public var thread: ChatThread
    public var messages: [ChatMessage]
    /// Older messages exist below the first one here.
    public var hasMore: Bool
    /// People with the thread open now (0 until the server counts them).
    public var here: Int

    public init(thread: ChatThread, messages: [ChatMessage], hasMore: Bool, here: Int = 0) {
        self.thread = thread
        self.messages = messages
        self.hasMore = hasMore
        self.here = here
    }
}

/// Something that happened in an open thread, from its live connection. See `ChatService` for
/// how a screen consumes them.
public enum ChatLiveEvent: Sendable, Equatable {
    /// The live connection opened (first time or again). Load the newest page now and merge it by
    /// `seq`: it repairs anything missed while away, deletions and hidden changes included.
    case connected
    /// The connection dropped and is trying again; live updates are paused meanwhile. Show the
    /// thread as it is, with a quiet note.
    case reconnecting
    /// A new message (or one missed while away, on reconnect).
    case message(ChatMessage)
    case deleted(seq: Int)
    /// Reports hid the message, or a review showed it again.
    case hidden(seq: Int, isHidden: Bool)
    /// People with the thread open now.
    case here(count: Int)
    /// The thread was locked, reopened or removed. After `.removed` the connection ends.
    case state(ChatThread.State)
    /// What the screen has may be incomplete: load the newest page again, as for `.connected`.
    /// Sent when the server was too far behind to replay, when a frame was unreadable or skipped a
    /// `seq`, and when the screen fell too far behind reading. Live events go on after it.
    case resync
}

/// Why a chat request failed. The app shows its own words for each case, never server text.
public enum ChatError: Error, Sendable, Equatable {
    // The contract's error codes.
    case notFound
    case ineligible
    case blockedSite
    case removed
    case unauthorized
    /// Too many requests; `retryAfter` from the `Retry-After` header when the server sent one.
    case rateLimited(retryAfter: Duration?)
    case tooLong
    case held
    case badRequest
    // The app's own.
    /// No connection to the internet.
    case offline
    /// The server took longer than the client waits.
    case timedOut
    /// The server can't be reached or failed (no such host, refused, 5xx and its `internal`).
    case unavailable
    /// The server answered something the client can't read.
    case badResponse

    /// Whether trying the same request again later may work. The others need something to change
    /// first (the thread is gone, the site opted out, the request itself is wrong).
    public var isTransient: Bool {
        switch self {
        case .offline, .timedOut, .unavailable, .badResponse, .rateLimited: true
        case .notFound, .ineligible, .blockedSite, .removed, .unauthorized, .tooLong, .held, .badRequest: false
        }
    }
}
