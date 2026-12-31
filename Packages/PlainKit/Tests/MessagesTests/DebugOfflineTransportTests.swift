#if DEBUG
import BrowserCore
import Foundation
@testable import Messages
import Testing

/// `DebugNetwork` and `DebugOfflineTransport`: with the switch on, every call fails as with no
/// network and an open stream ends.
@Suite(.serialized) struct DebugOfflineTransportTests {
    private struct Base: MessagesTransport {
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            (Data("ok".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        func partData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) { (Data("part".utf8), try await data(for: request).1) }
        func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
            let head = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            // The continuation is held to keep the stream open: a dropped one finishes it at once,
            // before the switch could.
            return (head, AsyncThrowingStream { continuation in
                continuation.onTermination = { _ in _ = continuation }
            })
        }
    }

    private let request = URLRequest(url: URL(string: "https://api.dev.plainbrowser.com/v1/x")!)

    @Test func callsGoThroughWhileOnline() async throws {
        DebugNetwork.offline.store(false, ordering: .relaxed)
        let (data, _) = try await DebugOfflineTransport(base: Base()).data(for: request)
        #expect(data == Data("ok".utf8))
        #expect(try await DebugOfflineTransport(base: Base()).partData(for: request).0 == Data("part".utf8))
    }

    @Test func callsFailWhileOffline() async {
        DebugNetwork.offline.store(true, ordering: .relaxed)
        defer { DebugNetwork.offline.store(false, ordering: .relaxed) }
        await #expect(throws: URLError.self) { try await DebugOfflineTransport(base: Base()).data(for: request) }
        await #expect(throws: URLError.self) { try await DebugOfflineTransport(base: Base()).partData(for: request) }
    }

    @Test func anOpenStreamEndsWhenTheSwitchGoesOn() async throws {
        DebugNetwork.offline.store(false, ordering: .relaxed)
        defer { DebugNetwork.offline.store(false, ordering: .relaxed) }
        let (_, body) = try await DebugOfflineTransport(base: Base()).stream(for: request)
        DebugNetwork.offline.store(true, ordering: .relaxed)
        var ended: (any Error)?
        do { for try await _ in body {} } catch { ended = error }
        #expect((ended as? URLError)?.code == .networkConnectionLost)
    }
}
#endif
