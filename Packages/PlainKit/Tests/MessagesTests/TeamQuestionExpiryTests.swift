import Foundation
@testable import Messages
import MessagesCore
import Testing

/// A question for Plain Team's cloud never goes after its expiry (lead, 2026-12-16: an answer an
/// hour after is of no use): the outbox drops it unsealed.
struct TeamQuestionExpiryTests {
    private func question(expires: Int) -> Data {
        TeamBodies.question(id: "q1", text: "hi", build: 1, lang: "en", provider: "fixture", epoch: 1, expires: expires, max: 500)
    }

    @Test func aQuestionPastItsExpiryIsDropped() {
        #expect(MessagesEngine.isExpiredTeamQuestion(question(expires: 1000), nowSeconds: 1000))
        #expect(MessagesEngine.isExpiredTeamQuestion(question(expires: 1000), nowSeconds: 5000))
    }

    @Test func aQuestionInTimeAndOtherBodiesGo() {
        #expect(!MessagesEngine.isExpiredTeamQuestion(question(expires: 1000), nowSeconds: 999))
        let report = Data(#"{"t":"team_report","v":1}"#.utf8)
        #expect(!MessagesEngine.isExpiredTeamQuestion(report, nowSeconds: 9_999_999_999))
    }
}
