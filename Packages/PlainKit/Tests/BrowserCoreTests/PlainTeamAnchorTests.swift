import Foundation
import Testing
@testable import BrowserCore

/// An empty or mistyped value would make no account Plain Team, or the wrong one fail closed.
struct PlainTeamAnchorTests {
    @Test func productionsAnchorIsSetAndWellFormed() throws {
        let anchor = try #require(FixedChoices.plainTeam(for: .prod), "production's account id and public key are set")
        #expect(FixedChoices.isWellFormed(anchor), "a lowercase UUID and a 43-character base64url Ed25519 key: \(anchor)")
    }

    @Test func theWellFormedCheck() {
        let good = FixedChoices.PlainTeamAnchor(accountID: "04690d1f-e400-47e4-a59d-0fbe29efcd14", accountKey: "yo9W4n0q0z4kdBOlSx0eZwzQRgOltCnEpRzoqhEJPLU")
        #expect(FixedChoices.isWellFormed(good))
        #expect(!FixedChoices.isWellFormed(.init(accountID: "04690D1F-E400-47E4-A59D-0FBE29EFCD14", accountKey: good.accountKey)), "upper case id")
        #expect(!FixedChoices.isWellFormed(.init(accountID: "not-a-uuid", accountKey: good.accountKey)), "not a UUID")
        #expect(!FixedChoices.isWellFormed(.init(accountID: good.accountID, accountKey: "")), "no key")
        #expect(!FixedChoices.isWellFormed(.init(accountID: good.accountID, accountKey: good.accountKey + "=")), "padded")
        #expect(!FixedChoices.isWellFormed(.init(accountID: good.accountID, accountKey: String(good.accountKey.dropLast()))), "short")
        #expect(!FixedChoices.isWellFormed(.init(accountID: good.accountID, accountKey: "yo9W4n0q0z4kdBOlSx0eZwzQRgOltCnEpRzoqhEJPL+")), "not base64url")
    }
}
