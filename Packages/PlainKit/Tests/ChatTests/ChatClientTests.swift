import BrowserCore
@testable import Chat
import Foundation
import Synchronization
import Testing

@Suite struct ChatEndpointTests {
    @Test(arguments: ["example.com", "alice.github.io", "xn--caf-dma.fr"])
    func siteIsOneSegment(site: String) throws {
        let url = try #require(ChatEndpoint.siteRoom(site, base: testBase))
        #expect(url.absoluteString == "https://chat.test/v1/s/\(site)")
    }

    @Test(arguments: ["", ".", "..", "github.com/owner/repo", "a b", "../admin", "Example.com"])
    func noURLForWhatIsNotASite(site: String) {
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
        #expect(ChatEndpoint.live("abcDEF0123", base: testBase)?.absoluteString == "wss://chat.test/v1/t/abcDEF0123/live")
        #expect(ChatEndpoint.live("abcDEF0123", base: URL(string: "http://localhost:8787/v1")!)?.absoluteString
            == "ws://localhost:8787/v1/t/abcDEF0123/live")
        #expect(ChatEndpoint.live("abcDEF0123", base: URL(string: "ftp://chat.test/v1")!) == nil)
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
        let body = Data(#"{"error":{"code":"\#(code)"}}"#.utf8)
        #expect(ChatError(status: 400, body: body, retryAfter: "12") == error)
    }

    @Test(arguments: [
        (400, ChatError.badRequest), (401, .unauthorized), (403, .blockedSite), (404, .notFound), (405, .badRequest),
        (410, .removed), (413, .tooLong), (422, .badRequest), (426, .badRequest), (429, .rateLimited(retryAfter: nil)), (500, .unavailable),
        (502, .unavailable), (503, .unavailable), (418, .badResponse), (304, .badResponse), (202, .held), (204, .badResponse),
    ])
    func statusWithoutACode(status: Int, error: ChatError) {
        #expect(ChatError(status: status, body: Data("<html>oops</html>".utf8), retryAfter: nil) == error)
        #expect(ChatError(status: status, body: Data(#"{"error":{"code":"new_thing"}}"#.utf8), retryAfter: nil) == error)
    }

    @Test(arguments: [
        ("30", Duration?.some(.seconds(30))), (" 5 ", .seconds(5)), ("0", .zero), ("-3", .zero),
        ("9223372036854775807", .seconds(86_400)), ("soon", nil), ("Wed, 21 Oct 2026 07:28:00 GMT", nil), ("", nil),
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

@Suite(.timeLimit(.minutes(1))) struct ChatClientTests {
    @Test func roomRequestNamesTheSiteOnlyAndCarriesNothing() async throws {
        let http = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.room(site: "alice.github.io")))
        let room = try await testClient(http).siteRoom(site: "alice.github.io")
        #expect(room.state == .open)
        let request = try #require(http.requests.first)
        #expect(request.httpMethod == "GET")
        #expect(request.url?.absoluteString == "https://chat.test/v1/s/alice.github.io")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(request.httpShouldHandleCookies == false)
        #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.httpBody == nil)
        #expect(request.timeoutInterval == 10)
    }

    /// Review round 2: nothing but a registrable domain ever leaves the device.
    @Test(arguments: [
        "github.com/owner/private-repo", "youtube.com/@channel", "", "localhost", "example.com:8080", "Example.com",
        "https://example.com", "example.com?q=1", "a b.com", "café.fr", "192.168.1.1/admin",
    ])
    func sitesOutsideTheGrammarAreRefusedWithoutARequest(site: String) async {
        let http = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.emptyRoom))
        await #expect(throws: ChatError.ineligible) { try await testClient(http).siteRoom(site: site) }
        #expect(http.requestCount == 0)
    }

    @Test func anAnswerForAnotherSiteIsRefused() async {
        let http = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.room(site: "other.com")))
        let client = testClient(http)
        await #expect(throws: ChatError.badResponse) { try await client.siteRoom(site: "example.com") }
        // And not cached.
        await #expect(throws: ChatError.badResponse) { try await client.siteRoom(site: "example.com") }
        #expect(http.requestCount == 2)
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
        let messages = (20...39).map { ChatJSON.message(seq: $0) }
        let http = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.page(messages: messages, firstSeq: 20)))
        let page = try await testClient(http).thread(id: "abcDEF0123", before: 40, limit: 20)
        #expect(page.hasMore)
        #expect(page.messages.map(\.seq) == Array(20...39))
        #expect(http.urls.map(\.absoluteString) == ["https://chat.test/v1/t/abcDEF0123?before=40&limit=20"])
    }

    @Test func anotherThreadsPageIsRefused() async {
        let http = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.page(thread: ChatJSON.thread(id: "otherThrd1"))))
        await #expect(throws: ChatError.badResponse) { try await testClient(http).thread(id: "abcDEF0123") }
    }

    @Test func pageSizeIsHeldToTheContract() async throws {
        let http = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.page(messages: [], hasMore: false)))
        let client = testClient(http)
        _ = try await client.thread(id: "abcDEF0123")
        _ = try await client.thread(id: "abcDEF0123", limit: 500)
        _ = try await client.thread(id: "abcDEF0123", limit: 0)
        _ = try await client.thread(id: "abcDEF0123", limit: Int.min)
        _ = try await client.thread(id: "abcDEF0123", before: -5)
        _ = try await client.thread(id: "abcDEF0123", before: Int.min)
        #expect(http.urls.map(\.query) == ["limit=50", "limit=50", "limit=1", "limit=1", "before=0&limit=50", "before=0&limit=50"])
    }

    @Test(arguments: ["", "short", "abcDEF0123/../x", "abcDEF012%", "abcDEF0123?x"])
    func malformedThreadIDsMakeNoRequest(id: String) async {
        let http = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.page()))
        await #expect(throws: ChatError.notFound) { try await testClient(http).thread(id: id) }
        #expect(http.requestCount == 0)
    }

    @Test func errorAnswersMapToChatErrors() async {
        let gone = FakeHTTP(handler: FakeHTTP.answer(#"{"error":{"code":"removed"}}"#, status: 410))
        await #expect(throws: ChatError.removed) { try await testClient(gone).thread(id: "abcDEF0123") }

        let limited = FakeHTTP(handler: FakeHTTP.answer(#"{"error":{"code":"rate_limited"}}"#, status: 429, headers: ["Retry-After": "20"]))
        await #expect(throws: ChatError.rateLimited(retryAfter: .seconds(20))) { try await testClient(limited).siteRoom(site: "example.com") }

        let down = FakeHTTP(handler: FakeHTTP.answer("<html>Bad gateway</html>", status: 502))
        await #expect(throws: ChatError.unavailable) { try await testClient(down).siteRoom(site: "example.com") }

        let garbage = FakeHTTP(handler: FakeHTTP.answer("{not json"))
        await #expect(throws: ChatError.badResponse) { try await testClient(garbage).siteRoom(site: "example.com") }

        let offline = FakeHTTP { _ in throw URLError(.notConnectedToInternet) }
        await #expect(throws: ChatError.offline) { try await testClient(offline).siteRoom(site: "example.com") }

        let notHTTP = FakeHTTP { _ in (Data(ChatJSON.emptyRoom.utf8), URLResponse()) }
        await #expect(throws: ChatError.badResponse) { try await testClient(notHTTP).siteRoom(site: "example.com") }

        let held = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.page(), status: 202))
        await #expect(throws: ChatError.held) { try await testClient(held).thread(id: "abcDEF0123") }
    }

    /// The deadline passes on the injected clock; the server, waiting at a gate, is cancelled and
    /// gone by the time the call returns.
    @Test func slowServerTimesOutAndLeavesNothingRunning() async {
        let gate = Gate()
        let http = FakeHTTP { request in
            try await gate.wait()
            return try await FakeHTTP.answer(ChatJSON.emptyRoom)(request)
        }
        let sleeper = FakeSleeper()
        let client = testClient(http, sleeper: sleeper)
        let call = Task { try await client.siteRoom(site: "example.com") }
        await sleeper.waitForPending([.seconds(10)])
        sleeper.advance()
        await #expect(throws: ChatError.timedOut) { try await call.value }
        #expect(http.inFlight == 0)
        #expect(sleeper.pending.isEmpty)
        #expect(gate.waiting == 0)
    }

    @Test func callerCancellationStopsTheRequestAndCachesNothing() async throws {
        let gate = Gate()
        let calls = Mutex(0)
        let http = FakeHTTP { request in
            let call = calls.withLock { calls in
                calls += 1
                return calls
            }
            if call == 1 { try await gate.wait() }
            return try await FakeHTTP.answer(ChatJSON.emptyRoom)(request)
        }
        let sleeper = FakeSleeper()
        let client = testClient(http, sleeper: sleeper)
        let task = Task { try await client.siteRoom(site: "example.com") }
        await until { gate.waiting == 1 }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(http.inFlight == 0)
        #expect(sleeper.pending.isEmpty)

        _ = try await client.siteRoom(site: "example.com")
        #expect(http.requestCount == 2)
    }
}

@Suite(.timeLimit(.minutes(1))) struct ChatRoomCacheTests {
    @Test func freshRoomComesFromMemory() async throws {
        let clock = FakeNow()
        let http = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.emptyRoom, headers: ["Cache-Control": "public, max-age=60"]))
        let client = testClient(http, now: clock)
        let first = try await client.siteRoom(site: "example.com")
        clock.advance(.seconds(59))
        #expect(try await client.siteRoom(site: "example.com") == first)
        #expect(http.requestCount == 1)
        clock.advance(.seconds(1))
        _ = try await client.siteRoom(site: "example.com")
        #expect(http.requestCount == 2)
    }

    /// Review round 2: a shorter `max-age` wins, `Age` counts against it, and the ceiling holds.
    @Test(arguments: [
        ("public, max-age=10", nil as String?, 10), ("max-age=10", "4", 6), ("public, max-age=600", nil, 60),
        ("public", nil, 60), ("no-store", nil, 0), ("no-cache", nil, 0), ("private, max-age=30", nil, 0),
        ("max-age=0", nil, 0), ("max-age=abc", nil, 0), ("max-age=30", "40", 0),
    ])
    func lifetimeFollowsTheResponse(control: String, age: String?, seconds: Int) {
        var headers = ["Cache-Control": control]
        if let age { headers["Age"] = age }
        let response = HTTPURLResponse(url: testBase, statusCode: 200, httpVersion: nil, headerFields: headers)!
        let lifetime = ChatFreshness.lifetime(of: response, ceiling: .seconds(60))
        #expect(lifetime == (seconds == 0 ? nil : .seconds(seconds)))
    }

    @Test func freshnessCountsFromBeforeTheRequest() async throws {
        // The answer takes 8 s to arrive; with max-age 10 it is fresh for 2 s more, not 10.
        let clock = FakeNow()
        let http = FakeHTTP { request in
            clock.advance(.seconds(8))
            return try await FakeHTTP.answer(ChatJSON.emptyRoom, headers: ["Cache-Control": "max-age=10"])(request)
        }
        let client = testClient(http, now: clock)
        _ = try await client.siteRoom(site: "example.com")
        clock.advance(.seconds(1))
        _ = try await client.siteRoom(site: "example.com")
        #expect(http.requestCount == 1)
        clock.advance(.seconds(1))
        _ = try await client.siteRoom(site: "example.com")
        #expect(http.requestCount == 2)
    }

    @Test func leastRecentlyUsedRoomsAreEvicted() async throws {
        let http = FakeHTTP { request in
            let site = request.url!.lastPathComponent
            return try await FakeHTTP.answer(ChatJSON.room(site: site))(request)
        }
        let client = testClient(http, cacheSize: 2)
        _ = try await client.siteRoom(site: "a.example")
        _ = try await client.siteRoom(site: "b.example")
        _ = try await client.siteRoom(site: "a.example")
        _ = try await client.siteRoom(site: "c.example")
        #expect(http.requestCount == 3)
        _ = try await client.siteRoom(site: "a.example")
        #expect(http.requestCount == 3)
        _ = try await client.siteRoom(site: "b.example")
        #expect(http.requestCount == 4)
    }

    @Test func droppingTheCacheAsksAgain() async throws {
        let http = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.emptyRoom))
        let client = testClient(http)
        _ = try await client.siteRoom(site: "example.com")
        await client.dropCache()
        _ = try await client.siteRoom(site: "example.com")
        #expect(http.requestCount == 2)
    }

    @Test func failuresAreNotCached() async {
        let http = FakeHTTP(handler: FakeHTTP.answer("", status: 503))
        let client = testClient(http)
        _ = try? await client.siteRoom(site: "example.com")
        _ = try? await client.siteRoom(site: "example.com")
        #expect(http.requestCount == 2)
    }

    @Test func clearingDuringARequestKeepsItsAnswerOutOfTheCache() async throws {
        let gate = Gate()
        let http = FakeHTTP { request in
            try await gate.wait()
            return try await FakeHTTP.answer(ChatJSON.emptyRoom)(request)
        }
        let client = testClient(http)
        let first = Task { try await client.siteRoom(site: "example.com") }
        await until { gate.waiting == 1 }
        await client.dropCache()
        gate.open()
        _ = try await first.value
        _ = try await client.siteRoom(site: "example.com")
        #expect(http.requestCount == 2)
    }

    @Test func anOlderAnswerNeverReplacesANewerOne() async throws {
        let firstGate = Gate()
        let calls = Mutex(0)
        let http = FakeHTTP { request in
            let call = calls.withLock { calls in
                calls += 1
                return calls
            }
            if call == 1 {
                try await firstGate.wait()
                return try await FakeHTTP.answer(#"{"site":"example.com","state":"blocked","siteThread":null,"threads":[],"pageHashes":[]}"#)(request)
            }
            return try await FakeHTTP.answer(ChatJSON.emptyRoom)(request)
        }
        let client = testClient(http)
        let older = Task { try await client.siteRoom(site: "example.com") }
        await until { firstGate.waiting == 1 }
        #expect(try await client.siteRoom(site: "example.com").state == .open)
        firstGate.open()
        #expect(try await older.value.state == .blocked)
        #expect(try await client.siteRoom(site: "example.com").state == .open)
        #expect(http.requestCount == 2)
    }
}

@Suite(.timeLimit(.minutes(1))) struct ChatPrivacyTests {
    @Test func privateTabsNeverReachTheServer() async throws {
        #expect(FixedChoices.chatInPrivateTabs == false)
        #expect(!ChatClient.allowsChat(isPrivate: true))

        let http = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.emptyRoom))
        let client = testClient(http)
        await #expect(throws: ChatError.ineligible) { try await client.siteRoom(site: "example.com", isPrivate: true) }
        await #expect(throws: ChatError.ineligible) { try await client.thread(id: "abcDEF0123", isPrivate: true) }

        let connector = FakeConnector()
        let live = ChatLive(connector: connector, baseURL: testBase, sleeper: FakeSleeper())
        let recorder = LiveRecorder()
        try await live.withSubscription(thread: "abcDEF0123", isPrivate: true) { await recorder.read($0.events) }
        #expect(recorder.outcome == .failed(.ineligible))
        #expect(http.requestCount == 0)
        #expect(connector.connectCount == 0)

        _ = try await client.siteRoom(site: "example.com")
        await #expect(throws: ChatError.ineligible) { try await client.siteRoom(site: "example.com", isPrivate: true) }
    }

    @Test func isolatedRunsSendNothing() async throws {
        let http = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.emptyRoom))
        let connector = FakeConnector()
        let service = LiveChatService(
            client: testClient(http),
            live: ChatLive(connector: connector, baseURL: testBase, sleeper: FakeSleeper()),
            allowsNetwork: false
        )
        await #expect(throws: ChatError.offline) { try await service.siteRoom(site: "example.com") }
        await #expect(throws: ChatError.offline) { try await service.thread(id: "abcDEF0123") }
        let recorder = LiveRecorder()
        try await service.withSubscription(thread: "abcDEF0123") { await recorder.read($0.events) }
        #expect(recorder.outcome == .failed(.offline))
        #expect(http.requestCount == 0)
        #expect(connector.connectCount == 0)
    }

    @Test func launchPicksTheService() async {
        let isolated = ChatServices.make(arguments: [], isolatedRun: true)
        #expect(isolated is LiveChatService)
        await #expect(throws: ChatError.offline) { try await isolated.siteRoom(site: "example.com") }
        #expect(ChatServices.make(arguments: [], isolatedRun: false) is LiveChatService)
    }

    /// The scripted stand-in exists in Debug only; Release ignores the argument and still sends
    /// nothing in an isolated run.
    @Test func scriptedArgumentPicksTheStandInInDebugOnly() async {
        let scripted = ChatServices.make(arguments: [ChatServices.scriptedArgument], isolatedRun: true)
        #if DEBUG
        #expect(scripted is ScriptedChat)
        #else
        #expect(scripted is LiveChatService)
        await #expect(throws: ChatError.offline) { try await scripted.siteRoom(site: "example.com") }
        #endif
    }

    @Test func liveServiceGoesThroughTheClient() async throws {
        let http = FakeHTTP(handler: FakeHTTP.answer(ChatJSON.emptyRoom))
        let service = LiveChatService(
            client: testClient(http),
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

// MARK: The real URLSession download (review round 2)

/// Answers for one test session only (its configuration's `protocolClasses`), never the shared
/// one: each URL path picks a behaviour, and `stopLoading` is recorded, which is how a test sees
/// the download cancelled.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    enum Behaviour: Sendable {
        /// The body, then the end.
        case body(Data)
        /// A declared length and a first small piece of the body; never ends by itself. (With a
        /// `Content-Type`, URLSession hands the response over without waiting to sniff the body.)
        case declared(length: Int)
        /// These chunks with no length, then nothing more; never ends by itself.
        case chunks([Data])
    }

    private static let state = Mutex<(behaviours: [String: Behaviour], started: Set<String>, stopped: Set<String>)>(([:], [], []))

    static func set(_ behaviour: Behaviour, for path: String) {
        state.withLock { $0.behaviours[path] = behaviour }
    }

    static func started(_ path: String) -> Bool { state.withLock { $0.started.contains(path) } }
    static func stopped(_ path: String) -> Bool { state.withLock { $0.stopped.contains(path) } }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let behaviour = Self.state.withLock { state in
            state.started.insert(path)
            return state.behaviours[path]
        }
        Changes.notify()
        guard let client, let url = request.url, let behaviour else { return }
        switch behaviour {
        case .body(let data):
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "\(data.count)", "Content-Type": "application/json"])!
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(self, didLoad: data)
            client.urlProtocolDidFinishLoading(self)
        case .declared(let length):
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "\(length)", "Content-Type": "application/json"])!
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(self, didLoad: Data(repeating: 0, count: 10))
        case .chunks(let chunks):
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Transfer-Encoding": "chunked", "Content-Type": "application/json"])!
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in chunks { client.urlProtocol(self, didLoad: chunk) }
        }
    }

    override func stopLoading() {
        let path = request.url?.path ?? ""
        Self.state.withLock { _ = $0.stopped.insert(path) }
        Changes.notify()
    }
}

@Suite(.serialized, .timeLimit(.minutes(1))) struct ChatDownloadTests {
    private let http = URLSessionChatHTTP(session: StubProtocol.session())

    private func request(_ path: String) -> URLRequest {
        URLRequest(url: URL(string: "https://stub.test\(path)")!)
    }

    @Test func aBodyWithinTheLimitArrivesWhole() async throws {
        StubProtocol.set(.body(Data(repeating: 1, count: 1_000)), for: "/ok")
        let (data, response) = try await http.load(request("/ok"), limit: 1_000)
        #expect(data.count == 1_000)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
    }

    @Test func aDeclaredOversizeStopsTheDownloadAtTheHeaders() async {
        StubProtocol.set(.declared(length: 2_000), for: "/declared")
        await #expect(throws: ChatError.badResponse) { try await http.load(request("/declared"), limit: 1_000) }
        // The stub never ends by itself: only the client's cancel can have stopped it.
        await until { StubProtocol.stopped("/declared") }
    }

    @Test func aChunkedOversizeStopsTheDownloadPastTheLimit() async {
        StubProtocol.set(.chunks(Array(repeating: Data(repeating: 2, count: 400), count: 5)), for: "/chunked")
        await #expect(throws: ChatError.badResponse) { try await http.load(request("/chunked"), limit: 1_000) }
        await until { StubProtocol.stopped("/chunked") }
    }

    @Test func cancellingMidDownloadStopsIt() async {
        StubProtocol.set(.chunks([Data(repeating: 3, count: 100)]), for: "/stall")
        let http = http
        let load = Task { try await http.load(URLRequest(url: URL(string: "https://stub.test/stall")!), limit: 1_000) }
        await until { StubProtocol.started("/stall") }
        load.cancel()
        await #expect(throws: (any Error).self) { try await load.value }
        await until { StubProtocol.stopped("/stall") }
    }

    @Test func theClientMapsAnOversizeToBadResponse() async {
        StubProtocol.set(.declared(length: 5_000_000), for: "/v1/s/example.com")
        let client = ChatClient(http: http, baseURL: URL(string: "https://stub.test/v1")!, sleeper: FakeSleeper())
        await #expect(throws: ChatError.badResponse) { try await client.siteRoom(site: "example.com") }
    }
}
