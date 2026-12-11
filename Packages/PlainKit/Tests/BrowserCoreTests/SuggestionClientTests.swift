import BrowserCore
import Foundation
import Synchronization
import Testing

@Suite struct SuggestionParsingTests {
    @Test(arguments: [
        (SuggestionSource.google, SuggestionFixtures.google, 10, "swift ui documentation"),
        (.duckDuckGo, SuggestionFixtures.duckDuckGo, 8, "swift ui tutorial"),
        (.brave, SuggestionFixtures.brave, 8, "swiftui tutorial"),
        (.kagi, SuggestionFixtures.kagi, 10, "swift ui windows"),
    ])
    func recordedResponsesParse(source: SuggestionSource, body: String, count: Int, second: String) throws {
        let suggestions = try source.parse(Data(body.utf8))
        #expect(suggestions.count == count)
        #expect(suggestions[1] == second)
    }

    @Test func startpageDuplicatesAreDropped() throws {
        #expect(try SuggestionSource.startpage.parse(Data(SuggestionFixtures.startpage.utf8)) == ["swift ui"])
    }

    @Test func unicodeSurvives() throws {
        let suggestions = try SuggestionSource.google.parse(Data(SuggestionFixtures.googleUnicode.utf8))
        #expect(suggestions == ["café", "café au lait", "café de flore"])
    }

    @Test func latin1BodyIsDecodedWithItsCharset() throws {
        let body = try #require(#"["caf\#u{e9}",["caf\#u{e9} noir"]]"#.data(using: .isoLatin1))
        #expect(try SuggestionSource.google.parse(body, textEncoding: .isoLatin1) == ["café noir"])
    }

    @Test func blanksAreSkipped() throws {
        let body = Data(#"["q",["  ", "a", 3, "A ", null, "b"]]"#.utf8)
        #expect(try SuggestionSource.duckDuckGo.parse(body) == ["a", "b"])
    }

    @Test(arguments: [#"{"q": []}"#, #"["q"]"#, "<html>", "", #"["q", "not a list"]"#])
    func malformedBodiesThrow(body: String) {
        #expect(throws: (any Error).self) { try SuggestionSource.duckDuckGo.parse(Data(body.utf8)) }
    }

    @Test(arguments: [
        (SuggestionSource.google, "https://suggestqueries.google.com/complete/search?client=firefox&q=a%2Bb%26c%20d"),
        (.duckDuckGo, "https://duckduckgo.com/ac/?q=a%2Bb%26c%20d&type=list"),
        (.brave, "https://search.brave.com/api/suggest?q=a%2Bb%26c%20d"),
        (.kagi, "https://kagi.com/api/autosuggest?q=a%2Bb%26c%20d"),
        (.startpage, "https://www.startpage.com/osuggestions?q=a%2Bb%26c%20d"),
    ])
    func endpoints(source: SuggestionSource, expected: String) {
        #expect(source.endpoint(for: "a+b&c d")?.absoluteString == expected)
    }
}

/// A fake network: records requests and answers through `handler`.
final class FakeHTTP: HTTPLoading {
    let requests = Mutex<[URL]>([])
    let handler: @Sendable (URLRequest) async throws -> (Data, URLResponse)

    init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
        self.handler = handler
    }

    func load(_ request: URLRequest) async throws -> (Data, URLResponse) {
        requests.withLock { $0.append(request.url!) }
        return try await handler(request)
    }

    var requestCount: Int { requests.withLock(\.count) }

    static func ok(_ body: String, status: Int = 200, charset: String = "utf-8") -> @Sendable (URLRequest) async throws -> (Data, URLResponse) {
        { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: nil,
                headerFields: ["Content-Type": "application/json; charset=\(charset)"]
            )!
            return (Data(body.utf8), response)
        }
    }
}

@Suite struct SuggestionClientTests {
    @Test func fetchesFromTheEngineSourceAndCapsTheList() async throws {
        let http = FakeHTTP(handler: FakeHTTP.ok(SuggestionFixtures.kagi))
        let client = SuggestionClient(http: http, limit: 3)
        let suggestions = try await client.suggestions(for: " swift ui ", engine: .kagi)
        #expect(suggestions == ["swift ui tutorial", "swift ui windows", "swift uikit"])
        #expect(http.requests.withLock(\.self).map(\.host) == ["kagi.com"])
    }

    @Test func enginesWithoutEndpointsAskDuckDuckGo() async throws {
        let http = FakeHTTP(handler: FakeHTTP.ok(SuggestionFixtures.duckDuckGo))
        let client = SuggestionClient(http: http)
        _ = try await client.suggestions(for: "swift ui", engine: .bing)
        _ = try await client.suggestions(for: "swift uikit", engine: try .custom(name: "X", template: "https://x.example/?q=%s"))
        #expect(http.requests.withLock(\.self).map(\.host) == ["duckduckgo.com", "duckduckgo.com"])
    }

    @Test func blankQueryMakesNoRequest() async throws {
        let http = FakeHTTP(handler: FakeHTTP.ok(SuggestionFixtures.google))
        let client = SuggestionClient(http: http)
        #expect(try await client.suggestions(for: "   ", engine: .google).isEmpty)
        #expect(http.requestCount == 0)
    }

    @Test func badStatusThrows() async {
        let client = SuggestionClient(http: FakeHTTP(handler: FakeHTTP.ok("", status: 503)))
        await #expect(throws: SuggestionError.badStatus(503)) {
            try await client.suggestions(for: "a", engine: .google)
        }
    }

    /// The server would answer after 600 s: the timed-out error can only come from the client's
    /// own 50 ms deadline (a client that waited hits the time limit). No wall-clock bound: a
    /// loaded test Mac stretches those.
    @Test(.timeLimit(.minutes(1))) func slowServerTimesOut() async {
        let http = FakeHTTP { _ in
            try await Task.sleep(for: .seconds(600))
            throw URLError(.timedOut)
        }
        let client = SuggestionClient(http: http, timeout: .milliseconds(50))
        await #expect(throws: SuggestionError.timedOut) {
            try await client.suggestions(for: "a", engine: .google)
        }
    }

    /// The loader ignores cancellation and answers only when the test lets it, after the call:
    /// the call can only have ended at its own deadline (a client that waited for the loader hits
    /// the time limit). No wall-clock bound.
    @Test(.timeLimit(.minutes(1))) func deadlineHoldsEvenIfTheLoaderIgnoresCancellation() async {
        let gate = LoaderGate()
        let http = FakeHTTP { request in
            // Not cancellable: resumes when the test signals, whatever happens to the task.
            await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    gate.waitForRelease()
                    continuation.resume()
                }
            }
            return try await FakeHTTP.ok(SuggestionFixtures.google)(request)
        }
        let client = SuggestionClient(http: http, timeout: .milliseconds(50))
        await #expect(throws: SuggestionError.timedOut) {
            try await client.suggestions(for: "a", engine: .google)
        }
        #expect(!gate.fellBack, "the call ended before the loader's fallback answer")
        gate.release()
    }

    /// A loader's answer the test releases. So a client that waits for the loader can't hang the
    /// test (a time limit waits for the test's body), it also comes by itself after 20 s, and
    /// `fellBack` says so: the test fails on it.
    final class LoaderGate: @unchecked Sendable {
        private let semaphore = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var _fellBack = false
        var fellBack: Bool { lock.withLock { _fellBack } }
        func waitForRelease() {
            if semaphore.wait(timeout: .now() + 20) == .timedOut { lock.withLock { _fellBack = true } }
        }
        func release() { semaphore.signal() }
    }

    @Test(.timeLimit(.minutes(1))) func newKeystrokeCancelsThePreviousRequest() async throws {
        let http = FakeHTTP { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "q" }?.value
            if query == "s" {
                // Hold the first keystroke's request until it is cancelled (it never answers in
                // the test's time: a request left running hits the time limit).
                try await Task.sleep(for: .seconds(600))
            }
            return try await FakeHTTP.ok(SuggestionFixtures.google)(request)
        }
        let client = SuggestionClient(http: http, timeout: .seconds(60))

        let first = Task { try await client.suggestions(for: "s", engine: .google) }
        while http.requestCount == 0 { await Task.yield() }

        let second = try await client.suggestions(for: "sw", engine: .google)
        #expect(second.first == "swift ui")

        await #expect(throws: CancellationError.self) { try await first.value }
    }

    @Test func callerCancellationStopsTheRequest() async {
        let http = FakeHTTP { _ in
            try await Task.sleep(for: .seconds(30))
            return (Data(), URLResponse())
        }
        let client = SuggestionClient(http: http, timeout: .seconds(60))
        let task = Task { try await client.suggestions(for: "a", engine: .google) }
        while http.requestCount == 0 { await Task.yield() }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
