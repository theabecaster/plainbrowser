import BrowserCore
import Foundation
@testable import MessagesCore
import Testing

/// What the server offers Plain Team's chat (design §8.6): cloud answers only with a provider and
/// a processor's name.
struct TeamAssistOfferTests {
    /// Fail closed: the switch on with no processor name (or an odd one) is no offer at all, so
    /// the chat shows no consent card and answers from the phone (owner, 2026-12-10).
    @Test func anOfferNeedsAProcessorName() {
        let offer = TeamAssistOffer(assist: "on", provider: "openai", processor: "  Example Co.  ")
        #expect(offer?.provider == "openai" && offer?.processor == "Example Co.")
        #expect(TeamAssistOffer(assist: "on", provider: "openai", processor: nil) == nil)
        #expect(TeamAssistOffer(assist: "on", provider: "openai", processor: " ") == nil)
        #expect(TeamAssistOffer(assist: "on", provider: "openai", processor: "Two\nlines") == nil)
        #expect(TeamAssistOffer(assist: "on", provider: "openai",
                                processor: String(repeating: "x", count: FixedChoices.teamProcessorNameMaxScalars + 1)) == nil)
        #expect(TeamAssistOffer(assist: "on", provider: "openai", processor: String(repeating: "x", count: FixedChoices.teamProcessorNameMaxScalars)) != nil)
        #expect(TeamAssistOffer(assist: "articles", provider: "openai", processor: "Example Co.") == nil)
        #expect(TeamAssistOffer(assist: nil, provider: "openai", processor: "Example Co.") == nil)
        #expect(TeamAssistOffer(assist: "on", provider: "", processor: "Example Co.") == nil)
    }
}
