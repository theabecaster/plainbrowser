import Foundation
import Testing
@testable import BrowserCore

/// Nothing an older build reads may stop decoding because of the newer sites.
@Suite struct PostViewCompatTests {
    /// The tab frames store as the oldest builds read it: the four first platforms only, decoded as
    /// one list.
    private struct FirstBuildLink: Decodable {
        enum Platform: String, Decodable { case instagram, tiktok, youtube, x }
        enum Shape: String, Decodable { case post, reel, short }
        let platform: Platform
        let shape: Shape
        let id: String
        let handle: String?
        let canonicalURL: URL
    }
    private struct FirstBuildEntry: Decodable {
        struct Frame: Decodable {
            struct Post: Decodable {
                let link: FirstBuildLink
                let authorName: String?
                let handle: String?
            }
            let post: Post
            let isShown: Bool
        }
        let id: UUID
        let frame: Frame
    }
    private struct Entry: Codable {
        var id: UUID
        var frame: SavedPostFrame
    }

    private func entry(_ address: String) throws -> Entry {
        let link = try #require(SocialLink(URL(string: address)!))
        return Entry(id: UUID(), frame: SavedPostFrame(post: FramedPost(link: link), isShown: true))
    }

    @Test func firstBuildsStillReadTheirFrames() throws {
        let entries = try [
            entry("https://www.instagram.com/p/C1a2B3c4D5e/"), entry("https://www.reddit.com/r/space/comments/1bq1s8a/x/"),
            entry("https://x.com/NASA/status/1383221042504638464"), entry("https://open.spotify.com/track/4PTG3Z6ehGkBFwjybzWkR8"),
        ]
        // The whole list is what a first build could not read: one new platform fails it all.
        let all = try JSONEncoder().encode(entries)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode([FirstBuildEntry].self, from: all) }
        let first = try JSONEncoder().encode(entries.filter(\.frame.isReadableByFirstBuilds))
        let read = try JSONDecoder().decode([FirstBuildEntry].self, from: first)
        #expect(read.map(\.frame.post.link.platform) == [.instagram, .x])
    }

    /// A platform it does not know (a later build's) drops that frame only.
    @Test func aLaterPlatformCostsOnlyItsFrame() throws {
        let known = try entry("https://www.threads.com/@mosseri/post/C0j585AvsJq")
        var json = try #require(String(data: JSONEncoder().encode([known, known]), encoding: .utf8))
        json = json.replacing("\"threads\"", with: "\"mastodon\"", maxReplacements: 1)
        let read = try JSONDecoder().decode(LossyList<Entry>.self, from: Data(json.utf8)).elements
        #expect(read.count == 1 && read[0].frame.post.link.platform == .threads)
        // A first build's frame, with no `scope`.
        let old = """
        [{"id":"\(UUID().uuidString)","frame":{"isShown":true,"post":{"link":{"platform":"tiktok","shape":"post",\
        "id":"7255379108241198378","handle":"nba","canonicalURL":"https://www.tiktok.com/@nba/video/7255379108241198378"}}}},
        "not an entry"]
        """
        let oldRead = try JSONDecoder().decode(LossyList<Entry>.self, from: Data(old.utf8)).elements
        #expect(oldRead.count == 1 && oldRead[0].frame.post.link.scope == nil && oldRead[0].frame.post.link.platform == .tiktok)
    }

    /// A card on the wire is its address and words: every build reads the platform from the
    /// address, and shows the site's card for a site whose posts it does not know.
    @Test func cardsOfNewSitesStayTheirSitesOnOlderReaders() throws {
        for address in [
            "https://www.reddit.com/r/space/comments/1bq1s8a/x/", "https://www.facebook.com/reel/1234567890123456",
            "https://www.threads.com/@mosseri/post/C0j585AvsJq", "https://open.spotify.com/track/4PTG3Z6ehGkBFwjybzWkR8",
        ] {
            let url = try #require(URL(string: address))
            let link = try #require(SocialLink(url), "\(address)")
            // Its card is the site's, by host.
            #expect(!SavedPostFrame.firstPlatforms.contains(link.platform) && CardSite(url) != nil, "\(address)")
            let newer = PostCard(url: url, platform: link.platform)
            #expect(FramedPost(newer) != nil && newer.site == CardSite(url), "\(address)")
        }
    }
}
