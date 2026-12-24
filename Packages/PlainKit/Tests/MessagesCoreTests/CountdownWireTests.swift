import Foundation
@testable import MessagesCore
import Testing

/// Tier B's wire members (docs/messages-api.md "Countdowns", §4; chat-timer-plan §14 S16, S20).
@Suite struct CountdownWireTests {
    private func json(_ value: some Encodable) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: try JSONEncoder().encode(value)) as? [String: Any])
    }

    /// S16: absent keeps the server's token, null clears it, a string sets it.
    @Test func tokenLifecycle() throws {
        let base = Wire.PushRegistration(token: "ab", environment: .sandbox, pushSecret: Data([1]), filtering: false)
        #expect(try json(base)["activity_token"] == nil)
        var off = base
        off.activityToken = .clear
        let o = try json(off)
        #expect(o.keys.contains("activity_token") && o["activity_token"] is NSNull)
        var on = base
        on.activityToken = .set("cafe")
        #expect(try json(on)["activity_token"] as? String == "cafe")
        let round = try JSONDecoder().decode(Wire.PushRegistration.self, from: try JSONEncoder().encode(off))
        #expect(round.activityToken == .clear)
    }

    /// The bundle's countdown members: only the key and the numbers, outside the hash.
    @Test func bundleMembers() throws {
        let start = try json(Wire.BundleRequest.CountdownStart(key: "k", durationS: 600))
        #expect(start["key"] as? String == "k" && start["duration_s"] as? Int == 600)
        let extend = try json(Wire.BundleRequest.CountdownChange(key: "k", addS: 300))
        #expect(extend["add_s"] as? Int == 300 && extend["cancel"] == nil && extend["unsend"] == nil)
        let cancel = try json(Wire.BundleRequest.CountdownChange(key: "k", cancel: true))
        #expect(cancel["cancel"] as? Bool == true && cancel["add_s"] == nil)
    }
}
