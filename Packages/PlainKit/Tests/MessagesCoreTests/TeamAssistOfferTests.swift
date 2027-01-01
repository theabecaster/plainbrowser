import Foundation
@testable import MessagesCore
import Testing

/// What the server offers Plain Team's chat: cloud answers, and never a company's name.
struct TeamAssistOfferTests {
    @Test func anOfferNeedsAProvider() {
        #expect(TeamAssistOffer(assist: "on", provider: "openai")?.provider == "openai")
        #expect(TeamAssistOffer(assist: "articles", provider: "openai") == nil)
        #expect(TeamAssistOffer(assist: nil, provider: "openai") == nil)
        #expect(TeamAssistOffer(assist: "on", provider: "") == nil)
        #expect(TeamAssistOffer(assist: "on", provider: nil) == nil)
    }
}
