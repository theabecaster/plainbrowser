#if DEBUG
import BrowserCore
import Foundation
@testable import Messages
import Testing

/// Debug's offline switch (`DebugNetwork`, `DebugOfflineTransport`): with it on, every call fails as
/// with no network and an open stream ends; with it off, calls go through.
@Suite(.serialized) struct DebugOfflineTransportTests {
    private struct Base: MessagesTransport {
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            (Data("ok".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
            let head = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            // A stream that stays open, as the event stream does: its continuation is held (a
            // dropped one finishes the stream at once, before the switch could end it; tier 1 on
            // the iPhone 17, 2026-12-16).
            return (head, AsyncThrowingStream { continuation in
                // Held by its own end: open until the reader stops reading.
                continuation.onTermination = { _ in _ = continuation }
            })
        }
    }

    private let request = URLRequest(url: URL(string: "https://api.dev.plainbrowser.com/v1/x")!)

    @Test func callsGoThroughWhileOnline() async throws {
        DebugNetwork.offline.store(false, ordering: .relaxed)
        let (data, _) = try await DebugOfflineTransport(base: Base()).data(for: request)
        #expect(data == Data("ok".utf8))
    }

    @Test func callsFailWhileOffline() async {
        DebugNetwork.offline.store(true, ordering: .relaxed)
        defer { DebugNetwork.offline.store(false, ordering: .relaxed) }
        await #expect(throws: URLError.self) { try await DebugOfflineTransport(base: Base()).data(for: request) }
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
