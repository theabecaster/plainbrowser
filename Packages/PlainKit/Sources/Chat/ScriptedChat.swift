#if DEBUG
import BrowserCore
import CryptoKit
import Foundation
import Synchronization

/// A stand-in chat server for tests, simulator UI tests (`-PlainTestChat`) and previews: fixed
/// sites and threads in memory, no network. Every answer is the same on every run except the
/// times, which are set back from `now`, so ages read naturally ("2 min").
///
/// The sites (`Site`):
/// - `example.com`: a site thread with replies, a deleted message, a hidden one and one from a
///   deleted account; a listed page thread (`pageA`); an unlisted one reached by its page's hash
///   only (`pageB`); a locked one; and a removed one (`Thread.removed` throws `removed`).
/// - `long.example`: a site thread with 120 messages, for paging back.
/// - `quiet.example` (and any site not listed): open, nobody has talked.
/// - `blocked.example`: the owner opted out.
/// - `broken.example`: the server fails (`ChatError.unavailable`).
///
/// A live subscription follows the consumption contract (`ChatService`): `.connected`, the people
/// here, and for a live thread one new message `liveDelay` later; it stays open until cancelled.
public struct ScriptedChat: ChatService {
    public enum Site {
        public static let example = "example.com"
        public static let long = "long.example"
        public static let quiet = "quiet.example"
        public static let blocked = "blocked.example"
        public static let broken = "broken.example"
    }

    public enum Thread {
        public static let site = "exSite0001"
        public static let pageA = "exPageA001"
        public static let pageB = "exPageB001"
        public static let locked = "exLock0001"
        public static let removed = "exGone0001"
        public static let long = "longSite01"
    }

    /// Page keys of `example.com`'s page threads, as `ChatKey` makes them.
    public enum PageKey {
        public static let pageA = "/2026/11/29/story"
        public static let pageB = "/watch?v=abc"
        public static let locked = "/notes/closed"
    }

    /// The live message every connection gets `liveDelay` after it opens.
    public static let liveMessageBody = "Just got here, reading along."

    private let latency: Duration
    private let liveDelay: Duration
    private let sleeper: any ChatSleeping
    private let now: Date
    /// The scripted server's state, shared by reads and live connections: a message posted live
    /// is in the next page read, and is posted once per thread for the stand-in's life.
    private let server: ScriptedServer

    /// `latency` before each read answers, so a loading state shows for a moment.
    public init(
        latency: Duration = .milliseconds(120), liveDelay: Duration = .seconds(1),
        sleeper: any ChatSleeping = ChatTaskSleeper(), now: Date = Date()
    ) {
        self.latency = latency
        self.liveDelay = liveDelay
        self.sleeper = sleeper
        self.now = now
        server = ScriptedServer(Self.script(now: now))
    }

    /// `urlHash` of a page (contract: SHA-256 of `site + "\n" + pathKey`, lowercase hex).
    public static func urlHash(site: String, pathKey: String) -> String {
        SHA256.hash(data: Data((site + "\n" + pathKey).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public func siteRoom(site: String, isPrivate: Bool) async throws -> ChatSiteRoom {
        guard ChatClient.allowsChat(isPrivate: isPrivate), ChatWire.isSite(site) else { throw ChatError.ineligible }
        try await sleeper.sleep(for: latency)
        let threads = server.threads
        switch site {
        case Site.example:
            return ChatSiteRoom(
                site: site, state: .open,
                siteThread: threads[Thread.site]?.summary,
                threads: [Thread.pageA, Thread.locked].compactMap { threads[$0]?.summary },
                pageHashes: [
                    Self.urlHash(site: site, pathKey: PageKey.pageA): Thread.pageA,
                    Self.urlHash(site: site, pathKey: PageKey.pageB): Thread.pageB,
                    Self.urlHash(site: site, pathKey: PageKey.locked): Thread.locked,
                ]
            )
        case Site.long:
            return ChatSiteRoom(site: site, state: .open, siteThread: threads[Thread.long]?.summary)
        case Site.blocked:
            return ChatSiteRoom(site: site, state: .blocked)
        case Site.broken:
            throw ChatError.unavailable
        default:
            return ChatSiteRoom(site: site, state: .open)
        }
    }

    public func thread(id: String, before: Int?, limit: Int, isPrivate: Bool) async throws -> ChatThreadPage {
        guard ChatClient.allowsChat(isPrivate: isPrivate) else { throw ChatError.ineligible }
        try await sleeper.sleep(for: latency)
        if id == Thread.removed { throw ChatError.removed }
        guard let (thread, all) = server.thread(id) else { throw ChatError.notFound }
        let limit = min(max(1, limit), FixedChoices.chatPageSize)
        let below = before.map { before in all.filter { $0.seq < before } } ?? all
        let page = Array(below.suffix(limit))
        return ChatThreadPage(thread: thread, messages: page, hasMore: below.count > page.count, here: 2)
    }

    /// Follows the consumption contract (`ChatService`) as the server does: `.connected`, the
    /// people here, then, for a live thread not posted to yet, one new message `liveDelay` later,
    /// added to the history reads return; nothing is replayed. Locked threads get no new message.
    /// Messages go through the same gap check as the real connection.
    public func withSubscription<R>(
        thread id: String, isPrivate: Bool, isolation: isolated (any Actor)?, _ body: (ChatSubscription) async throws -> R
    ) async throws -> R {
        guard ChatClient.allowsChat(isPrivate: isPrivate) else {
            return try await withFailedSubscription(.ineligible, isolation: isolation, body)
        }
        if id == Thread.removed { return try await withFailedSubscription(.removed, isolation: isolation, body) }
        guard let (thread, _) = server.thread(id) else {
            return try await withFailedSubscription(.notFound, isolation: isolation, body)
        }
        let feed = LiveFeed(buffer: LiveBuffer(capacity: FixedChoices.chatLiveBufferSize), cursor: LiveCursor())
        let sleeper = sleeper
        let liveDelay = liveDelay
        let now = now
        let server = server
        return try await withLiveSubscription(feed: feed, producer: {
            feed.cursor.reloadDue()
            feed.deliver(.connected)
            feed.deliver(.here(count: 2))
            do {
                if thread.state == .live, server.claimLivePost(id) {
                    try await sleeper.sleep(for: liveDelay)
                    let author = ChatAuthor(id: "u-maya", handle: "maya")
                    let message = server.post(to: id) { seq in
                        ChatMessage(seq: seq, author: author, body: Self.liveMessageBody, createdAt: now)
                    }
                    if feed.cursor.accept(message.seq) == .gap { feed.deliver(.resync) }
                    feed.deliver(.message(message))
                    feed.deliver(.here(count: 3))
                }
                // Open until the scope ends, as a quiet room is.
                while true { try await sleeper.sleep(for: .seconds(3_600)) }
            } catch {
                feed.buffer.finish()
            }
        }, isolation: isolation, body)
    }

    public func dropCache() async {}

    // MARK: The script

    private static func script(now: Date) -> (threads: [String: ChatThread], messages: [String: [ChatMessage]]) {
        let site = Site.example
        let maya = ChatAuthor(id: "u-maya", handle: "maya")
        let sam = ChatAuthor(id: "u-sam", handle: "sam_k")
        let jo = ChatAuthor(id: "u-jo", handle: "jo")
        let lee = ChatAuthor(id: "u-lee", handle: "lee.writes")
        func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }

        let siteMessages = [
            ChatMessage(seq: 1, author: maya, body: "Anyone else find the new layout easier to read?", createdAt: ago(180)),
            ChatMessage(seq: 2, author: sam, body: "Much better on the phone. The old one cut the photos off.", createdAt: ago(170), replyTo: 1),
            ChatMessage(seq: 3, author: nil, body: nil, createdAt: ago(150), isDeleted: true),
            ChatMessage(seq: 4, author: jo, body: "This one was hidden after reports.", createdAt: ago(120), isHidden: true),
            ChatMessage(seq: 5, author: nil, body: "Posted from an account that is gone now.", createdAt: ago(60)),
            ChatMessage(seq: 6, author: lee, body: "The dark pages work well here too.", createdAt: ago(12), replyTo: 1),
            ChatMessage(seq: 7, author: maya, body: "Is the comments section coming back?", createdAt: ago(2)),
        ]
        let pageAMessages = [
            ChatMessage(seq: 1, author: lee, body: "Great piece. The part about the harbour was new to me.", createdAt: ago(300)),
            ChatMessage(seq: 2, author: maya, body: "Same. Anyone know where the photos are from?", createdAt: ago(240), replyTo: 1),
            ChatMessage(seq: 3, author: sam, body: "The credits at the bottom say the city archive.", createdAt: ago(30), replyTo: 1),
        ]
        let pageBMessages = [
            ChatMessage(seq: 1, author: sam, body: "Starting a thread here so we can talk about it.", createdAt: ago(5)),
        ]
        let lockedMessages = [
            ChatMessage(seq: 1, author: jo, body: "Notes for the meeting.", createdAt: ago(2_000)),
            ChatMessage(seq: 2, author: lee, body: "Thanks, closing this one.", createdAt: ago(1_900)),
        ]
        let longMessages = (1...120).map { seq in
            ChatMessage(
                seq: seq, author: seq.isMultiple(of: 2) ? maya : sam, body: "Message \(seq) in a long thread.",
                createdAt: ago(Double(121 - seq) * 10)
            )
        }

        func thread(
            _ id: String, _ kind: ChatThreadSummary.Kind, site: String, title: String?, displayURL: String?,
            _ messages: [ChatMessage], state: ChatThread.State = .live, listed: Bool = true
        ) -> ChatThread {
            let posters = Set(messages.map { $0.author?.id ?? "gone" }).count
            return ChatThread(
                summary: ChatThreadSummary(
                    id: id, kind: kind, site: site, title: title, displayURL: displayURL,
                    lastMessageAt: messages.last?.createdAt ?? now, messageCount: messages.count, posterCount: posters
                ),
                state: state, isListed: listed, createdAt: messages.first?.createdAt ?? now
            )
        }

        let threads = [
            thread(Thread.site, .site, site: site, title: nil, displayURL: nil, siteMessages),
            thread(
                Thread.pageA, .page, site: site, title: "A story about the sea",
                displayURL: "example.com/2026/11/29/story", pageAMessages
            ),
            thread(Thread.pageB, .page, site: site, title: "A video", displayURL: nil, pageBMessages, listed: false),
            thread(
                Thread.locked, .page, site: site, title: "Meeting notes", displayURL: "example.com/notes/closed",
                lockedMessages, state: .locked
            ),
            thread(Thread.long, .site, site: Site.long, title: nil, displayURL: nil, longMessages),
        ]
        return (
            Dictionary(uniqueKeysWithValues: threads.map { ($0.id, $0) }),
            [
                Thread.site: siteMessages, Thread.pageA: pageAMessages, Thread.pageB: pageBMessages,
                Thread.locked: lockedMessages, Thread.long: longMessages,
            ]
        )
    }
}

/// The scripted server's threads and messages, changed by live posts.
private final class ScriptedServer: Sendable {
    private struct State {
        var threads: [String: ChatThread]
        var messages: [String: [ChatMessage]]
        var posted: Set<String> = []
    }

    private let state: Mutex<State>

    init(_ script: (threads: [String: ChatThread], messages: [String: [ChatMessage]])) {
        state = Mutex(State(threads: script.threads, messages: script.messages))
    }

    var threads: [String: ChatThread] { state.withLock(\.threads) }

    func thread(_ id: String) -> (ChatThread, [ChatMessage])? {
        state.withLock { state in
            guard let thread = state.threads[id], let messages = state.messages[id] else { return nil }
            return (thread, messages)
        }
    }

    /// True once per thread: the first live connection to it posts.
    func claimLivePost(_ id: String) -> Bool {
        state.withLock { $0.posted.insert(id).inserted }
    }

    /// Adds the message `make` builds for the next seq, and keeps the thread's summary in step.
    func post(to id: String, _ make: (Int) -> ChatMessage) -> ChatMessage {
        state.withLock { state in
            let message = make((state.messages[id]?.last?.seq ?? 0) + 1)
            state.messages[id, default: []].append(message)
            if var thread = state.threads[id] {
                thread.summary.messageCount += 1
                thread.summary.lastMessageAt = message.createdAt
                state.threads[id] = thread
            }
            return message
        }
    }
}
#endif
