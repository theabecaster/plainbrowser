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
        ] {
            guard case .frame(let post) = PostViewerContent(card(address)) else {
                Issue.record("\(address) did not open in the post frame")
                continue
            }
            // The address shared is the post's own, without tracking parameters.
            #expect(post.url.query() == nil)
        }
        for address in [
            "https://www.youtube.com/watch?v=dQw4w9WgXcQ", "https://www.youtube.com/shorts/tPEE9ZwTmy0",
            "https://www.reddit.com/r/space/comments/1bq1s8a/x/", "https://www.facebook.com/NASA/", "https://www.threads.com/@zuck",
            "https://open.spotify.com/track/4PTG3Z6ehGkBFwjybzWkR8", "https://music.apple.com/us/album/x/1559885420?i=1559885421",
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
        #expect(state.open(Self.reel, now: Self.now) == .load(dropsWarm: false))
        #expect(state.phase == .opening)
        // Nothing else opens, closes or becomes a tab while the zoom runs.
        #expect(state.open(Self.article, now: Self.now) == .refused)
        #expect(!state.beginClose())
        #expect(!state.promote())
        state.openEnded(landed: true)
        #expect(state.phase == .shown)
        #expect(state.shown == Self.reel)
        #expect(state.beginClose())
        #expect(state.phase == .closing)
        #expect(!state.promote())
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
        #expect(state.open(Self.reel, now: Self.now.addingTimeInterval(59)) == .reuseWarm)
        #expect(state.warm == nil)
        #expect(state.shown == Self.reel)
    }

    @Test func theWarmPageExpiresAndAnotherCardDropsIt() {
        var state = PostViewerState()
        _ = state.open(Self.reel, now: Self.now)
        state.openEnded(landed: true)
        _ = state.beginClose()
        state.closeEnded(closed: true, now: Self.now)
        #expect(!state.expire(now: Self.now.addingTimeInterval(59.9)))
        var expired = state
        #expect(expired.expire(now: Self.now.addingTimeInterval(60)))
        #expect(expired.warm == nil)
        #expect(!expired.expire(now: Self.now.addingTimeInterval(61)))
        // Past its time, the same card loads again.
        var late = state
        #expect(late.open(Self.reel, now: Self.now.addingTimeInterval(61)) == .load(dropsWarm: false))
        // Another card takes the warm page's place.
        #expect(state.open(Self.article, now: Self.now.addingTimeInterval(5)) == .load(dropsWarm: true))
        #expect(state.warm == nil)
    }

    @Test func memoryPressureDropsOnlyTheWarmPage() {
        var state = PostViewerState()
        #expect(!state.dropWarm())
        _ = state.open(Self.reel, now: Self.now)
        state.openEnded(landed: true)
        _ = state.beginClose()
        state.closeEnded(closed: true, now: Self.now)
        _ = state.open(Self.article, now: Self.now)
        state.openEnded(landed: true)
        #expect(!state.dropWarm())
        #expect(state.shown == Self.article)
        _ = state.beginClose()
        state.closeEnded(closed: true, now: Self.now)
        #expect(state.dropWarm())
        #expect(state.warm == nil && state.warmUntil == nil)
    }

    @Test func openAsTabLetsGoOfThePageAndKeepsNothingWarm() {
        var state = PostViewerState()
        _ = state.open(Self.reel, now: Self.now)
        #expect(!state.mayPromote)
        state.openEnded(landed: true)
        #expect(state.mayPromote)
        #expect(state.promote())
        #expect(state.phase == .closed)
        #expect(state.shown == nil)
        // The page is a tab's now: it is not the viewer's to reuse.
        #expect(state.warm == nil)
        #expect(state.open(Self.reel, now: Self.now) == .load(dropsWarm: false))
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
        #expect(state.open(Self.reel, now: Self.now) == .refused)
        #expect(state.open(Self.article, now: Self.now) == .replace)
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
