import BrowserCore
import Foundation
@testable import Messages
import Synchronization
import Testing

/// A bundle that still drains on a slow link is not cut off after 20 s of silence.
@Suite struct RequestTimeoutTests {
    /// 14,500 bytes is a text to a group's 16 devices, which needs about 27 s at 5 kbit/s.
    @Test(arguments: [(0, 20.0), (2_071, 20), (7_200, 20), (14_500, 32.2), (40_000, 60), (4 << 20, 60)])
    func theLimitGrowsWithTheBody(bytes: Int, seconds: TimeInterval) async throws {
        let request = try await Self.api().waitingForTheBody.request("POST", "/v1/bundles", token: "t", body: Data(count: bytes))
        #expect(abs(request.timeoutInterval - seconds) < 0.05)
    }

    @Test func onlyWhoAsksGetsALongerLimit() async throws {
        let unset = URLRequest(url: Self.base).timeoutInterval
        let plain = try await Self.api().request("POST", "/v1/history/records", token: "t", body: Data(count: 40_000))
        #expect(plain.timeoutInterval == unset)
        let bodiless = try await Self.api().waitingForTheBody.request("GET", "/v1/queue", token: "t")
        #expect(bodiless.timeoutInterval == unset)
        // The Share sheet's own limit: someone watches it.
        let watched = try await Self.api(timeout: 10).waitingForTheBody.request("POST", "/v1/bundles", token: "t", body: Data(count: 14_500))
        #expect(watched.timeoutInterval == 10)
    }

    /// What URLSession takes, past the session's own 20 s.
    @Test func theSessionTakesTheLongerLimit() async throws {
        let api = Self.api(transport: URLSessionTransport(protocolClasses: [LimitSeen.self])).waitingForTheBody
        try await api.send(try await api.request("POST", "/v1/bundles", token: "t", body: Data(count: 14_500)))
        let limit = try #require(LimitSeen.seconds.withLock { $0.last })
        #expect(abs(limit - 32.2) < 0.05)
    }

    @Test func aLongTextsBundleHasItAndItsHistoryHasNot() async throws {
        let pair = try await Pair.make()
        _ = await pair.ana.send(String(repeating: "\u{1F33B}", count: 3_500), in: pair.conversation)
        let isLarge: @Sendable ((bytes: Int, seconds: TimeInterval)) -> Bool = { $0.bytes > 14_500 }
        try await eventually("the text and its history went up") {
            let posts = await pair.server.bodyLimits
            return posts["POST /v1/bundles"]?.contains(where: isLarge) == true && posts["POST /v1/history/records"]?.contains(where: isLarge) == true
        }
        let posts = await pair.server.bodyLimits
        for post in posts["POST /v1/bundles"] ?? [] {
            #expect(abs(post.seconds - FixedChoices.messagesRequestTimeout(bytes: post.bytes)) < 0.05)
        }
        let unset = URLRequest(url: Self.base).timeoutInterval
        for post in posts["POST /v1/history/records"] ?? [] { #expect(post.seconds == unset) }
        await pair.stop()
    }

    /// Not only a bundle: someone waits for this too.
    @Test func aProfileWithAPhotoHasIt() async throws {
        let pair = try await Pair.make()
        try await pair.ana.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: Data((0..<20_000).map { UInt8(truncatingIfNeeded: $0) })))
        let sent = try #require(await pair.server.bodyLimits["PUT /v1/account/profile"]?.last)
        #expect(sent.bytes > 14_500)
        #expect(abs(sent.seconds - FixedChoices.messagesRequestTimeout(bytes: sent.bytes)) < 0.05)
        await pair.stop()
    }

    /// A request's total limit would otherwise end it first.
    @Test func theSessionLastsAsLongAsTheLongestLimit() throws {
        let transport = Mirror(reflecting: URLSessionTransport())
        let session = try #require((transport.descendant("session") ?? transport.descendant("requests", "session")) as? URLSession)
        #expect(session.configuration.timeoutIntervalForResource >= FixedChoices.messagesRequestTimeout(bytes: .max))
    }

    private static let base = URL(string: "https://fake.invalid")!

    private static func api(transport: any MessagesTransport = FakeServer(), timeout: TimeInterval? = nil) -> MessagesAPI {
        MessagesAPI(baseURL: base, clientHeader: "test", transport: transport, timeout: timeout)
    }
}

private final class LimitSeen: URLProtocol, @unchecked Sendable {
    static let seconds = Mutex<[TimeInterval]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.seconds.withLock { $0.append(request.timeoutInterval) }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
