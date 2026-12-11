import Foundation
import Testing
@testable import BrowserCore

@Suite struct PostFrameTests {
    private func card(_ url: String, author: String? = nil, handle: String? = nil) -> PostCard {
        let address = URL(string: url)!
        return PostCard(url: address, platform: SocialLink(address)?.platform, authorName: author, handle: handle)
    }

    private func watch(_ url: String) -> PostFrameWatch {
        var watch = PostFrameWatch(EmbedHostPage(SocialLink(URL(string: url)!)!))
        watch.begin()
        return watch
    }

    @Test func instagramTikTokAndXOpenInTheFrame() throws {
        let reel = try #require(FramedPost(card("https://www.instagram.com/reels/DDmBy_zRria/?igsh=abc", author: "Nate")))
        #expect(reel.url.absoluteString == "https://www.instagram.com/reel/DDmBy_zRria/")
        #expect(reel.title == "Nate · Instagram")
        #expect(reel.isVideo)
        let tiktok = try #require(FramedPost(card("https://www.tiktok.com/@nba/video/7255379108241198378")))
        #expect(tiktok.handle == "nba")
        #expect(tiktok.title == "@nba · TikTok")
        let post = try #require(FramedPost(card("https://twitter.com/NASA/status/1234567890", handle: "@someoneelse")))
        // The handle in the address wins over what the card says.
        #expect(post.handle == "NASA")
        #expect(post.url.absoluteString == "https://x.com/NASA/status/1234567890")
        #expect(!post.isVideo)
    }

    @Test func youTubeOpensInTheFrameAndOtherPagesAsPages() throws {
        // YouTube joined Post View on 2026-12-08: its privacy-enhanced embed.
        let video = try #require(FramedPost(card("https://youtu.be/dQw4w9WgXcQ?si=x")))
        #expect(video.url.absoluteString == "https://www.youtube.com/watch?v=dQw4w9WgXcQ")
        #expect(FramedPost(card("https://www.youtube.com/shorts/tPEE9ZwTmy0"))?.isVideo == true)
        #expect(FramedPost(card("https://www.youtube.com/@NASA")) == nil)
        #expect(FramedPost(card("https://example.com/p/abc")) == nil)
        #expect(FramedPost(card("https://www.instagram.com/nasa/")) == nil)
    }

    @Test func thePlatformComesFromTheAddressNeverFromTheCard() {
        var forged = card("https://example.com/post")
        forged.platform = .instagram
        #expect(FramedPost(forged) == nil)
    }

    @Test func cardTextIsCleaned() throws {
        let post = try #require(FramedPost(card("https://www.instagram.com/p/BJBGjUSDf2T/", author: "Nat\u{202E}Geo\n", handle: "@natgeo")))
        #expect(post.authorName == "NatGeo")
        #expect(post.handle == "natgeo")
    }

    @Test func xHostPageLoadsTheEmbedFrameItself() throws {
        let page = EmbedHostPage(try #require(SocialLink(URL(string: "https://x.com/NASA/status/1234567890")!)))
        #expect(page.embedOrigin == "https://platform.twitter.com")
        #expect(page.measuresItself)
        let html = page.html(dark: true, framed: true)
        #expect(html.contains("src=\"https://platform.twitter.com/embed/Tweet.html?id=1234567890&amp;dnt=true&amp;theme=dark\""))
        #expect(html.contains("background:transparent"))
        // No script of the platform's in Plain's page.
        #expect(!html.contains("<script"))
    }

    @Test func aFramedPlayerFillsThePage() throws {
        let page = EmbedHostPage(try #require(SocialLink(URL(string: "https://www.tiktok.com/@nba/video/7255379108241198378")!)))
        #expect(page.html(dark: true, framed: true).contains("height:100vh"))
        #expect(page.html(dark: true).contains("aspect-ratio:0.5625"))
    }

    @Test func aPostThatSizesItselfShowsOnItsHeight() {
        var watch = watch("https://www.instagram.com/p/BJBGjUSDf2T/")
        #expect(watch.phase == .loading)
        watch.note(.frameLoad(ms: 300))
        #expect(watch.phase == .loading)
        watch.note(.measure(height: 700, ms: 420))
        #expect(watch.phase == .shown)
        // The wait's end after it showed changes nothing.
        watch.noteMeasureWaitEnded()
        #expect(watch.phase == .shown)
    }

    @Test func aPostThePlatformWillNotShowFallsBack() {
        var watch = watch("https://www.instagram.com/p/CU5Ok8WhUNm/")
        // Before its frame loaded, the measure wait decides nothing.
        watch.noteMeasureWaitEnded()
        #expect(watch.phase == .loading)
        watch.note(.frameLoad(ms: 300))
        watch.noteMeasureWaitEnded()
        #expect(watch.phase == .unavailable)
    }

    @Test func aPlayerShowsOnItsFrameAndFallsBackOnItsOwnError() {
        var watch = watch("https://www.tiktok.com/@nba/video/7255379108241198378")
        watch.note(.frameLoad(ms: 500))
        #expect(watch.phase == .shown)
        // A playback error is the player's own to show.
        watch.note(.player(platform: .tiktok, event: .playerError, value: 3001, ms: 900))
        #expect(watch.phase == .shown)
        watch.note(.player(platform: .tiktok, event: .playerError, value: 1002, ms: 900))
        #expect(watch.phase == .unavailable)
    }

    @Test func aWallNoAnswerAndALostWebView() {
        var walled = watch("https://www.instagram.com/p/BJBGjUSDf2T/")
        walled.noteFrameNavigation(URL(string: "https://www.instagram.com/p/BJBGjUSDf2T/embed/captioned/")!)
        #expect(walled.phase == .loading)
        walled.noteFrameNavigation(URL(string: "https://www.instagram.com/accounts/login/?next=x")!)
        #expect(walled.phase == .unavailable)

        var silent = watch("https://x.com/NASA/status/1234567890")
        silent.noteNoAnswer()
        #expect(silent.phase == .unavailable)

        var stopped = watch("https://www.tiktok.com/@nba/video/7255379108241198378")
        stopped.note(.frameLoad(ms: 500))
        stopped.noteStopped()
        #expect(stopped.phase == .stopped)
        // The fallback stays the fallback when its web view goes.
        walled.noteStopped()
        #expect(walled.phase == .unavailable)
        stopped.rest()
        #expect(stopped.phase == .idle)
    }

    @Test func thePagesOwnToolsAreAbsentInTheFrame() {
        var state = ChromeState()
        state.hasTab = true
        state.hasPage = true
        state.condition = .loaded
        state.isPostFrame = true
        let rules = ControlRules(state)
        // What needs a real page is gone until the user goes on to the full site.
        #expect(!rules.findOnPage)
        #expect(!rules.zoom)
        #expect(!rules.hideItems)
        #expect(!rules.desktopSite)
        #expect(!rules.pageAppearanceMenu)
        #expect(rules.translate == .hidden)
        #expect(rules.reader == .hidden)
        #expect(rules.cookieBanners == .hidden)
        // The post's real address shares and copies, and Reload reloads the embed.
        #expect(rules.shareAndCopy)
        #expect(rules.reload == .reload)
    }
}
