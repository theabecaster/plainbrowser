import BrowserCore
import Foundation

/// The network seam (plan §8: "Seams for HTTP, the event stream…, each with a scripted double").
protocol MessagesTransport: Sendable {
    /// One request and its whole answer. Throws only for a transport failure.
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
    /// A streamed answer: the head, then the body in chunks as they arrive.
    func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>)
    /// One request whose answer may be at most `limit` bytes. A longer one throws as soon as it
    /// shows (its length header, or the byte past the limit), never read whole first.
    func data(for request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse)
}

extension MessagesTransport {
    /// Test doubles answer from memory: the whole answer, then the same check.
    func data(for request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await data(for: request)
        guard data.count <= limit else { throw URLError(.dataLengthExceedsMaximum) }
        return (data, response)
    }
}

/// URLSession, with no cookies, no cache and no credentials store: the token travels only in
/// the header Messages sets (docs/messages-auth.md §7.1).
final class URLSessionTransport: MessagesTransport {
    private let session: URLSession
    private let streamSession: URLSession

    /// `protocolClasses`: tests only, a stub in place of the network.
    init(protocolClasses: [AnyClass]? = nil) {
        func configuration(resourceTimeout: TimeInterval) -> URLSessionConfiguration {
            let c = URLSessionConfiguration.ephemeral
            if let protocolClasses { c.protocolClasses = protocolClasses }
            c.httpCookieStorage = nil
            c.httpShouldSetCookies = false
            c.urlCache = nil
            c.urlCredentialStorage = nil
            c.requestCachePolicy = .reloadIgnoringLocalCacheData
            c.timeoutIntervalForRequest = FixedChoices.messagesRequestTimeout
            c.timeoutIntervalForResource = resourceTimeout
            c.waitsForConnectivity = false
            return c
        }
        session = URLSession(configuration: configuration(resourceTimeout: FixedChoices.messagesRequestTimeout * 3))
        let streaming = configuration(resourceTimeout: FixedChoices.messagesStreamMaxAge)
        // The stream's own silence limit: no byte for this long ends it.
        streaming.timeoutIntervalForRequest = FixedChoices.messagesStreamSilence
        streamSession = URLSession(configuration: streaming)
    }

    deinit {
        session.invalidateAndCancel()
        streamSession.invalidateAndCancel()
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    func data(for request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.expectedContentLength <= Int64(limit) else {
            bytes.task.cancel()
            throw URLError(.dataLengthExceedsMaximum)
        }
        var data = Data()
        data.reserveCapacity(http.expectedContentLength > 0 ? Int(http.expectedContentLength) : min(limit, 1 << 16))
        for try await byte in bytes {
            guard data.count < limit else {
                bytes.task.cancel()
                throw URLError(.dataLengthExceedsMaximum)
            }
            data.append(byte)
        }
        return (data, http)
    }

    func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
        let (bytes, response) = try await streamSession.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        let chunks = AsyncThrowingStream<Data, any Error> { continuation in
            let task = Task {
                do {
                    // Lines are the stream's own unit; a chunk per line keeps events prompt.
                    var buffer = Data()
                    for try await byte in bytes {
                        buffer.append(byte)
                        if byte == 0x0A {
                            continuation.yield(buffer)
                            buffer = Data()
                        }
                    }
                    if !buffer.isEmpty { continuation.yield(buffer) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
                bytes.task.cancel()
            }
        }
        return (http, chunks)
    }
}
