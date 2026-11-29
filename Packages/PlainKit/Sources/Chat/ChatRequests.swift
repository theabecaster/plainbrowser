import BrowserCore
import Foundation
import Synchronization

/// The contract's read URLs under a base such as `https://chat.example/v1`.
enum ChatEndpoint {
    /// `GET {base}/s/{site}`, the site percent-encoded as one path segment: `/` and `@` in a
    /// path-based site key (`github.com/owner/repo`, `youtube.com/@channel`) are escaped, never
    /// path separators.
    static func siteRoom(_ site: String, base: URL) -> URL? {
        url(base: base, path: ["s", site])
    }

    /// `GET {base}/t/{id}?before=&limit=`.
    static func thread(_ id: String, before: Int?, limit: Int, base: URL) -> URL? {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let before { query.insert(URLQueryItem(name: "before", value: String(before)), at: 0) }
        return url(base: base, path: ["t", id], query: query)
    }

    /// `GET {base}/t/{id}/live?after=` as a WebSocket URL: `wss` for `https`, `ws` for `http`.
    static func live(_ id: String, after: Int, base: URL) -> URL? {
        guard let url = url(base: base, path: ["t", id, "live"], query: [URLQueryItem(name: "after", value: String(after))]),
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
        let wait = retryAfter.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }.map { Duration.seconds(max(0, $0)) }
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

/// Runs `operation` against a deadline, as `SuggestionClient` does: throws `ChatError.timedOut`
/// once `timeout` passes and `CancellationError` as soon as the caller is cancelled. Either way it
/// returns at once and cancels `operation` without waiting for it, so a loader that ignores
/// cancellation cannot hold the caller.
func withChatTimeout<T: Sendable>(
    _ timeout: Duration,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let outcome = ChatOutcome<T>()
    let work = Task {
        do { outcome.resolve(.success(try await operation())) } catch { outcome.resolve(.failure(error)) }
    }
    let timer = Task {
        try? await Task.sleep(for: timeout)
        outcome.resolve(.failure(ChatError.timedOut))
    }
    defer {
        work.cancel()
        timer.cancel()
    }
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            outcome.attach(continuation)
        }
    } onCancel: {
        outcome.resolve(.failure(CancellationError()))
    }
}

/// The first of several racing results, handed to one waiting continuation exactly once.
final class ChatOutcome<T: Sendable>: Sendable {
    private struct State {
        var result: Result<T, any Error>?
        var continuation: CheckedContinuation<T, any Error>?
    }

    private let state = Mutex(State())

    /// Records `result` if nothing was recorded yet, and resumes the waiter if there is one.
    func resolve(_ result: Result<T, any Error>) {
        let waiter = state.withLock { state -> CheckedContinuation<T, any Error>? in
            guard state.result == nil else { return nil }
            state.result = result
            defer { state.continuation = nil }
            return state.continuation
        }
        waiter?.resume(with: result)
    }

    /// Waits for the first result; resumes at once if it is already in.
    func attach(_ continuation: CheckedContinuation<T, any Error>) {
        let ready = state.withLock { state -> Result<T, any Error>? in
            if let result = state.result { return result }
            state.continuation = continuation
            return nil
        }
        if let ready { continuation.resume(with: ready) }
    }
}

extension Duration {
    var chatSeconds: TimeInterval {
        let (seconds, attoseconds) = components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }
}
