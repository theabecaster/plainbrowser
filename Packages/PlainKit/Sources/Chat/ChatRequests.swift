import BrowserCore
import Foundation
import Synchronization

/// The contract's read URLs under a base such as `https://chat.example/v1`.
enum ChatEndpoint {
    /// `GET {base}/s/{site}`. Only a site the contract's grammar allows (`ChatWire.isSite`) gets
    /// a URL, and it is percent-encoded as one segment besides.
    static func siteRoom(_ site: String, base: URL) -> URL? {
        guard ChatWire.isSite(site) else { return nil }
        return url(base: base, path: ["s", site])
    }

    /// `GET {base}/t/{id}?before=&limit=`.
    static func thread(_ id: String, before: Int?, limit: Int, base: URL) -> URL? {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let before { query.insert(URLQueryItem(name: "before", value: String(before)), at: 0) }
        return url(base: base, path: ["t", id], query: query)
    }

    /// `GET {base}/t/{id}/live` as a WebSocket URL: `wss` for `https`, `ws` for `http`. No query:
    /// the server replays nothing, so there is no cursor to send.
    static func live(_ id: String, base: URL) -> URL? {
        guard let url = url(base: base, path: ["t", id, "live"]),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        switch components.scheme?.lowercased() {
        case "https": components.scheme = "wss"
        case "http": components.scheme = "ws"
        default: return nil
        }
        return components.url
    }

    /// Unreserved characters only (RFC 3986), so each piece stays one segment.
    private static let segmentAllowed = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~"
    )

    private static func url(base: URL, path: [String], query: [URLQueryItem] = []) -> URL? {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        var segments: [String] = []
        for piece in path {
            // "." and ".." would be read as path steps; nothing the contract makes looks like that.
            guard !piece.isEmpty, piece != ".", piece != "..",
                  let encoded = piece.addingPercentEncoding(withAllowedCharacters: segmentAllowed)
            else { return nil }
            segments.append(encoded)
        }
        var basePath = components.percentEncodedPath
        while basePath.hasSuffix("/") { basePath.removeLast() }
        components.percentEncodedPath = basePath + "/" + segments.joined(separator: "/")
        components.queryItems = query.isEmpty ? nil : query
        components.fragment = nil
        return components.url
    }
}

extension ChatError {
    /// The error for an HTTP answer that isn't a success: the body's code when it has a known
    /// one, else what the status means. `Retry-After` is read for `rate_limited`.
    init(status: Int, body: Data, retryAfter: String?) {
        // Held to a day: a larger value is not a wait anyone would honour.
        let wait = retryAfter.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            .map { Duration.seconds(min(max(0, $0), 86_400)) }
        switch ChatWire.errorCode(from: body) {
        case "not_found": self = .notFound
        case "ineligible": self = .ineligible
        case "blocked_site": self = .blockedSite
        case "removed": self = .removed
        case "unauthorized": self = .unauthorized
        case "rate_limited": self = .rateLimited(retryAfter: wait)
        case "too_long": self = .tooLong
        case "held": self = .held
        case "bad_request": self = .badRequest
        case "internal": self = .unavailable
        default:
            switch status {
            case 202: self = .held
            // The contract's statuses (site-chat-api.md, "Basics"), for a body without a known code.
            case 400, 405, 422, 426: self = .badRequest
            case 401: self = .unauthorized
            case 403: self = .blockedSite
            case 404: self = .notFound
            case 410: self = .removed
            case 413: self = .tooLong
            case 429: self = .rateLimited(retryAfter: wait)
            case 500...599: self = .unavailable
            default: self = .badResponse
            }
        }
    }

    /// The error for a request that got no answer, or `nil` when it was cancelled (the caller
    /// throws `CancellationError` instead).
    init?(transport error: any Error) {
        if error is CancellationError { return nil }
        if let error = error as? ChatError {
            self = error
            return
        }
        guard let error = error as? URLError else {
            self = .unavailable
            return
        }
        switch error.code {
        case .cancelled:
            return nil
        case .timedOut:
            self = .timedOut
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff, .callIsActive:
            self = .offline
        case .badServerResponse, .cannotParseResponse, .cannotDecodeContentData, .cannotDecodeRawData, .zeroByteResource:
            self = .badResponse
        default:
            // No such host (as `chat.invalid` answers), refused, TLS failures: the server is out of reach.
            self = .unavailable
        }
    }
}

/// Runs `operation` against a deadline on `sleeper`: throws `ChatError.timedOut` once `timeout`
/// passes, `CancellationError` when the caller is cancelled, and otherwise what `operation` gives.
///
/// Structured: both the operation and the deadline are child tasks, and this returns only once
/// both have ended. So nothing is left running afterwards, which needs `operation` to end when it
/// is cancelled; every seam it is used with (`ChatHTTPLoading`, `ChatSocket`, the handshake)
/// promises that.
func withChatTimeout<T: Sendable>(
    _ timeout: Duration,
    sleeper: any ChatSleeping = ChatTaskSleeper(),
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    return try await withThrowingTaskGroup(of: ChatTimed<T>.self) { group in
        group.addTask { .done(try await operation()) }
        group.addTask {
            try await sleeper.sleep(for: timeout)
            return .timedOut
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw CancellationError() }
        try Task.checkCancellation()
        switch first {
        case .done(let value): return value
        case .timedOut: throw ChatError.timedOut
        }
    }
}

/// What finished first in `withChatTimeout`.
enum ChatTimed<T: Sendable>: Sendable {
    case done(T)
    case timedOut
}

extension Duration {
    var chatSeconds: TimeInterval {
        let (seconds, attoseconds) = components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }
}

// MARK: Loading with a size limit

/// Loads one chat request, reading at most `limit` bytes of body.
///
/// Chat's own seam rather than BrowserCore's `HTTPLoading`: that one hands back the whole body,
/// so a size check could only come after the download, and changing it would touch search
/// suggestions too. Here the limit bounds the download itself.
public protocol ChatHTTPLoading: Sendable {
    /// The body and response. Throws `ChatError.badResponse` as soon as the body is longer than
    /// `limit` (by its declared length, or while reading it), and stops the download there.
    func load(_ request: URLRequest, limit: Int) async throws -> (Data, URLResponse)
}

/// `ChatHTTPLoading` over a URLSession: the body streams in and the download is cancelled the
/// moment it passes the limit.
public struct URLSessionChatHTTP: ChatHTTPLoading {
    private let session: URLSession

    public init(session: URLSession) {
        self.session = session
    }

    public func load(_ request: URLRequest, limit: Int) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        do {
            if response.expectedContentLength > Int64(limit) { throw ChatError.badResponse }
            return (try await ChatDownload.collect(bytes, limit: limit), response)
        } catch {
            bytes.task.cancel()
            throw error
        }
    }
}

enum ChatDownload {
    /// The bytes of `bytes`, throwing `ChatError.badResponse` once there are more than `limit`.
    static func collect<Bytes: AsyncSequence>(_ bytes: Bytes, limit: Int) async throws -> Data where Bytes.Element == UInt8 {
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw ChatError.badResponse }
            data.append(byte)
        }
        return data
    }
}

/// How long a room may be kept: the response's `max-age` (contract: at most 60 s, counted from
/// before the server's read), less any `Age` a cache in between added, never above `ceiling`.
/// Nil when it may not be kept at all (`no-store`, `no-cache`, `private`, or no time left). A
/// response without `Cache-Control` gets the ceiling, the contract's own value.
enum ChatFreshness {
    static func lifetime(of response: HTTPURLResponse, ceiling: Duration) -> Duration? {
        var lifetime = ceiling
        if let control = response.value(forHTTPHeaderField: "Cache-Control") {
            for directive in control.split(separator: ",") {
                let parts = directive.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                switch parts.first {
                case "no-store", "no-cache", "private":
                    return nil
                case "max-age":
                    guard parts.count == 2, let seconds = Int(parts[1]), seconds >= 0 else { return nil }
                    lifetime = min(lifetime, .seconds(min(seconds, 86_400)))
                default:
                    continue
                }
            }
        }
        if let age = response.value(forHTTPHeaderField: "Age").flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }), age > 0 {
            lifetime -= .seconds(min(age, 86_400))
        }
        return lifetime > .zero ? lifetime : nil
    }
}
