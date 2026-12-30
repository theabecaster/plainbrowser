@testable import Messages
import Foundation
import Testing

struct EmailErrorTests {
    private func http(_ status: Int, _ code: String, retryAfter: TimeInterval? = nil) -> MessagesError {
        APIError.http(status: status, code: code, body: Data(), retryAfter: retryAfter).public_
    }

    /// The mailer answered 422, so the server says 502 `email_send_failed`.
    @Test func aMailerRefusalIsNotOffline() {
        #expect(http(502, "email_send_failed") == .server(code: "email_send_failed"))
        #expect(http(503, "email_unavailable") == .server(code: "email_unavailable"))
        #expect(http(502, "bad_gateway") == .offline)
    }

    /// 5 an hour and 10 a day per source: 429 `rate_limited`, with the wait.
    @Test func aLimitCarriesItsWait() {
        #expect(http(429, "rate_limited", retryAfter: 1800) == .rateLimited(retryAfter: 1800))
    }
}
