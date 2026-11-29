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
/// Latency: a room is kept in memory for its response's `max-age`, at most
/// `FixedChoices.chatRoomFreshness`, counted from before the request was sent, so reopening the
/// sheet shows it without a request. `dropCache()` empties it; call
/// it on a memory warning and on Clear History and Data. An answer still on its way when the
/// cache is dropped is returned to its caller but not kept, and of two requests for one site
/// only the one started last may fill the cache, so an older answer never replaces a newer one.
/// Pages of messages are not cached here: the live connection keeps an open thread current, and
/// the screen holds what it shows.
///
/// Size and identity: an answer is read up to `FixedChoices.chatMaxResponseBytes` and checked
/// against the contract before it is kept or returned (`ChatWire`): a room must name the site
/// asked for, a page must be the thread asked for.
///
/// Privacy: a site must pass the contract's grammar (`ChatWire.isSite`) before anything is sent:
/// a registrable domain only, never a path. Anything else throws `ChatError.ineligible`.
///
/// Every call throws a `ChatError`, or `CancellationError` when the caller was cancelled; a
/// cancelled call caches nothing. Requests give up after `FixedChoices.chatRequestTimeout`.
public actor ChatClient {
    private let http: any ChatHTTPLoading
    private let baseURL: URL
    private let timeout: Duration
    private let freshness: Duration
    private let maxBytes: Int
    private let sleeper: any ChatSleeping
    private let now: @Sendable () -> ContinuousClock.Instant
    private var rooms: ChatRoomCache
    /// Bumped by `dropCache()`: an answer to a request started before it is not kept.
    private var cacheGeneration = 0
    /// The newest room request per site; only its answer may fill the cache.
    private var newestRoomRequest: [String: Int] = [:]
    private var requestCount = 0

    /// `now` is the cache's clock and `sleeper` the requests' deadline clock, for tests.
    public init(
        http: any ChatHTTPLoading = URLSessionChatHTTP(session: ChatClient.makeSession()),
        baseURL: URL = FixedChoices.chatBaseURL,
        timeout: Duration = FixedChoices.chatRequestTimeout,
        cacheSize: Int = FixedChoices.chatRoomCacheSize,
        freshness: Duration = FixedChoices.chatRoomFreshness,
        maxBytes: Int = FixedChoices.chatMaxResponseBytes,
        sleeper: any ChatSleeping = ChatTaskSleeper(),
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.sleeper = sleeper
        self.http = http
        self.baseURL = baseURL
        self.timeout = timeout
        self.freshness = freshness
        self.maxBytes = maxBytes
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
        guard ChatWire.isSite(site), let url = ChatEndpoint.siteRoom(site, base: baseURL) else {
            signposter.endInterval(Signposts.chatLoad, interval, "ineligible")
            throw ChatError.ineligible
        }
        if let cached = rooms.value(for: site, now: now()) {
            signposter.endInterval(Signposts.chatLoad, interval, "cached")
            return cached
        }
        requestCount += 1
        let request = requestCount
        let generation = cacheGeneration
        newestRoomRequest[site] = request
        defer {
            if newestRoomRequest[site] == request { newestRoomRequest[site] = nil }
        }
        let sent = now()
        do {
            let (room, response) = try await Self.get(url, http: http, timeout: timeout, maxBytes: maxBytes, sleeper: sleeper) { data in
                try ChatWire.siteRoom(from: data, requestedSite: site)
            }
            try Task.checkCancellation()
            if generation == cacheGeneration, newestRoomRequest[site] == request,
               let lifetime = ChatFreshness.lifetime(of: response, ceiling: freshness) {
                rooms.insert(room, for: site, expires: sent + lifetime)
            }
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
        let before = before.map { max(0, $0) }
        guard ChatWire.isThreadID(id), let url = ChatEndpoint.thread(id, before: before, limit: limit, base: baseURL) else {
            signposter.endInterval(Signposts.chatThread, interval, "notFound")
            throw ChatError.notFound
        }
        do {
            let (page, _) = try await Self.get(url, http: http, timeout: timeout, maxBytes: maxBytes, sleeper: sleeper) { data in
                try ChatWire.threadPage(from: data, id: id, before: before, limit: limit)
            }
            try Task.checkCancellation()
            signposter.endInterval(Signposts.chatThread, interval, "network")
            return page
        } catch {
            signposter.endInterval(Signposts.chatThread, interval, "\(String(describing: error), privacy: .public)")
            throw error
        }
    }

    /// Empties the room cache, and keeps answers still on their way out of it. Call on a memory
    /// warning, and when Clear History and Data runs.
    public func dropCache() {
        cacheGeneration += 1
        rooms.removeAll()
    }

    /// One GET, its body decoded on success. Success is 200 only: the read endpoints answer
    /// nothing else (a 202 `held` belongs to posting), and any other status is mapped to its
    /// error. Nonisolated, so the request and the decoding run on the global executor: never the
    /// main thread, and the actor stays free for cache hits.
    nonisolated static func get<T: Sendable>(
        _ url: URL, http: any ChatHTTPLoading, timeout: Duration, maxBytes: Int, sleeper: any ChatSleeping,
        decode: (Data) throws -> T
    ) async throws -> (T, HTTPURLResponse) {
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
            (data, response) = try await withChatTimeout(timeout, sleeper: sleeper) { try await http.load(finalRequest, limit: maxBytes) }
        } catch {
            guard let chatError = ChatError(transport: error) else { throw CancellationError() }
            throw chatError
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw ChatError.badResponse }
        guard http.statusCode == 200 else {
            throw ChatError(status: http.statusCode, body: data, retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
        }
        return (try decode(data), http)
    }
}

/// A small least-recently-used cache of rooms, keyed by site.
struct ChatRoomCache {
    private struct Entry {
        var room: ChatSiteRoom
        var expires: ContinuousClock.Instant
    }

    let capacity: Int
    private var entries: [String: Entry] = [:]
    /// Keys, least recently used first. Linear updates are fine at this size.
    private var order: [String] = []

    init(capacity: Int) {
        self.capacity = max(0, capacity)
    }

    mutating func value(for site: String, now: ContinuousClock.Instant) -> ChatSiteRoom? {
        guard let entry = entries[site] else { return nil }
        guard now < entry.expires else {
            entries[site] = nil
            order.removeAll { $0 == site }
            return nil
        }
        touch(site)
        return entry.room
    }

    mutating func insert(_ room: ChatSiteRoom, for site: String, expires: ContinuousClock.Instant) {
        guard capacity > 0 else { return }
        entries[site] = Entry(room: room, expires: expires)
        touch(site)
        while order.count > capacity {
            entries[order.removeFirst()] = nil
        }
    }

    mutating func removeAll() {
        entries = [:]
        order = []
    }

    private mutating func touch(_ site: String) {
        if let index = order.lastIndex(of: site) { order.remove(at: index) }
        order.append(site)
    }
}
