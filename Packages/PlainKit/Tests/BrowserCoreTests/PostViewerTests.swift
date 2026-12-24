import Foundation
import Testing
@testable import BrowserCore

/// The post viewer's rules (docs/research/post-viewing.md): what a card opens, the viewer's
/// phases, "Open as Tab", the page kept warm after a close, and the swipe down.
@Suite struct PostViewerTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let reel = PostViewerKey(message: UUID(), url: URL(string: "https://www.instagram.com/reel/DDmBy_zRria/")!)
    private static let article = PostViewerKey(message: UUID(), url: URL(string: "https://example.com/a")!)

    private func card(_ address: String) -> PostCard {
        let url = URL(string: address)!
        return PostCard(url: url, platform: SocialLink(url)?.platform)
    }

    @Test func framedPlatformsOpenTheirEmbedAndOthersTheirPage() {
        for address in [
            "https://www.instagram.com/reel/DDmBy_zRria/?igsh=abc", "https://www.instagram.com/p/CUyGAcRJBLx/",
            "https://www.tiktok.com/@nba/video/7255379108241198378", "https://x.com/NASA/status/1383221042504638464",
            "https://www.youtube.com/watch?v=dQw4w9WgXcQ", "https://www.youtube.com/shorts/tPEE9ZwTmy0",
            "https://www.reddit.com/r/space/comments/1bq1s8a/x/", "https://www.facebook.com/reel/1234567890123456",
            "https://www.threads.com/@mosseri/post/C0j585AvsJq", "https://open.spotify.com/track/4PTG3Z6ehGkBFwjybzWkR8?si=1",
        ] {
            guard case .frame(let post) = PostViewerContent(card(address)) else {
                Issue.record("\(address) did not open in the post frame")
                continue
            }
            // The address shared is the post's own, without tracking parameters (a YouTube
            // video's id is its query).
            #expect(post.url.query() == nil || post.url.query() == "v=\(post.link.id)")
        }
        for address in [
            "https://www.youtube.com/@NASA", "https://www.reddit.com/r/space/", "https://www.facebook.com/NASA/",
            "https://www.facebook.com/NASA/posts/1", "https://www.threads.com/@zuck",
            "https://open.spotify.com/artist/0gxyHStUsqpMadRV0Di1Qt", "https://music.apple.com/us/album/x/1559885420?i=1559885421",
            "https://arstechnica.com/",
        ] {
            #expect(PostViewerContent(card(address)) == .page(URL(string: address)!), "\(address)")
        }
    }

    @Test func onlyWebAddressesOpen() {
        #expect(PostViewerContent(card("ftp://example.com/a")) == nil)
        #expect(PostViewerContent(card("plainbrowser://open")) == nil)
        #expect(PostViewerContent(card("https://example.com/a"))?.url == URL(string: "https://example.com/a"))
    }

    @Test func placementFollowsWhereMessagesIs() {
        #expect(PostViewerPlacement(messagesInSidePane: false) == .overMessages)
        #expect(PostViewerPlacement(messagesInSidePane: true) == .pageArea)
    }

    @Test func openShowCloseKeepsThePageWarm() {
        var state = PostViewerState()
        let result1 = state.open(Self.reel, now: Self.now)
        #expect(result1 == .load(dropsWarm: false))
        #expect(state.phase == .opening)
        // Nothing else opens, closes or becomes a tab while the zoom runs.
        let result2 = state.open(Self.article, now: Self.now)
        #expect(result2 == .refused)
        let result3 = state.beginClose()
        #expect(!result3)
        let result4 = state.promote()
        #expect(!result4)
        state.openEnded(landed: true)
        #expect(state.phase == .shown)
        #expect(state.shown == Self.reel)
        let result5 = state.beginClose()
        #expect(result5)
        #expect(state.phase == .closing)
        let result6 = state.promote()
        #expect(!result6)
        state.closeEnded(closed: true, now: Self.now)
        #expect(state.phase == .closed)
        #expect(state.shown == nil)
        #expect(state.warm == Self.reel)
        #expect(state.warmUntil == Self.now.addingTimeInterval(FixedChoices.postViewerWarmSeconds))
    }

    @Test func theSameCardWithinTheMinuteReusesItsPage() {
        var state = PostViewerState()
        _ = state.open(Self.reel, now: Self.now)
        state.openEnded(landed: true)
        _ = state.beginClose()
        state.closeEnded(closed: true, now: Self.now)
        let result7 = state.open(Self.reel, now: Self.now.addingTimeInterval(59))
        #expect(result7 == .reuseWarm)
        #expect(state.warm == nil)
        #expect(state.shown == Self.reel)
    }

    @Test func theWarmPageExpiresAndAnotherCardDropsIt() {
        var state = PostViewerState()
        _ = state.open(Self.reel, now: Self.now)
        state.openEnded(landed: true)
        _ = state.beginClose()
        state.closeEnded(closed: true, now: Self.now)
        let result8 = state.expire(now: Self.now.addingTimeInterval(59.9))
        #expect(!result8)
        var expired = state
        let result9 = expired.expire(now: Self.now.addingTimeInterval(60))
        #expect(result9)
        #expect(expired.warm == nil)
        let result10 = expired.expire(now: Self.now.addingTimeInterval(61))
        #expect(!result10)
        // Past its time, the same card loads again, and the page that waited is released (its
        // expiry may not have run yet).
        var late = state
        let result11 = late.open(Self.reel, now: Self.now.addingTimeInterval(61))
        #expect(result11 == .load(dropsWarm: true))
        // Another card takes the warm page's place.
        let result12 = state.open(Self.article, now: Self.now.addingTimeInterval(5))
        #expect(result12 == .load(dropsWarm: true))
        #expect(state.warm == nil)
    }

    @Test func memoryPressureDropsOnlyTheWarmPage() {
        var state = PostViewerState()
        let result13 = state.dropWarm()
        #expect(!result13)
        _ = state.open(Self.reel, now: Self.now)
        state.openEnded(landed: true)
        _ = state.beginClose()
        state.closeEnded(closed: true, now: Self.now)
        _ = state.open(Self.article, now: Self.now)
        state.openEnded(landed: true)
        let result14 = state.dropWarm()
        #expect(!result14)
        #expect(state.shown == Self.article)
        _ = state.beginClose()
        state.closeEnded(closed: true, now: Self.now)
        let result15 = state.dropWarm()
        #expect(result15)
        #expect(state.warm == nil && state.warmUntil == nil)
    }

    @Test func openAsTabLetsGoOfThePageAndKeepsNothingWarm() {
        var state = PostViewerState()
        _ = state.open(Self.reel, now: Self.now)
        #expect(!state.mayPromote)
        state.openEnded(landed: true)
        #expect(state.mayPromote)
        let result16 = state.promote()
        #expect(result16)
        #expect(state.phase == .closed)
        #expect(state.shown == nil)
        // The page is a tab's now: it is not the viewer's to reuse.
        #expect(state.warm == nil)
        let result17 = state.open(Self.reel, now: Self.now)
        #expect(result17 == .load(dropsWarm: false))
    }

    @Test func aSwipeLetGoShortReturnsToTheViewer() {
        var state = PostViewerState()
        _ = state.open(Self.reel, now: Self.now)
        state.openEnded(landed: true)
        _ = state.beginClose()
        state.closeEnded(closed: false, now: Self.now)
        #expect(state.phase == .shown)
        #expect(state.shown == Self.reel)
        #expect(state.warm == nil)
    }

    @Test func anOpenTurnedBackKeepsNothing() {
        var state = PostViewerState()
        _ = state.open(Self.reel, now: Self.now)
        state.openEnded(landed: false)
        #expect(state.phase == .closed)
        #expect(state.shown == nil && state.warm == nil)
    }

    @Test func besideTheChatAnotherCardReplacesTheShownPost() {
        var state = PostViewerState()
        _ = state.open(Self.reel, now: Self.now)
        state.openEnded(landed: true)
        let result18 = state.open(Self.reel, now: Self.now)
        #expect(result18 == .refused)
        let result19 = state.open(Self.article, now: Self.now)
        #expect(result19 == .replace)
        #expect(state.shown == Self.article)
        #expect(state.phase == .opening)
    }

    @Test func aPageThatGoesByItselfClosesTheViewer() {
        var state = PostViewerState()
        _ = state.open(Self.reel, now: Self.now)
        state.openEnded(landed: true)
        state.dropShown()
        #expect(state.phase == .closed)
        #expect(state.shown == nil && state.warm == nil)
    }

    @Test func swipeDownFollowsTheFingerAndCommitsByDistanceOrFlick() {
        #expect(PostViewerSwipe.progress(translation: 0, height: 800) == 0)
        #expect(PostViewerSwipe.progress(translation: -50, height: 800) == 0)
        #expect(PostViewerSwipe.progress(translation: 200, height: 800) == 0.5)
        #expect(PostViewerSwipe.progress(translation: 900, height: 800) == 1)
        #expect(PostViewerSwipe.progress(translation: 100, height: 0) == 0)
        #expect(!PostViewerSwipe.closes(progress: 0.2, velocity: 0))
        #expect(PostViewerSwipe.closes(progress: 0.4, velocity: 0))
        #expect(PostViewerSwipe.closes(progress: 0.05, velocity: FixedChoices.postViewerSwipeFlickSpeed + 1))
        // A flick back up keeps it open, however far it had come.
        #expect(!PostViewerSwipe.closes(progress: 0.9, velocity: -FixedChoices.postViewerSwipeFlickSpeed - 1))
    }

    @Test func nothingLoadsBeforeTheTap() {
        #expect(!FixedChoices.postViewerLoadsBeforeTap)
    }
}
