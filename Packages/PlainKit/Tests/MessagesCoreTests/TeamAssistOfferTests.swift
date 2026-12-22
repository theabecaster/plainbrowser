import Foundation
@testable import MessagesCore
import Testing

/// What the server offers Plain Team's chat (design §8.6): cloud answers with a provider, and no
/// company's name ever (owner, 2026-12-10: "No name, link to privacy").
struct TeamAssistOfferTests {
    @Test func anOfferNeedsAProvider() {
        #expect(TeamAssistOffer(assist: "on", provider: "openai")?.provider == "openai")
        #expect(TeamAssistOffer(assist: "articles", provider: "openai") == nil)
        #expect(TeamAssistOffer(assist: nil, provider: "openai") == nil)
        #expect(TeamAssistOffer(assist: "on", provider: "") == nil)
        #expect(TeamAssistOffer(assist: "on", provider: nil) == nil)
    }
}
