import BrowserCore
@testable import Chat
import Foundation
import Synchronization
import Testing

@Suite struct ChatEndpointTests {
    @Test(arguments: [
        ("example.com", "/v1/s/example.com"),
        ("alice.github.io", "/v1/s/alice.github.io"),
        ("github.com/owner/repo", "/v1/s/github.com%2Fowner%2Frepo"),
        ("youtube.com/@channel", "/v1/s/youtube.com%2F%40channel"),
        ("reddit.com/r/swift", "/v1/s/reddit.com%2Fr%2Fswift"),
        ("xn--caf-dma.fr", "/v1/s/xn--caf-dma.fr"),
        // Not keys the app makes, but nothing in them may become path, query or fragment.
        ("a b?c#d&e=f", "/v1/s/a%20b%3Fc%23d%26e%3Df"),
        ("../admin", "/v1/s/..%2Fadmin"),
        ("café.fr", "/v1/s/caf%C3%A9.fr"),
        ("100%", "/v1/s/100%25"),
    ])
    func siteIsOneSegment(site: String, path: String) throws {
        let url = try #require(ChatEndpoint.siteRoom(site, base: testBase))
        #expect(url.host() == "chat.test")
        #expect(url.path(percentEncoded: true) == path)
        #expect(url.query == nil)
        #expect(url.fragment == nil)
    }

    @Test(arguments: ["", ".", ".."])
    func siteThatIsNoSegmentHasNoURL(site: String) {
        #expect(ChatEndpoint.siteRoom(site, base: testBase) == nil)
    }

    @Test func baseWithTrailingSlashOrNoPath() {
        #expect(ChatEndpoint.siteRoom("example.com", base: URL(string: "https://chat.test/v1/")!)?.absoluteString
            == "https://chat.test/v1/s/example.com")
        #expect(ChatEndpoint.siteRoom("example.com", base: URL(string: "https://chat.test")!)?.absoluteString
            == "https://chat.test/s/example.com")
    }

    @Test func threadAndLiveURLs() {
        #expect(ChatEndpoint.thread("abcDEF0123", before: nil, limit: 50, base: testBase)?.absoluteString
            == "https://chat.test/v1/t/abcDEF0123?limit=50")
        #expect(ChatEndpoint.thread("abcDEF0123", before: 120, limit: 20, base: testBase)?.absoluteString
            == "https://chat.test/v1/t/abcDEF0123?before=120&limit=20")
        #expect(ChatEndpoint.live("abcDEF0123", after: 7, base: testBase)?.absoluteString
            == "wss://chat.test/v1/t/abcDEF0123/live?after=7")
        #expect(ChatEndpoint.live("abcDEF0123", after: 0, base: URL(string: "http://localhost:8787/v1")!)?.absoluteString
            == "ws://localhost:8787/v1/t/abcDEF0123/live?after=0")
        #expect(ChatEndpoint.live("abcDEF0123", after: 0, base: URL(string: "ftp://chat.test/v1")!) == nil)
    }

    @Test func configuredHostNeverResolves() {
        #expect(FixedChoices.chatBaseURL.scheme == "https")
        #expect(FixedChoices.chatBaseURL.host()?.hasSuffix(".invalid") == true)
        #expect(FixedChoices.chatBaseURL.path() == "/v1")
    }
}

@Suite struct ChatErrorMappingTests {
    @Test(arguments: [
        ("not_found", ChatError.notFound), ("ineligible", .ineligible), ("blocked_site", .blockedSite),
        ("removed", .removed), ("unauthorized", .unauthorized), ("rate_limited", .rateLimited(retryAfter: .seconds(12))),
        ("too_long", .tooLong), ("held", .held), ("bad_request", .badRequest), ("internal", .unavailable),
    ])
    func everyContractCode(code: String, error: ChatError) {
        // The code wins over the status: a 400 that says rate_limited is rate_limited.
        let body = Data(#"{"error":{"code":"\#(code)"}}"#.utf8)
        #expect(ChatError(status: 400, body: body, retryAfter: "12") == error)
    }

    @Test(arguments: [
        (400, ChatError.badRequest), (401, .unauthorized), (403, .blockedSite), (404, .notFound), (405, .badRequest),
        (410, .removed), (413, .tooLong), (422, .badRequest), (426, .badRequest), (429, .rateLimited(retryAfter: nil)), (500, .unavailable),
        (502, .unavailable), (503, .unavailable), (418, .badResponse), (304, .badResponse),
    ])
    func statusWithoutACode(status: Int, error: ChatError) {
        #expect(ChatError(status: status, body: Data("<html>oops</html>".utf8), retryAfter: nil) == error)
        // An unknown code falls back to the status too.
        #expect(ChatError(status: status, body: Data(#"{"error":{"code":"new_thing"}}"#.utf8), retryAfter: nil) == error)
    }

    @Test(arguments: [
        ("30", Duration?.some(.seconds(30))), (" 5 ", .seconds(5)), ("0", .zero), ("-3", .zero),
        ("soon", nil), ("Wed, 21 Oct 2026 07:28:00 GMT", nil), ("", nil),
    ])
    func retryAfter(header: String, wait: Duration?) {
        #expect(ChatError(status: 429, body: Data(), retryAfter: header) == .rateLimited(retryAfter: wait))
    }

    @Test(arguments: [
        (URLError.Code.notConnectedToInternet, ChatError.offline), (.networkConnectionLost, .offline), (.dataNotAllowed, .offline),
        (.internationalRoamingOff, .offline), (.timedOut, .timedOut), (.cannotFindHost, .unavailable),
        (.cannotConnectToHost, .unavailable), (.secureConnectionFailed, .unavailable), (.dnsLookupFailed, .unavailable),
        (.badServerResponse, .badResponse), (.cannotParseResponse, .badResponse),
    ])
    func transportErrors(code: URLError.Code, error: ChatError) {
        #expect(ChatError(transport: URLError(code)) == error)
    }

    @Test func cancellationIsNotAChatError() {
        #expect(ChatError(transport: CancellationError()) == nil)
        #expect(ChatError(transport: URLError(.cancelled)) == nil)
        #expect(ChatError(transport: ChatError.held) == .held)
    }

    @Test func whichErrorsAreWorthRetrying() {
        let transient: [ChatError] = [.offline, .timedOut, .unavailable, .badResponse, .rateLimited(retryAfter: nil)]
        let final: [ChatError] = [.notFound, .ineligible, .blockedSite, .removed, .unauthorized, .tooLong, .held, .badRequest]
        #expect(transient.allSatisfy { $0.isTransient })
        #expect(final.allSatisfy { !$0.isTransient })
    }
}

@Suite struct ChatClientTests {
    @Test func roomRequestNamesTheSiteOnlyAndCarriesNothing() async throws {
        let http = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.emptyRoom))
        let client = ChatClient(http: http, baseURL: testBase)
        let room = try await client.siteRoom(site: "github.com/owner/repo")
        #expect(room.state == .open)
        let first = http.requests.withLock(\.first)
        let request = try #require(first)
        #expect(request.httpMethod == "GET")
        #expect(request.url?.absoluteString == "https://chat.test/v1/s/github.com%2Fowner%2Frepo")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(request.httpShouldHandleCookies == false)
        #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.httpBody == nil)
        #expect(request.timeoutInterval == 10)
    }

    @Test func sessionKeepsNothing() {
        let configuration = ChatClient.makeSession().configuration
        #expect(configuration.httpCookieAcceptPolicy == .never)
        #expect(configuration.httpShouldSetCookies == false)
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(configuration.urlCache == nil)
        #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
        #expect(configuration.timeoutIntervalForRequest == 10)
    }

    @Test func threadRequest() async throws {
        let http = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.page(messages: [ChatJSON.message(seq: 1)], hasMore: true)))
        let client = ChatClient(http: http, baseURL: testBase)
        let page = try await client.thread(id: "abcDEF0123", before: 40, limit: 20)
        #expect(page.hasMore)
        #expect(page.messages.map(\.seq) == [1])
        #expect(http.urls.map(\.absoluteString) == ["https://chat.test/v1/t/abcDEF0123?before=40&limit=20"])
    }

    @Test func pageSizeIsHeldToTheContract() async throws {
        let http = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.page()))
        let client = ChatClient(http: http, baseURL: testBase)
        _ = try await client.thread(id: "abcDEF0123")
        _ = try await client.thread(id: "abcDEF0123", limit: 500)
        _ = try await client.thread(id: "abcDEF0123", limit: 0)
        _ = try await client.thread(id: "abcDEF0123", before: -5)
        #expect(http.urls.map(\.query) == ["limit=50", "limit=50", "limit=1", "before=0&limit=50"])
    }

    @Test(arguments: ["", "short", "abcDEF0123/../x", "abcDEF012%", "abcDEF0123?x"])
    func malformedThreadIDsMakeNoRequest(id: String) async {
        let http = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.page()))
        let client = ChatClient(http: http, baseURL: testBase)
        await #expect(throws: ChatError.notFound) { try await client.thread(id: id) }
        #expect(http.requestCount == 0)
    }

    @Test func emptySiteMakesNoRequest() async {
        let http = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.emptyRoom))
        let client = ChatClient(http: http, baseURL: testBase)
        await #expect(throws: ChatError.badRequest) { try await client.siteRoom(site: "") }
        #expect(http.requestCount == 0)
    }

    @Test func errorAnswersMapToChatErrors() async {
        let gone = FakeHTTP(handler: FakeHTTP.answer(#"{"error":{"code":"removed"}}"#, status: 410))
        await #expect(throws: ChatError.removed) { try await ChatClient(http: gone, baseURL: testBase).thread(id: "abcDEF0123") }

        let limited = FakeHTTP(handler: FakeHTTP.answer(#"{"error":{"code":"rate_limited"}}"#, status: 429, headers: ["Retry-After": "20"]))
        await #expect(throws: ChatError.rateLimited(retryAfter: .seconds(20))) {
            try await ChatClient(http: limited, baseURL: testBase).siteRoom(site: "example.com")
        }

        let down = FakeHTTP(handler: FakeHTTP.answer("<html>Bad gateway</html>", status: 502))
        await #expect(throws: ChatError.unavailable) { try await ChatClient(http: down, baseURL: testBase).siteRoom(site: "example.com") }

        let garbage = FakeHTTP(handler: FakeHTTP.answer("{not json"))
        await #expect(throws: ChatError.badResponse) { try await ChatClient(http: garbage, baseURL: testBase).siteRoom(site: "example.com") }

        let offline = FakeHTTP { _ in throw URLError(.notConnectedToInternet) }
        await #expect(throws: ChatError.offline) { try await ChatClient(http: offline, baseURL: testBase).siteRoom(site: "example.com") }

        let notHTTP = FakeHTTP { request in (Data(ChatJSON.emptyRoom.utf8), URLResponse()) }
        await #expect(throws: ChatError.badResponse) { try await ChatClient(http: notHTTP, baseURL: testBase).siteRoom(site: "example.com") }
    }

    /// The server would answer after 600 s: the timed-out error can only come from the client's
    /// own 50 ms deadline. No wall-clock bound: a loaded test Mac stretches those.
    @Test(.timeLimit(.minutes(1))) func slowServerTimesOut() async {
        let http = FakeHTTP { _ in
            try await Task.sleep(for: .seconds(600))
            throw URLError(.timedOut)
        }
        let client = ChatClient(http: http, baseURL: testBase, timeout: .milliseconds(50))
        await #expect(throws: ChatError.timedOut) { try await client.siteRoom(site: "example.com") }
    }

    @Test(.timeLimit(.minutes(1))) func callerCancellationStopsTheRequestAndCachesNothing() async throws {
        let calls = Mutex(0)
        let http = FakeHTTP { request in
            let call = calls.withLock { calls in
                calls += 1
                return calls
            }
            if call == 1 { try await Task.sleep(for: .seconds(600)) }
            return try await FakeHTTP.answer(ChatJSON.emptyRoom)(request)
        }
        let client = ChatClient(http: http, baseURL: testBase, timeout: .seconds(600))
        let task = Task { try await client.siteRoom(site: "example.com") }
        while http.requestCount == 0 { await Task.yield() }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }

        // Nothing was cached: the next open asks again.
        _ = try await client.siteRoom(site: "example.com")
        #expect(http.requestCount == 2)
    }

    @Test(.timeLimit(.minutes(1))) func concurrentCallsDontCancelEachOther() async throws {
        let http = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.page()))
        let client = ChatClient(http: http, baseURL: testBase)
        async let first = client.thread(id: "abcDEF0123")
        async let second = client.thread(id: "abcDEF0124")
        let pages = try await [first, second]
        #expect(pages.count == 2)
        #expect(http.requestCount == 2)
    }
}

@Suite struct ChatRoomCacheTests {
    @Test func freshRoomComesFromMemory() async throws {
        let clock = FakeNow()
        let http = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.emptyRoom))
        let client = ChatClient(http: http, baseURL: testBase, now: clock.now)
        let first = try await client.siteRoom(site: "example.com")
        clock.advance(.seconds(59))
        let second = try await client.siteRoom(site: "example.com")
        #expect(first == second)
        #expect(http.requestCount == 1)

        // Another site is its own entry.
        _ = try await client.siteRoom(site: "other.example")
        #expect(http.requestCount == 2)
    }

    @Test func roomOlderThanItsFreshnessIsAskedAgain() async throws {
        #expect(FixedChoices.chatRoomFreshness == .seconds(60))
        let clock = FakeNow()
        let http = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.emptyRoom))
        let client = ChatClient(http: http, baseURL: testBase, now: clock.now)
        _ = try await client.siteRoom(site: "example.com")
        clock.advance(.seconds(60))
        _ = try await client.siteRoom(site: "example.com")
        #expect(http.requestCount == 2)
    }

    @Test func leastRecentlyUsedRoomsAreEvicted() async throws {
        let http = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.emptyRoom))
        let client = ChatClient(http: http, baseURL: testBase, cacheSize: 2)
        _ = try await client.siteRoom(site: "a.example")
        _ = try await client.siteRoom(site: "b.example")
        _ = try await client.siteRoom(site: "a.example") // hit; b is now the oldest
        _ = try await client.siteRoom(site: "c.example") // evicts b
        #expect(http.requestCount == 3)
        _ = try await client.siteRoom(site: "a.example")
        #expect(http.requestCount == 3)
        _ = try await client.siteRoom(site: "b.example")
        #expect(http.requestCount == 4)
    }

    @Test func droppingTheCacheAsksAgain() async throws {
        let http = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.emptyRoom))
        let client = ChatClient(http: http, baseURL: testBase)
        _ = try await client.siteRoom(site: "example.com")
        await client.dropCache()
        _ = try await client.siteRoom(site: "example.com")
        #expect(http.requestCount == 2)
    }

    @Test func failuresAreNotCached() async {
        let http = FakeHTTP(handler: FakeHTTP.answer("", status: 503))
        let client = ChatClient(http: http, baseURL: testBase)
        _ = try? await client.siteRoom(site: "example.com")
        _ = try? await client.siteRoom(site: "example.com")
        #expect(http.requestCount == 2)
    }

    @Test func threadPagesAreNotCached() async throws {
        let http = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.page()))
        let client = ChatClient(http: http, baseURL: testBase)
        _ = try await client.thread(id: "abcDEF0123")
        _ = try await client.thread(id: "abcDEF0123")
        #expect(http.requestCount == 2)
    }
}

@Suite struct ChatPrivacyTests {
    @Test func privateTabsNeverReachTheServer() async throws {
        #expect(FixedChoices.chatInPrivateTabs == false)
        #expect(!ChatClient.allowsChat(isPrivate: true))
        #expect(ChatClient.allowsChat(isPrivate: false))

        let http = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.emptyRoom))
        let client = ChatClient(http: http, baseURL: testBase)
        await #expect(throws: ChatError.ineligible) { try await client.siteRoom(site: "example.com", isPrivate: true) }
        await #expect(throws: ChatError.ineligible) { try await client.thread(id: "abcDEF0123", isPrivate: true) }

        let connector = FakeConnector()
        let live = ChatLive(connector: connector, baseURL: testBase, sleeper: FakeSleeper())
        await #expect(throws: ChatError.ineligible) {
            for try await _ in live.events(thread: "abcDEF0123", after: 0, isPrivate: true) {}
        }
        #expect(http.requestCount == 0)
        #expect(connector.connectCount == 0)

        // A normal tab's room is cached, and a private tab still gets none of it.
        _ = try await client.siteRoom(site: "example.com")
        await #expect(throws: ChatError.ineligible) { try await client.siteRoom(site: "example.com", isPrivate: true) }
    }

    @Test func isolatedRunsSendNothing() async {
        let http = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.emptyRoom))
        let connector = FakeConnector()
        let service = LiveChatService(
            client: ChatClient(http: http, baseURL: testBase),
            live: ChatLive(connector: connector, baseURL: testBase, sleeper: FakeSleeper()),
            allowsNetwork: false
        )
        await #expect(throws: ChatError.offline) { try await service.siteRoom(site: "example.com") }
        await #expect(throws: ChatError.offline) { try await service.thread(id: "abcDEF0123") }
        await #expect(throws: ChatError.offline) {
            for try await _ in service.liveEvents(thread: "abcDEF0123", after: 0) {}
        }
        #expect(http.requestCount == 0)
        #expect(connector.connectCount == 0)
    }

    @Test func launchPicksTheService() async {
        // An isolated run without the scripted argument gets the live service with the network
        // off: it answers offline at once (with the real session; `chat.invalid` is never asked).
        let isolated = ChatServices.make(arguments: [], isolatedRun: true)
        #expect(isolated is LiveChatService)
        await #expect(throws: ChatError.offline) { try await isolated.siteRoom(site: "example.com") }

        #expect(ChatServices.make(arguments: [ChatServices.scriptedArgument], isolatedRun: true) is ScriptedChat)
        #expect(ChatServices.make(arguments: [], isolatedRun: false) is LiveChatService)
    }

    @Test func liveServiceGoesThroughTheClient() async throws {
        let http = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.emptyRoom))
        let service = LiveChatService(
            client: ChatClient(http: http, baseURL: testBase),
            live: ChatLive(connector: FakeConnector(), baseURL: testBase, sleeper: FakeSleeper()),
            allowsNetwork: true
        )
        _ = try await service.siteRoom(site: "example.com")
        _ = try await service.siteRoom(site: "example.com")
        #expect(http.requestCount == 1)
        await service.dropCache()
        _ = try await service.siteRoom(site: "example.com")
        #expect(http.requestCount == 2)
    }
}
