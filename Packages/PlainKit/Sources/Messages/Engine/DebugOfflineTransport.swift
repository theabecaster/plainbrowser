#if DEBUG
import BrowserCore
import Foundation

/// Messages' network while Debug's offline switch is on (`DebugNetwork`): every call fails as
/// URLSession fails offline. Only under `-PlainOfflineSwitch`.
final class DebugOfflineTransport: MessagesTransport {
    private let base: any MessagesTransport

    init(base: any MessagesTransport) { self.base = base }

    private func check() throws {
        if DebugNetwork.isOffline { throw URLError(.notConnectedToInternet) }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try check()
        return try await base.data(for: request)
    }

    func timedData(for request: URLRequest, forLargeRow: Bool) async throws -> (Data, HTTPURLResponse, AnswerTime) {
        try check()
        return try await base.timedData(for: request, forLargeRow: forLargeRow)
    }

    func data(for request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        try check()
        return try await base.data(for: request, limit: limit)
    }

    func partData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try check()
        return try await base.partData(for: request)
    }

    func upload(_ request: URLRequest, fromFile file: URL, silence: TimeInterval?, progress: @escaping @Sendable (Double) -> Void) async throws -> HTTPURLResponse {
        try check()
        return try await base.upload(request, fromFile: file, silence: silence, progress: progress)
    }

    func download(
        _ request: URLRequest, limit: Int, to destination: URL, resuming: Bool, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> HTTPURLResponse {
        try check()
        return try await base.download(request, limit: limit, to: destination, resuming: resuming, progress: progress)
    }

    func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
        try check()
        let (head, body) = try await base.stream(for: request)
        let cut = AsyncThrowingStream<Data, any Error> { continuation in
            let forward = Task {
                do {
                    for try await chunk in body { continuation.yield(chunk) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            // The switch going on ends the stream, as a lost network does.
            let watch = Task {
                while !Task.isCancelled {
                    if DebugNetwork.isOffline {
                        // The error first: a cancelled forward would end the stream without it.
                        continuation.finish(throwing: URLError(.networkConnectionLost))
                        forward.cancel()
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            continuation.onTermination = { _ in
                forward.cancel()
                watch.cancel()
            }
        }
        return (head, cut)
    }
}
#endif
