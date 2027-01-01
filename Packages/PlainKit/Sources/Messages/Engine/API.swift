import BrowserCore
import Foundation
import MessagesCore

/// A non-2xx answer (docs/messages-api.md §3 "Errors", docs/messages-auth.md §10), or no answer.
enum APIError: Error, Sendable {
    /// No answer: no network, a timeout, a dropped connection. Nothing is known about the effect.
    case transport
    /// Signed out, or Keychain `.session` was unreadable. Never a server refusal: session-end and
    /// revocation logic never treat it as `session_invalid`.
    case noLocalToken
    case http(status: Int, code: String, body: Data, retryAfter: TimeInterval?)
    /// The server answered, and this device's store did not take what it said (a full disk). To a
    /// caller it is a fetch that failed: nothing is final.
    case notStored

    var code: String? { if case .http(_, let code, _, _) = self { code } else { nil } }
    var status: Int? { if case .http(let status, _, _, _) = self { status } else { nil } }

    var wire: Wire.ErrorBody? {
        guard case .http(_, _, let body, _) = self else { return nil }
        return try? Wire.decode(Wire.ErrorBody.self, from: body)
    }

    /// A 5xx or no answer: retry the identical request (api §14 "Reseal rule").
    var isUnknownOutcome: Bool {
        switch self {
        case .transport: true
        case .noLocalToken: false
        case .notStored: true
        case .http(let status, _, _, _): status >= 500
        }
    }

    /// The time the server named before which it wants no such request (a 429 or a 5xx).
    var askedWait: AskedWait? {
        guard case .http(let status, _, _, let asked?) = self, status == 429 || status >= 500, asked > 0 else { return nil }
        return AskedWait(asked, isLimited: status >= 500)
    }

    /// Says nothing about the thing asked for: whatever needs it waits and asks again.
    var mustWait: Bool { isUnknownOutcome || status == 401 || status == 429 }

    /// The server's own refusal of what was asked for: asking again meets it again. A bare status
    /// (something in front of the server answered) carries no such code, and may pass.
    var isFinalRefusal: Bool {
        switch (status, code) {
        case (400, "malformed"), (403, "forbidden"), (404, "not_found"): true
        default: false
        }
    }

    var public_: MessagesError {
        switch self {
        case .transport: return .offline
        case .noLocalToken: return .notSignedIn
        case .notStored: return .server(code: "internal")
        case .http(let status, let code, _, let retryAfter):
            switch code {
            case "session_invalid": return .notSignedIn
            case "no_account": return .noAccount
            case "not_found": return .notFound
            case "forbidden", "not_allowed", "not_member": return .notAllowed
            case "rate_limited", "quota": return .rateLimited(retryAfter: retryAfter ?? 60)
            case "upgrade_required": return .updateRequired
            case "account_banned": return .banned
            case "invite_required": return .inviteRequired
            case "invite_invalid": return .inviteInvalid
            case "reauth_required": return .reauthRequired
            // A 502/503 the person can act on: the mailer refused or is off. Not "offline".
            case "email_send_failed", "email_unavailable": return .server(code: code)
            default: return status >= 500 ? .offline : .server(code: code)
            }
        }
    }
}

/// The typed client of the wire contract. Every method is one request; it holds no state but the
/// token it is given.
struct MessagesAPI: Sendable {
    let baseURL: URL
    let clientHeader: String
    let transport: any MessagesTransport
    var serverTime: ServerTime = .shared
    /// Shorter than the transport's own, where someone watches the request (the Share extension's
    /// send).
    var timeout: TimeInterval? = nil
    private(set) var waitsForItsBody = false
    private(set) var isOfParts = false
    /// The one fence for authenticated requests: true fails them locally with
    /// `APIError.noLocalToken`, without touching the network.
    var refusesToken: (@Sendable () async -> Bool)? = nil
    /// Runs at each answer of Plain's server, with its request. A 5xx can come from what stands in
    /// front of it, and a redirect's end from anywhere.
    var onAnswer: (@Sendable (URLRequest) -> Void)? = nil
    /// Told the bytes of each POST, how long it took, and how long of that it waited for its answer once
    /// connected, or nil when it was cut off; not of a history upload.
    var onPost: (@Sendable (Int, Duration, Duration?) -> Void)? = nil

    private struct ErrorHead: Decodable {
        let error: String
        let retry_after_s: Double?
    }

    struct Empty: Codable, Sendable {}

    /// For what a person waits for: a larger body gets the time a slow link needs for it. Anything else
    /// (history, prekeys) keeps the usual limit, since it holds up the texts on the same connection.
    var waitingForTheBody: MessagesAPI {
        var api = self
        api.waitsForItsBody = true
        return api
    }

    /// For the requests of an upload in parts (`MessagesTransport.partData`).
    var ofParts: MessagesAPI {
        var api = self
        api.isOfParts = true
        return api
    }

    func request(_ method: String, _ path: String, token: String?, body: Data? = nil, idempotencyKey: String? = nil) async throws(APIError) -> URLRequest {
        var request = URLRequest(url: URL(string: baseURL.absoluteString + path)!)
        request.httpMethod = method
        if let timeout { request.timeoutInterval = timeout }
        request.setValue(clientHeader, forHTTPHeaderField: "Plain-Client")
        if let token {
            if let refusesToken {
                let refused = await refusesToken()
                if refused { throw .noLocalToken }
            }
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        }
        if let idempotencyKey { request.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key") }
        if let body {
            request.httpBody = body
            if waitsForItsBody, timeout == nil { request.timeoutInterval = FixedChoices.messagesRequestTimeout(bytes: body.count) }
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    static func error(status: Int, data: Data, response: HTTPURLResponse) -> APIError {
        let head = try? JSONDecoder().decode(ErrorHead.self, from: data)
        let retry = head?.retry_after_s ?? response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
        return .http(status: status, code: head?.error ?? "http_\(status)", body: data, retryAfter: retry.flatMap(Self.retryAfter))
    }

    /// Finite and within `messagesRetryAfterRange`, else nil: callers turn it into whole
    /// milliseconds, which a negative or huge value would trap.
    static func retryAfter(_ seconds: Double) -> TimeInterval? {
        guard seconds.isFinite else { return nil }
        let range = FixedChoices.messagesRetryAfterRange
        return min(max(seconds, range.lowerBound), range.upperBound)
    }

    /// Sends and returns the 2xx body, or throws `APIError`. `onCutOff` runs first when the link cut
    /// the answer off (`PageSize.isCutOff`).
    @discardableResult
    func send(_ request: URLRequest, onCutOff: () -> Void = {}) async throws(APIError) -> (Data, Int) {
        let (data, status, _) = try await sendTimed(request) { _ in onCutOff() }
        return (data, status)
    }

    private func sendTimed(
        _ request: URLRequest, forLargeRow: Bool = false, onCutOff: (any Error) -> Void
    ) async throws(APIError) -> (Data, Int, AnswerTime) {
        let data: Data, response: HTTPURLResponse, time: AnswerTime
        let onPost = request.httpMethod == "POST" && request.url?.path() != "/v1/history/records" ? onPost : nil
        let started = ContinuousClock.now
        do {
            if isOfParts {
                (data, response) = try await transport.partData(for: request)
                time = AnswerTime(wait: ContinuousClock.now - started, transfer: .zero)
            } else {
                (data, response, time) = try await transport.timedData(for: request, forLargeRow: forLargeRow)
            }
        } catch {
            if PageSize.isCutOff(error) {
                onCutOff(error)
                onPost?(request.httpBody?.count ?? 0, ContinuousClock.now - started, nil)
            }
            throw .transport
        }
        onPost?(request.httpBody?.count ?? 0, ContinuousClock.now - started, time.wait)
        if serverTime !== ServerTime.shared {
            serverTime.observe(response)
        }
        if response.statusCode < 500, response.url?.host() == baseURL.host() { onAnswer?(request) }
        guard (200..<300).contains(response.statusCode) else {
            throw Self.error(status: response.statusCode, data: data, response: response)
        }
        return (data, response.statusCode, time)
    }

    func call<Response: Decodable>(
        _ method: String, _ path: String, token: String?, body: (any Encodable)? = nil, idempotencyKey: String? = nil,
        as type: Response.Type = Response.self, onCutOff: @Sendable () -> Void = {}
    ) async throws(APIError) -> Response {
        let encoded: Data?
        if let body {
            guard let data = try? Wire.encode(body) else { throw .http(status: 0, code: "encode", body: Data(), retryAfter: nil) }
            encoded = data
        } else {
            encoded = nil
        }
        let built = try await request(method, path, token: token, body: encoded, idempotencyKey: idempotencyKey)
        let (data, _) = try await send(built, onCutOff: onCutOff)
        if Response.self == Empty.self { return Empty() as! Response }
        do { return try Wire.decode(Response.self, from: data) } catch {
            throw .http(status: 0, code: "decode", body: data, retryAfter: nil)
        }
    }

    /// The next page of a list read in order, with as many rows as `size` says; `size` learns from
    /// how it went. `path` ends in `limit=`. `ask`: how many bytes the page may have; `pace` learns the
    /// link's speed.
    func page<Response: PagedAnswer>(
        _ path: String, size: PageSize, ask: PagePace.Ask? = nil, pace: PagePace? = nil, token: String?
    ) async throws(APIError) -> Response {
        let rows = size.rows
        let built = try await request("GET", path + String(rows) + (ask?.bytes.map { "&bytes=\($0)" } ?? ""), token: token)
        let started = ContinuousClock.now
        let (data, _, time) = try await sendTimed(built, forLargeRow: size.needsTime) { error in
            guard PageSize.isOfThePage(error) else { return size.hasNotConnected() }
            size.wasCutOff(asked: rows, bytes: ask?.bytes)
            if let ask { pace?.wasCutOff(ask) }
        }
        let took = ContinuousClock.now - started
        let page: Response
        do { page = try Wire.decode(Response.self, from: data) } catch {
            throw .http(status: 0, code: "decode", body: data, retryAfter: nil)
        }
        size.arrived(rows: page.rowCount, after: took)
        if let ask { pace?.arrived(data.count, rows: page.rowCount, to: ask, in: time) }
        return page
    }

    /// For an endpoint whose answer may have no body (a 204, or an old server): nil then.
    func callOptional<Response: Decodable>(
        _ method: String, _ path: String, token: String?, body: any Encodable, as type: Response.Type = Response.self
    ) async throws(APIError) -> Response? {
        guard let encoded = try? Wire.encode(body) else { throw .http(status: 0, code: "encode", body: Data(), retryAfter: nil) }
        let built = try await request(method, path, token: token, body: encoded)
        let (data, _) = try await send(built)
        return data.isEmpty ? nil : try? Wire.decode(Response.self, from: data)
    }

    func run(_ method: String, _ path: String, token: String?, body: (any Encodable)? = nil, idempotencyKey: String? = nil) async throws(APIError) {
        _ = try await call(method, path, token: token, body: body, idempotencyKey: idempotencyKey, as: Empty.self)
    }
}

// MARK: Auth bodies (docs/messages-auth.md §9)

enum AuthWire {
    struct Account: Codable, Sendable {
        let id: ID16
        let handle: String?
        let member_number: Int
        let created_at: UInt64
        let state: String
    }

    struct SignedIn: Codable, Sendable {
        let session_token: String
        let session_expires_at: UInt64
        let created: Bool
        let account: Account
    }

    struct AccountResponse: Codable, Sendable { let account: Account }
    struct Nonce: Codable, Sendable { let nonce: String }
    struct Purpose: Codable, Sendable { let purpose: String }

    struct Apple: Codable, Sendable {
        let purpose: String
        let nonce: String
        let identity_token: String
        let authorization_code: String
        let allow_create: Bool
    }

    struct Signup: Codable, Sendable {
        let signup_ticket: String
        let invite_code: String
    }

    struct Ticket: Codable, Sendable { let signup_ticket: String? }
    struct Dev: Codable, Sendable {
        let secret: String
        let name: String
    }

    struct EmailStart: Codable, Sendable {
        let email: String?
        let purpose: String?
    }

    struct EmailFinish: Codable, Sendable {
        let email: String?
        let code: String
        let purpose: String?
        /// False: "Sign in again" finds the account or nothing (auth §4A).
        var allow_create: Bool? = nil
    }

    struct DevEmailCode: Codable, Sendable {
        let secret: String
        let email: String
    }

    struct Code: Codable, Sendable { let code: String }

    struct Handle: Codable, Sendable { let handle: String }
    struct HandleCheck: Codable, Sendable {
        let status: String
        let reason: String?
    }

    struct PasskeyBegin: Codable, Sendable {
        let challenge_id: String
        let challenge: Wire.B64
        let rp_id: String
        let allow_credentials: [Wire.B64]?
        let user_id: Wire.B64?
        let user_name: String?
        let exclude_credentials: [Wire.B64]?
    }

    struct PasskeyRegisterBeginRequest: Codable, Sendable {
        let purpose: String
        let invite_code: String?
    }

    struct PasskeySignInFinish: Codable, Sendable {
        let challenge_id: String
        let credential_id: Wire.B64
        let client_data_json: Wire.B64
        let authenticator_data: Wire.B64
        let signature: Wire.B64
        let user_handle: Wire.B64?
    }

    struct PasskeyRegisterFinish: Codable, Sendable {
        let challenge_id: String
        let credential_id: Wire.B64
        let client_data_json: Wire.B64
        let attestation_object: Wire.B64
    }

    struct Status: Codable, Sendable {
        let state: String?
        let rule: Int?
        /// `on` or `articles`; missing means `articles`.
        var team_assist: String?
        /// The consent is tied to this id; the app never shows it.
        var team_ai_provider: String?
        /// The company that processes Plain Team's questions, for the consent card's "Processed by
        /// <company>." line. Missing means no cloud answers.
    }

    struct InviteCode: Codable, Sendable { let code: String }
    struct InvitePreview: Codable, Sendable {
        let state: String
        let inviter_handle: String?
    }

    struct Invite: Codable, Sendable {
        let id: String
        let code: String?
        let url: String?
        let expires_at: UInt64
        let state: String?
    }

    struct Invites: Codable, Sendable { let invites: [Invite] }
}
