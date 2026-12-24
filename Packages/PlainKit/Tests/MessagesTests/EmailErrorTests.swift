@testable import Messages
import Foundation
import Testing

/// What the sign-in screen is told when the server refuses an email code (api §email/start).
struct EmailErrorTests {
    private func http(_ status: Int, _ code: String, retryAfter: TimeInterval? = nil) -> MessagesError {
        APIError.http(status: status, code: code, body: Data(), retryAfter: retryAfter).public_
    }

    /// The dev mailer answered 422, so the server said 502 `email_send_failed`: that is not "offline".
    @Test func aMailerRefusalIsNotOffline() {
        #expect(http(502, "email_send_failed") == .server(code: "email_send_failed"))
        #expect(http(503, "email_unavailable") == .server(code: "email_unavailable"))
        #expect(http(502, "bad_gateway") == .offline)
    }

    /// A source's 5 an hour and 10 a day come as 429 `rate_limited` with the wait.
    @Test func aLimitCarriesItsWait() {
        #expect(http(429, "rate_limited", retryAfter: 1800) == .rateLimited(retryAfter: 1800))
    }
}
