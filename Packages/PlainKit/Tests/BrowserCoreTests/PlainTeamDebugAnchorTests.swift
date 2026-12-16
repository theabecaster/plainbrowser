#if DEBUG
@testable import BrowserCore
import Testing

/// Debug's anchor for the end-to-end run (`-PlainTeamAnchor dev:<id>:<key>`,
/// build/plain-team-e2e/plan.md): taken for its server only, refused when malformed, and the
/// shipped source names only production's account (`PlainTeamAnchorTests`).
struct PlainTeamDebugAnchorTests {
    private let id = "0E5D5A0B-6F3B-4C55-9C1F-3A2B1C0D9E8F"

    @Test func aDevAnchorIsTakenForDevOnly() {
        let args = ["Plain", "-PlainTeamAnchor", "dev:\(id):AbCdEf_-123"]
        let anchor = FixedChoices.debugPlainTeam(for: .dev, arguments: args)
        #expect(anchor == FixedChoices.PlainTeamAnchor(accountID: id.lowercased(), accountKey: "AbCdEf_-123"))
        #expect(FixedChoices.debugPlainTeam(for: .prod, arguments: args) == nil)
    }

    @Test func aMalformedAnchorIsIgnored() {
        for value in ["dev:not-a-uuid:key", "dev:\(id):", "dev:\(id)", "prod", ""] {
            #expect(FixedChoices.debugPlainTeam(for: .dev, arguments: ["Plain", "-PlainTeamAnchor", value]) == nil, "\(value)")
        }
        #expect(FixedChoices.debugPlainTeam(for: .dev, arguments: ["Plain", "-PlainTeamAnchor"]) == nil)
        #expect(FixedChoices.debugPlainTeam(for: .dev, arguments: ["Plain"]) == nil)
    }
}
#endif
