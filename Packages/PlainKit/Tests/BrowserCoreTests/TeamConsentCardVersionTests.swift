import Foundation
@testable import BrowserCore
import Testing

/// The consent card version on the phone and the bot's minimum come from one shared file,
/// docs/research/team-consent-card.json (lead's ruling on Codex r22): the bot refuses a yes on
/// a card older than the minimum, and its test checks `assist.MinConsentCardV` against the same
/// file.
struct TeamConsentCardVersionTests {
    private static let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    private struct Card: Decodable {
        var current: Int
        var minimum: Int
    }

    @Test func thePhonesCardIsTheSharedFilesAndNotBelowTheBotsMinimum() throws {
        let data = try Data(contentsOf: Self.repo.appending(path: "docs/research/team-consent-card.json"))
        let card = try JSONDecoder().decode(Card.self, from: data)
        #expect(FixedChoices.teamConsentCardVersion == card.current)
        #expect(card.minimum <= card.current)
    }
}
