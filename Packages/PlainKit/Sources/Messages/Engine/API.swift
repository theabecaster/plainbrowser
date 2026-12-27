import BrowserCore
import Foundation
import MessagesCore

/// A non-2xx answer (docs/messages-api.md §3 "Errors", docs/messages-auth.md §10), or no answer.
enum APIError: Error, Sendable {
    /// No answer: no network, a timeout, a dropped connection. Nothing is known about the effect.
    case transport
    /// No session token in memory (signed out, or Keychain `.session` was unreadable). Never a
    /// server refusal and never treated as `session_invalid` by session-end or revocation logic.
    case noLocalToken
    case http(status: Int, code: String, body: Data, retryAfter: TimeInterval?)
    /// The server answered, and this device's store did not take what it said (a full disk). To a
    /// caller it is a fetch that failed: it waits or tries again, and nothing is final.
    case notStored

    var code: String? { if case .http(_, let code, _, _) = self { code } else { nil } }
    var status: Int? { if case .http(let status, _, _, _) = self { status } else { nil } }

    /// The typed error body, for the codes that carry state (api §14 "Detail members").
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

    /// Says nothing about the thing asked for: whatever needs it waits and asks again.
    var mustWait: Bool { isUnknownOutcome || status == 401 || status == 429 }

    /// What the UI is told.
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
            // A 502/503 the person can act on: the mailer refused or is off. Not "offline" (api §email/start).
            case "email_send_failed", "email_unavailable": return .server(code: code)
            default: return status >= 500 ? .offline : .server(code: code)
            }
        }
    }
}

/// The typed client of the wire contract. It holds no state but the token it is given; every
/// method is one request.
struct MessagesAPI: Sendable {
    let baseURL: URL
    let clientHeader: String
    let transport: any MessagesTransport
    /// Server-time sampler observed on every HTTP response (defaults to `ServerTime.shared`).
    var serverTime: ServerTime = .shared
    /// A shorter wait for an answer than the transport's own, where someone watches the request
    /// (the Share extension's send).
    var timeout: TimeInterval? = nil
    /// Single structural fence for authenticated requests (round 16, item 6): when set and
    /// returning true, attaching a session token fails locally with `APIError.noLocalToken`
    /// without touching the network.
    var refusesToken: (@Sendable () async -> Bool)? = nil

    private struct ErrorHead: Decodable {
        let error: String
        let retry_after_s: Double?
    }

    struct Empty: Codable, Sendable {}

    func request(_ method: String, _ path: String, token: String?, body: Data? = nil, idempotencyKey: String? = nil) async throws(APIError) -> URLRequest {
        // `path` starts with "/v1" and may carry a query.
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
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    static func error(status: Int, data: Data, response: HTTPURLResponse) -> APIError {
        let head = try? JSONDecoder().decode(ErrorHead.self, from: data)
        let retry = head?.retry_after_s ?? response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
        return .http(status: status, code: head?.error ?? "http_\(status)", body: data, retryAfter: retry.flatMap(Self.retryAfter))
    }

    /// A server's wait, as the client uses it: finite and within `messagesRetryAfterRange`
    /// (every caller turns it into whole milliseconds, which a negative or huge value would trap);
    /// anything else is no wait said.
    static func retryAfter(_ seconds: Double) -> TimeInterval? {
        guard seconds.isFinite else { return nil }
        let range = FixedChoices.messagesRetryAfterRange
        return min(max(seconds, range.lowerBound), range.upperBound)
    }

    /// Sends and returns the 2xx body, or throws `APIError`.
    @discardableResult
    func send(_ request: URLRequest) async throws(APIError) -> (Data, Int) {
        let data: Data, response: HTTPURLResponse
        do { (data, response) = try await transport.data(for: request) } catch { throw .transport }
        if serverTime !== ServerTime.shared {
            serverTime.observe(response)
        }
        guard (200..<300).contains(response.statusCode) else {
            throw Self.error(status: response.statusCode, data: data, response: response)
        }
        return (data, response.statusCode)
    }

    func call<Response: Decodable>(
        _ method: String, _ path: String, token: String?, body: (any Encodable)? = nil, idempotencyKey: String? = nil,
        as type: Response.Type = Response.self
    ) async throws(APIError) -> Response {
        let encoded: Data?
        if let body {
            guard let data = try? Wire.encode(body) else { throw .http(status: 0, code: "encode", body: Data(), retryAfter: nil) }
            encoded = data
        } else {
            encoded = nil
        }
        let built = try await request(method, path, token: token, body: encoded, idempotencyKey: idempotencyKey)
        let (data, _) = try await send(built)
        if Response.self == Empty.self { return Empty() as! Response }
        do { return try Wire.decode(Response.self, from: data) } catch {
            throw .http(status: 0, code: "decode", body: data, retryAfter: nil)
        }
    }

    /// As `call`, for an endpoint whose answer may have no body (204, or an older server): nil then.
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

    /// `POST /v1/auth/email/start` and `/finish` (auth §4A). `purpose` nil is a sign-in.
    struct EmailStart: Codable, Sendable {
        let email: String?
        let purpose: String?
    }

    struct EmailFinish: Codable, Sendable {
        let email: String?
        let code: String
        let purpose: String?
        /// False: "Sign in again" finds the account or nothing (auth §4A, review M10).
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
        /// Plain Team's kill switch (design §8.6): `on` or `articles`; missing means `articles`.
        var team_assist: String?
        /// The id of the AI provider Plain Team uses while `team_assist` is `on`. The consent is
        /// tied to it; the app never shows it (owner, 2026-12-10).
        var team_ai_provider: String?
        /// The company that processes Plain Team's questions while `team_assist` is `on`: the
        /// consent card's one "Processed by <company>." line. Missing means no cloud answers.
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
