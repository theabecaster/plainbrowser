import BrowserCore
import Foundation
@testable import MessagesCore
import Testing

/// What the server offers Plain Team's chat (design §8.6, §10.7): cloud answers only with a
/// provider and a processor's name, and the App Store storefront on every question and consent.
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

    @Test func aStorefrontCodeIsThreeLetters() {
        #expect(TeamAssistOffer.storefrontCode("usa") == "USA")
        #expect(TeamAssistOffer.storefrontCode("FRA") == "FRA")
        for bad in [nil, "", "US", "USAX", "U1A", "ÜSA", "U A"] as [String?] {
            #expect(TeamAssistOffer.storefrontCode(bad) == nil, "\(String(describing: bad))")
        }
    }

    /// The storefront goes with each question and consent (the EU gate); unknown, it is left out,
    /// which Plain Team reads as a storefront with no cloud answers.
    @Test func questionsAndConsentsCarryTheStorefront() throws {
        func object(_ data: Data) throws -> [String: Any] { try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any]) }
        let q = try object(TeamBodies.question(id: "q", text: "x", build: 1, lang: "en", provider: "openai", epoch: 1, expires: 1, max: 500,
                                               storefront: "usa"))
        #expect(q["storefront"] as? String == "USA")
        let none = try object(TeamBodies.question(id: "q", text: "x", build: 1, lang: "en", provider: "openai", epoch: 1, expires: 1, max: 500))
        #expect(none["storefront"] == nil)
        let odd = try object(TeamBodies.question(id: "q", text: "x", build: 1, lang: "en", provider: "openai", epoch: 1, expires: 1, max: 500,
                                                 storefront: "US"))
        #expect(odd["storefront"] == nil)
        let c = try object(TeamBodies.consent(provider: "openai", cardVersion: 1, state: .yes, epoch: 2, storefront: "FRA"))
        #expect(c["storefront"] as? String == "FRA" && c["state"] as? String == "yes")
        #expect(try object(TeamBodies.consent(provider: "openai", cardVersion: 1, state: .off, epoch: 3))["storefront"] == nil)
    }
}
