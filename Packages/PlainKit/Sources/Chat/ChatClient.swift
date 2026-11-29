import BrowserCore
import Foundation
import PerfSignposts

/// Reads site chat from the server: a site's room and pages of a thread's messages
/// (docs/research/site-chat-api.md, "Read").
///
/// Privacy: requests carry no cookies and no credentials and leave nothing on disk (an ephemeral
/// session with no URL cache). A room request names the site only, never the page. Private tabs
/// never reach the server (`allowsChat(isPrivate:)`); those calls throw `ChatError.ineligible`
/// without a request.
///
/// Latency: a room is kept in memory for `FixedChoices.chatRoomFreshness` (the server's own
/// `max-age`), so reopening the sheet shows it without a request. `dropCache()` empties it; call
/// it on a memory warning. Pages of messages are not cached here: the live connection keeps an
/// open thread current, and the screen holds what it shows.
///
/// Every call throws a `ChatError`, or `CancellationError` when the caller was cancelled; a
/// cancelled call caches nothing. Requests give up after `FixedChoices.chatRequestTimeout`.
/// Concurrent calls each make their own request; nothing is shared between callers.
public actor ChatClient {
    private let http: any HTTPLoading
    private let baseURL: URL
    private let timeout: Duration
    private let freshness: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private var rooms: ChatRoomCache

    /// `now` is the cache's clock, for tests of freshness.
    public init(
        http: any HTTPLoading = ChatClient.makeSession(),
        baseURL: URL = FixedChoices.chatBaseURL,
        timeout: Duration = FixedChoices.chatRequestTimeout,
        cacheSize: Int = FixedChoices.chatRoomCacheSize,
        freshness: Duration = FixedChoices.chatRoomFreshness,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.http = http
        self.baseURL = baseURL
        self.timeout = timeout
        self.freshness = freshness
        self.now = now
        rooms = ChatRoomCache(capacity: cacheSize)
    }

    /// A session for chat only, shared by reads and the live connection: ephemeral (no cookies,
    /// cache or credentials are kept), so chat never leaves a trail on disk or carries a login.
    public static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = FixedChoices.chatRequestTimeout.chatSeconds
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }

    /// Whether chat may reach the server at all: never from a private tab (unless
    /// `FixedChoices.chatInPrivateTabs` says so).
    public nonisolated static func allowsChat(isPrivate: Bool) -> Bool {
        !isPrivate || FixedChoices.chatInPrivateTabs
    }

    /// The room for `site` (a site key, as `ChatKey` makes it). A room fetched within
    /// `FixedChoices.chatRoomFreshness` comes from memory without a request.
    public func siteRoom(site: String, isPrivate: Bool = false) async throws -> ChatSiteRoom {
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.chatLoad, id: signposter.makeSignpostID())
        guard Self.allowsChat(isPrivate: isPrivate) else {
            signposter.endInterval(Signposts.chatLoad, interval, "private")
            throw ChatError.ineligible
        }
        if let cached = rooms.value(for: site, now: now(), freshness: freshness) {
            signposter.endInterval(Signposts.chatLoad, interval, "cached")
            return cached
        }
        guard !site.isEmpty, let url = ChatEndpoint.siteRoom(site, base: baseURL) else {
            signposter.endInterval(Signposts.chatLoad, interval, "badRequest")
            throw ChatError.badRequest
        }
        do {
            let room = try await Self.get(url, http: http, timeout: timeout) { data in
                try ChatWire.siteRoom(from: data, requestedSite: site)
            }
            try Task.checkCancellation()
            rooms.insert(room, for: site, now: now())
            signposter.endInterval(Signposts.chatLoad, interval, "network")
            return room
        } catch {
            signposter.endInterval(Signposts.chatLoad, interval, "\(String(describing: error), privacy: .public)")
            throw error
        }
    }

    /// A page of thread `id`'s messages, ascending by `seq`: the newest `limit` without `before`,
    /// else the `limit` just under `before`. `limit` is held to 1...`FixedChoices.chatPageSize`.
    /// An id that isn't the contract's shape throws `ChatError.notFound` without a request.
    public func thread(
        id: String, before: Int? = nil, limit: Int = FixedChoices.chatPageSize, isPrivate: Bool = false
    ) async throws -> ChatThreadPage {
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.chatThread, id: signposter.makeSignpostID())
        guard Self.allowsChat(isPrivate: isPrivate) else {
            signposter.endInterval(Signposts.chatThread, interval, "private")
            throw ChatError.ineligible
        }
        let limit = min(max(1, limit), FixedChoices.chatPageSize)
        guard ChatWire.isThreadID(id), let url = ChatEndpoint.thread(id, before: before.map { max(0, $0) }, limit: limit, base: baseURL)
        else {
            signposter.endInterval(Signposts.chatThread, interval, "notFound")
            throw ChatError.notFound
        }
        do {
            let page = try await Self.get(url, http: http, timeout: timeout) { data in
                try ChatWire.threadPage(from: data)
            }
            try Task.checkCancellation()
            signposter.endInterval(Signposts.chatThread, interval, "network")
            return page
        } catch {
            signposter.endInterval(Signposts.chatThread, interval, "\(String(describing: error), privacy: .public)")
            throw error
        }
    }

    /// Empties the room cache. Call on a memory warning, and when Clear History and Data runs.
    public func dropCache() {
        rooms.removeAll()
    }

    /// One GET, its body decoded on success. Nonisolated, so the request and the decoding run on
    /// the global executor: never the main thread, and the actor stays free for cache hits.
    nonisolated static func get<T: Sendable>(
        _ url: URL, http: any HTTPLoading, timeout: Duration, decode: (Data) throws -> T
    ) async throws -> T {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout.chatSeconds
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let finalRequest = request
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await withChatTimeout(timeout) { try await http.load(finalRequest) }
        } catch {
            guard let chatError = ChatError(transport: error) else { throw CancellationError() }
            throw chatError
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw ChatError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw ChatError(status: http.statusCode, body: data, retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
        }
        return try decode(data)
    }
}

/// A small least-recently-used cache of rooms, keyed by site.
struct ChatRoomCache {
    private struct Entry {
        var room: ChatSiteRoom
        var storedAt: ContinuousClock.Instant
    }

    let capacity: Int
    private var entries: [String: Entry] = [:]
    /// Keys, least recently used first. Linear updates are fine at this size.
    private var order: [String] = []

    init(capacity: Int) {
        self.capacity = max(0, capacity)
    }

    mutating func value(for site: String, now: ContinuousClock.Instant, freshness: Duration) -> ChatSiteRoom? {
        guard let entry = entries[site] else { return nil }
        guard now - entry.storedAt < freshness else {
            entries[site] = nil
            order.removeAll { $0 == site }
            return nil
        }
        touch(site)
        return entry.room
    }

    mutating func insert(_ room: ChatSiteRoom, for site: String, now: ContinuousClock.Instant) {
        guard capacity > 0 else { return }
        entries[site] = Entry(room: room, storedAt: now)
        touch(site)
        while order.count > capacity {
            entries[order.removeFirst()] = nil
        }
    }

    mutating func removeAll() {
        entries = [:]
        order = []
    }

    var count: Int { entries.count }

    private mutating func touch(_ site: String) {
        if let index = order.lastIndex(of: site) { order.remove(at: index) }
        order.append(site)
    }
}
