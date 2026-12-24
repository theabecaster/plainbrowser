import BrowserCore
import Foundation

/// How Notices reach the server: any session of the account, banned or not bound to a device
/// too (docs/messages-api.md §12b, `NeedBanOK`). `MessagesService` is the live one; the fixture
/// server (`NoticesFixtureServer`) answers the same requests in tests and captures.
public protocol NoticesTransport: Sendable {
    var apiBaseURL: URL { get }
    var clientHeader: String { get }
    /// Sends `request` with the session's token. Any HTTP status is returned, not thrown.
    func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// What a Notices call can end in, in the app's terms (api §12b, §14).
public enum NoticesError: Error, Equatable, Sendable {
    /// `404` on the list or the acknowledgment: this server has no Notices (an old server, or
    /// the routes are off). The app hides everything.
    case unavailable
    /// `404` on one entry or its appeal: it is gone (retracted, or another account's).
    case notFound
    case notSignedIn
    case offline
    /// A refusal that is a bug (`400`) or the server's trouble (5xx, an answer it can't read).
    case server
    /// `429`: try again after this moment.
    case limited(until: Date)
    /// `409 changed`: the decision moved on. Show `notice`; the draft stays.
    case changed(ModerationNotice)
    /// `409 moved`: the decision's target changed without a decision (deploy overlap; `notice` is
    /// non-current). Apply `notice`; the draft stays with its original target.
    case moved(ModerationNotice)
    /// `409 appeal_exists`: an appeal of this decision is in (a lost answer). Show `notice`.
    case appealExists(ModerationNotice)
    /// `409 appeal_closed`: not active, not shown yet, or past the window. Show `notice`.
    case appealClosed(ModerationNotice)
}

/// One page of the list, in the server's order: the standing ban, waiting appeals, unseen
/// entries, then the rest, newest change first inside each.
public struct NoticesPage: Equatable, Sendable {
    public var notices: [ModerationNotice]
    public var unseen: Int
    public var next: String?

    public init(notices: [ModerationNotice], unseen: Int, next: String?) {
        self.notices = notices
        self.unseen = unseen
        self.next = next
    }
}

/// The four routes of docs/messages-api.md §12b. No call runs at launch: the app reads the
/// list when it becomes active with a session.
public actor NoticesClient {
    private let transport: any NoticesTransport
    private let now: @Sendable () -> Date

    public init(transport: any NoticesTransport, now: @escaping @Sendable () -> Date = { Date() }) {
        self.transport = transport
        self.now = now
    }

    /// `GET /v1/account/notices[?before=]`.
    public func list(before cursor: String? = nil) async throws(NoticesError) -> NoticesPage {
        var parts = URLComponents(url: url("/v1/account/notices"), resolvingAgainstBaseURL: false)
        if let cursor { parts?.queryItems = [URLQueryItem(name: "before", value: cursor)] }
        guard let address = parts?.url else { throw .server }
        let data = try await send(request("GET", address, body: nil), notFound: .unavailable)
        guard let page = try? JSONDecoder().decode(NoticesWire.List.self, from: data) else { throw .server }
        let notices = page.notices.map(NoticesWire.value)
        // One row per entry (the server's contract): a page naming one twice is not used, nor one
        // with a revision below 1, which no acknowledgment could name (review 120-2).
        guard notices.count <= FixedChoices.noticesSeenBatch, Set(notices.map(\.id)).count == notices.count,
              notices.allSatisfy(Self.wellFormed) else { throw .server }
        // The account's unseen total is always sent (it decides whether the toast reads on): a page
        // without it is not used (review 114-3).
        guard let unseen = page.unseen else { throw .server }
        return NoticesPage(notices: notices, unseen: unseen, next: page.next)
    }

    /// `GET /v1/account/notices/{id}`.
    public func one(_ id: String) async throws(NoticesError) -> ModerationNotice {
        let data = try await send(request("GET", address("v1", "account", "notices", id), body: nil), notFound: .notFound, entry: id)
        guard let answer = try? JSONDecoder().decode(NoticesWire.One.self, from: data) else { throw .server }
        return try Self.checked(NoticesWire.value(answer.notice), entry: id)
    }

    /// `POST /v1/account/notices/seen`: sent before an entry is drawn at that revision. Answers
    /// each named entry as it now stands; a retracted or unknown one is left out. At most
    /// `FixedChoices`' 50 a call: the caller splits.
    public func seen(_ keys: [ModerationNotice.Key]) async throws(NoticesError) -> [ModerationNotice] {
        guard !keys.isEmpty else { return [] }
        let body = ["seen": keys.map { ["id": $0.id, "rev": $0.rev] as [String: Any] }]
        let data = try await send(request("POST", url("/v1/account/notices/seen"), body: body), notFound: .unavailable)
        guard let answer = try? JSONDecoder().decode(NoticesWire.Many.self, from: data) else { throw .server }
        let notices = answer.notices.map(NoticesWire.value)
        // Only entries asked for, each once (the contract): an answer naming another, or one
        // twice, is not used, so it never takes an asked entry for gone.
        let ids = notices.map(\.id)
        guard Set(ids).count == ids.count, Set(ids).isSubset(of: keys.map(\.id)), notices.allSatisfy(Self.wellFormed) else { throw .server }
        return notices
    }

    /// `POST /v1/account/notices/{id}/appeal`: one appeal per decision, named by its phase and
    /// revision so a draft written against a hold is never spent on the removal after it.
    public func appeal(_ id: String, text: String, phase: String, rev: Int) async throws(NoticesError) -> ModerationNotice {
        let body: [String: Any] = ["text": text, "phase": phase, "rev": rev]
        let data = try await send(request("POST", address("v1", "account", "notices", id, "appeal"), body: body), notFound: .notFound, entry: id)
        guard let answer = try? JSONDecoder().decode(NoticesWire.One.self, from: data) else { throw .server }
        return try Self.checked(NoticesWire.value(answer.notice), entry: id)
    }

    /// Every answer about one entry names that entry (the contract): another's is not used, and
    /// the caller shows "Couldn't send. Try again." with the words kept.
    private static func checked(_ notice: ModerationNotice, entry id: String) throws(NoticesError) -> ModerationNotice {
        guard notice.id == id, wellFormed(notice) else { throw .server }
        return notice
    }

    /// An entry a later call can name: an id of 1 to 64 characters and a revision of at least 1
    /// (the server's start). The id's UUID syntax is not checked (review 120-2, declined by the
    /// lead 2026-12-11): the server is the only source of ids and always sends UUIDs, and the
    /// bound already keeps a broken one from growing a request.
    static func wellFormed(_ notice: ModerationNotice) -> Bool {
        (1...FixedChoices.noticesIDMaxLength).contains(notice.id.count) && notice.rev >= 1
    }

    // MARK: Pieces

    private func url(_ path: String) -> URL { transport.apiBaseURL.appendingPathComponent(path) }

    /// Each part its own path component, percent-encoded: an id never changes the route.
    private func address(_ parts: String...) -> URL {
        parts.reduce(transport.apiBaseURL) { $0.appending(component: $1) }
    }

    private func request(_ method: String, _ url: URL, body: [String: Any]?) throws(NoticesError) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(transport.clientHeader, forHTTPHeaderField: "Plain-Client")
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = 20
        if let body {
            guard let data = try? JSONSerialization.data(withJSONObject: body) else { throw .server }
            request.httpBody = data
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    /// `entry`: the entry a one-entry route asks about; a conflict's entry must be it.
    private func send(_ request: URLRequest, notFound: NoticesError, entry: String? = nil) async throws(NoticesError) -> Data {
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.accountData(for: request)
        } catch let error as MessagesError {
            switch error {
            case .notSignedIn: throw .notSignedIn
            case .offline: throw .offline
            default: throw .server
            }
        } catch let error as URLError {
            throw Self.isOffline(error) ? .offline : .server
        } catch {
            throw .server
        }
        if (200..<300).contains(response.statusCode) { return data }
        throw Self.error(status: response.statusCode, data: data, response: response, notFound: notFound, entry: entry, now: now())
    }

    static func error(
        status: Int, data: Data, response: HTTPURLResponse, notFound: NoticesError, entry: String? = nil, now: Date
    ) -> NoticesError {
        let body = try? JSONDecoder().decode(NoticesWire.ErrorBody.self, from: data)
        switch status {
        case 404:
            return notFound
        case 401:
            return .notSignedIn
        case 409:
            // The conflict names the entry asked about (the contract); anything else is not used.
            guard let body, let notice = body.notice.map(NoticesWire.value), entry.map({ $0 == notice.id }) ?? true,
                  wellFormed(notice) else { return .server }
            switch body.error {
            case "changed": return .changed(notice)
            case "moved": return .moved(notice)
            // An appeal is in: the entry carries it.
            case "appeal_exists": return notice.appeal == nil ? .server : .appealExists(notice)
            case "appeal_closed": return .appealClosed(notice)
            default: return .server
            }
        case 429:
            let header = response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
            var seconds = body?.retry_after_s ?? header ?? 60
            if !seconds.isFinite { seconds = 60 }
            seconds = min(max(1, seconds), FixedChoices.noticesLimitWaitMax)
            return .limited(until: now.addingTimeInterval(seconds))
        default:
            return .server
        }
    }

    private static func isOffline(_ error: URLError) -> Bool {
        switch error.code {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff, .cannotFindHost,
             .cannotConnectToHost, .dnsLookupFailed:
            true
        default:
            false
        }
    }
}
