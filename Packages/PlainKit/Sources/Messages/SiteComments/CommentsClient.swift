import BrowserCore
import Foundation
import MessagesCore

/// Site Comments' calls (docs/research/site-comments.md, sections 5 and 11).
///
/// **Reads carry no account, even when signed in.** They go over this client's own ephemeral
/// `URLSession`, which has no cookies, no credentials and no cache, so a read never shares a
/// connection with Messages' signed-in stream and never has an `Authorization` header. The host
/// goes in the request's body, never in its path or query, so no edge log holds it.
///
/// Posting, replying, liking, deleting and reporting are signed in: they go through
/// `SiteCommentsSession.authorizedData`.
///
/// Created on the first tap on Site Comments; nothing here runs at launch or on a page load.
public actor CommentsClient {
    private let session: any SiteCommentsSession & Sendable
    private let reads: URLSession

    /// - Parameter readProtocols: tests answer the reads with a `URLProtocol`.
    public init(session: any SiteCommentsSession & Sendable, readProtocols: [AnyClass]? = nil) {
        self.session = session
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = FixedChoices.commentsReadTimeout
        configuration.waitsForConnectivity = false
        if let readProtocols { configuration.protocolClasses = readProtocols }
        reads = URLSession(configuration: configuration)
    }

    /// A comment's id, chosen here: a UUIDv7. It is also the retry key.
    public nonisolated static func makeID(now: Date = Date()) -> UUID {
        let id = Identifiers.makeClientID(nowMs: UInt64(max(0, now.timeIntervalSince1970 * 1000)))
        return UUID(uuidString: id.uuidString) ?? UUID()
    }

    // MARK: Reads (no account)

    /// A page of a host's top-level comments, newest first. An off thread answers its mode alone.
    public func read(host: String, cursor: String?) async throws(CommentsError) -> CommentsReadAnswer {
        var body: [String: Any] = ["host": host, Self.siteTools: true]
        if let cursor { body["cursor"] = cursor }
        let answer: CommentsWire.Read = try await read("/v1/comments/read", body)
        guard let mode = CommentsMode(rawValue: answer.mode) else { throw .server }
        return CommentsReadAnswer(
            mode: mode, comments: (answer.comments ?? []).compactMap(\.value), next: answer.next,
            index: CommentsWire.index(answer.index), mentionsOn: answer.mentions == true,
            hasSiteTools: answer.site_tools == true, isClaimed: answer.claimed == true,
            hiddenCount: max(0, answer.hidden_count ?? 0), pinned: answer.pinned?.value?.value
        )
    }

    /// This build shows what a site's owner did (site claims): the thread comes without the
    /// comments the owner hid, and says how many there are. Without it the server answers the
    /// whole thread, as for a build that has no hidden list to show.
    private static let siteTools = "site_tools"

    /// A page of what a site's owner hid, newest first. Everyone may read it, with no account.
    public func hidden(host: String, cursor: String?) async throws(CommentsError) -> (entries: [CommentHiddenEntry], next: String?) {
        var body: [String: Any] = ["host": host]
        if let cursor { body["cursor"] = cursor }
        let answer: CommentsWire.Hidden = try await read("/v1/comments/hidden", body)
        let entries = answer.entries.compactMap(\.value).compactMap { entry in
            entry.comment.value.map { CommentHiddenEntry(comment: $0, parent: entry.parent?.value) }
        }
        return (entries, answer.next)
    }

    /// A page of a sub-thread's replies, oldest first.
    public func replies(host: String, parent: UUID, cursor: String?) async throws(CommentsError) -> (replies: [Comment], next: String?) {
        var body: [String: Any] = ["host": host, "parent_id": parent.uuidString.lowercased(), Self.siteTools: true]
        if let cursor { body["cursor"] = cursor }
        let answer: CommentsWire.Replies = try await read("/v1/comments/replies", body)
        return (answer.replies.compactMap(\.value), answer.next)
    }

    /// The live top-level comments among exactly `FixedChoices.commentFriendsLookup` ids (the
    /// friends lookup, section 5).
    public func get(host: String, ids: [UUID]) async throws(CommentsError) -> [Comment] {
        let answer: CommentsWire.Get = try await read("/v1/comments/get", [
            "host": host, "ids": ids.map { $0.uuidString.lowercased() }, Self.siteTools: true,
        ])
        return answer.comments.compactMap(\.value)
    }

    /// One comment by its id (a card in Messages), with its parent for a reply; nil when it is gone.
    public func one(host: String, id: UUID) async throws(CommentsError) -> (comment: Comment, parent: Comment?)? {
        try await oneAnswer(host: host, id: id).map { ($0.comment, $0.parent) }
    }

    /// `one`, with the thread's mentions mark (comment mentions, design §1.1).
    public func oneAnswer(host: String, id: UUID) async throws(CommentsError) -> CommentsOneAnswer? {
        do {
            let answer: CommentsWire.One = try await read("/v1/comments/one", [
                "host": host, "id": id.uuidString.lowercased(), Self.siteTools: true,
            ])
            guard let comment = answer.comment.value else { return nil }
            return CommentsOneAnswer(comment: comment, parent: answer.parent?.value, mentionsOn: answer.mentions == true)
        } catch .notFound {
            return nil
        } catch {
            throw error
        }
    }

    // MARK: Writes (signed in)

    /// Posts a comment or a reply. `id` is the retry key: the same id and words sent again answer
    /// the stored comment, so a post whose answer was lost is never stored twice.
    /// - Parameter mentions: the friends the words mention (comment mentions, design §1.1): each
    ///   one's range of `@handle` in `text` as sent, in UTF-16 units. None sends no member.
    public func post(
        id: UUID, host: String, parent: UUID?, replyTo: String?, body text: String, mentions: [CommentMentionOut] = []
    ) async throws(CommentsError) -> Comment {
        var body: [String: Any] = ["id": id.uuidString.lowercased(), "host": host, "body": text]
        if let parent { body["parent_id"] = parent.uuidString.lowercased() }
        if let replyTo { body["reply_to"] = replyTo }
        if !mentions.isEmpty { body["mentions"] = CommentsWire.json(mentions) }
        let data = try await write("POST", "/v1/comments", body, idempotency: id)
        guard let comment = (try? JSONDecoder().decode(CommentsWire.WireComment.self, from: data))?.value else { throw .server }
        return comment
    }

    public func delete(_ id: UUID) async throws(CommentsError) {
        _ = try await write("DELETE", "/v1/comments/\(id.uuidString.lowercased())", nil)
    }

    /// Remove My Name (design §1.4): this account's mention leaves the comment, for good. The
    /// server answers 204 also when there was none, so a repeat is harmless.
    public func removeMention(_ id: UUID) async throws(CommentsError) {
        _ = try await write("DELETE", "/v1/comments/\(id.uuidString.lowercased())/mention", nil)
    }

    /// Whether this account's own comment still stands with its words (design §2.2 step 5): false
    /// for a deleted one, for a Delete of a held one, and for anyone else's.
    public func mine(_ id: UUID) async throws(CommentsError) -> Bool {
        let data = try await send(try request("GET", "/v1/comments/\(id.uuidString.lowercased())/mine", nil))
        guard let answer = try? JSONDecoder().decode(CommentsWire.Mine.self, from: data) else { throw .server }
        return answer.present
    }

    /// Likes or unlikes, and answers the server's truth.
    public func setLiked(_ liked: Bool, comment id: UUID) async throws(CommentsError) -> (isLiked: Bool, count: Int) {
        let data = try await write(liked ? "PUT" : "DELETE", "/v1/comments/\(id.uuidString.lowercased())/like", nil)
        guard let answer = try? JSONDecoder().decode(CommentsWire.Like.self, from: data) else { throw .server }
        return (answer.liked, max(0, answer.like_count))
    }

    /// Hide or Pin (or its undoing) by the site's owner; answers how many comments are hidden now.
    /// The server refuses anyone else.
    public func setOwnerAct(_ act: CommentOwnerAct, _ on: Bool, comment id: UUID) async throws(CommentsError) -> Int {
        let data = try await write(on ? "PUT" : "DELETE", "/v1/comments/\(id.uuidString.lowercased())/\(act.rawValue)", nil)
        guard let answer = try? JSONDecoder().decode(CommentsWire.OwnerActed.self, from: data) else { throw .server }
        return max(0, answer.hidden_count)
    }

    /// A page of the comments this account likes, newest like first (api §16a, `GET
    /// /v1/comments/liked`): signed in, and it names no host, so the reads stay without an account.
    public func liked(cursor: String?) async throws(CommentsError) -> (ids: [UUID], next: String?) {
        var request = try request("GET", "/v1/comments/liked", nil)
        if let cursor, var parts = request.url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) }) {
            parts.queryItems = [URLQueryItem(name: "cursor", value: cursor)]
            request.url = parts.url
        }
        let data = try await send(request)
        guard let answer = try? JSONDecoder().decode(CommentsWire.Liked.self, from: data) else { throw .server }
        return (answer.liked.compactMap(UUID.init(uuidString:)), answer.next)
    }

    /// One report per reporter per comment: a repeat answers the first and changes nothing.
    public func report(_ id: UUID, reportID: UUID, category: Int, note: String) async throws(CommentsError) {
        var body: [String: Any] = ["report_id": reportID.uuidString.lowercased(), "category": category]
        if !note.isEmpty { body["note"] = note }
        _ = try await write("POST", "/v1/comments/\(id.uuidString.lowercased())/report", body)
    }

    // MARK: Pieces

    private func request(_ method: String, _ path: String, _ body: [String: Any]?) throws(CommentsError) -> URLRequest {
        var request = URLRequest(url: session.apiBaseURL.appendingPathComponent(path))
        request.httpMethod = method
        request.setValue(session.clientHeader, forHTTPHeaderField: "Plain-Client")
        request.httpShouldHandleCookies = false
        if let body {
            guard let data = try? JSONSerialization.data(withJSONObject: body) else { throw .server }
            request.httpBody = data
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func read<Answer: Decodable>(_ path: String, _ body: [String: Any]) async throws(CommentsError) -> Answer {
        let request = try request("POST", path, body)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await reads.data(for: request)
        } catch {
            throw Self.transport(error)
        }
        guard let http = response as? HTTPURLResponse else { throw .server }
        guard (200..<300).contains(http.statusCode) else { throw CommentsWire.error(status: http.statusCode, body: data) }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else { throw .server }
        return answer
    }

    private func write(_ method: String, _ path: String, _ body: [String: Any]?, idempotency: UUID? = nil) async throws(CommentsError) -> Data {
        var request = try request(method, path, body)
        if let idempotency { request.setValue(idempotency.uuidString.lowercased(), forHTTPHeaderField: "Idempotency-Key") }
        return try await send(request)
    }

    /// A signed-in call.
    private func send(_ request: URLRequest) async throws(CommentsError) -> Data {
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await session.authorizedData(for: request)
        } catch let error as MessagesError {
            switch error {
            case .notSignedIn: throw .notSignedIn
            case .banned: throw .banned
            case .offline: throw .offline
            case .rateLimited(let wait): throw .limited(seconds: max(1, Int(wait.rounded(.up))))
            default: throw .server
            }
        } catch {
            throw Self.transport(error)
        }
        guard (200..<300).contains(response.statusCode) else { throw CommentsWire.error(status: response.statusCode, body: data) }
        return data
    }

    /// No route to the server is "offline"; anything else (a timeout, TLS) is the server's side.
    private static func transport(_ error: any Error) -> CommentsError {
        guard let error = error as? URLError else { return .server }
        switch error.code {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff, .cannotFindHost,
             .cannotConnectToHost, .dnsLookupFailed:
            return .offline
        default:
            return .server
        }
    }
}
