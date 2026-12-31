import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import Synchronization
import Testing

/// An upload that still drains is not cut off after a small request's 20 s of silence.
@Suite struct UploadTimeoutTests {
    @Test(arguments: [(1_000, 20.0), (50_000, 20), (200_000, 80), (300_000, 120), (100 << 20, 120)])
    func theLimitGrowsWithTheBody(bytes: Int, seconds: TimeInterval) {
        #expect(FixedChoices.messagesUploadTimeout(bytes: bytes) == seconds)
    }

    @Test func aPhotosUploadCarriesItsLimit() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "plain-upload-\(UUID().uuidString)")
        try Data(repeating: 7, count: 300_000).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var put = URLRequest(url: try #require(URL(string: "https://fake.invalid/object")))
        put.httpMethod = "PUT"
        let answer = try await URLSessionTransport(protocolClasses: [LimitSeen.self]).upload(put, fromFile: file) { _ in }
        #expect(answer.statusCode == 200)
        #expect(LimitSeen.seconds.withLock { $0 } == [120])
    }

    /// Profile, group and card pictures, which go from memory.
    @Test func aPicturesUploadCarriesItsLimit() async throws {
        let pair = try await Pair.make()
        _ = await pair.ana.send("hi", in: pair.conversation)
        try await eventually("Ben has hi") { await pair.ben.texts(in: pair.conversation) == ["hi"] }
        let conversation = try #require(ID16(uuidString: pair.conversation))
        _ = try await pair.ana.engine.uploadSealed(Data(repeating: 7, count: 300_000), conversation: conversation, kind: .image)
        let limit = try #require(await pair.server.uploadTimeouts.last)
        #expect(limit >= 120 && limit < 125)
        await pair.stop()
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
