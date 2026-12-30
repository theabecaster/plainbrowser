import Foundation
import MessagesCore
import Testing
@testable import Messages

/// A card seals the same members whatever its site: no platform or kind travels, so older builds
/// decode it.
@Suite struct NewSiteCardBodyTests {
    @Test func aNewSitesCardSealsTheSameMembers() throws {
        let members: Set<String> = ["t", "url", "title", "caption", "author", "handle", "video", "duration_ms", "image", "text"]
        for address in [
            "https://www.reddit.com/r/space/comments/1bq1s8a/", "https://www.facebook.com/reel/1234567890123456/",
            "https://www.threads.com/@mosseri/post/C0j585AvsJq", "https://open.spotify.com/track/4PTG3Z6ehGkBFwjybzWkR8",
        ] {
            let body = BodyEncoder.card(
                .init(url: address, title: "T", caption: "C", author: "A", handle: "h", video: true, durationMs: 4000), text: "look"
            )
            let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
            #expect(Set(object.keys).isSubset(of: members), "\(address)")
            guard case .card(let card, let text) = try Body.parse(body) else {
                Issue.record("not a card: \(address)")
                continue
            }
            #expect(card.url == address && card.title == "T" && text == "look")
        }
    }
}
