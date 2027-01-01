import Foundation
import Testing
@testable import BrowserCore

@Suite struct PostViewRulesTests {
    private func url(_ text: String) -> URL { URL(string: text)! }

    @Test func everyShapeMapsToItsEmbed() throws {
        let cases: [(String, SocialLink.Platform, String, String)] = [
            ("https://www.instagram.com/p/C1a2B3c4D5e/", .instagram, "C1a2B3c4D5e",
             "https://www.instagram.com/p/C1a2B3c4D5e/embed/captioned/"),
            ("https://instagram.com/reel/DDmBy_zRria/?igsh=abc", .instagram, "DDmBy_zRria",
             "https://www.instagram.com/reel/DDmBy_zRria/embed/captioned/"),
            ("https://www.instagram.com/natgeo/p/C1a2B3c4D5e/", .instagram, "C1a2B3c4D5e",
             "https://www.instagram.com/p/C1a2B3c4D5e/embed/captioned/"),
            ("https://www.instagram.com/tv/C1a2B3c4D5e", .instagram, "C1a2B3c4D5e",
             "https://www.instagram.com/reel/C1a2B3c4D5e/embed/captioned/"),
            ("https://www.tiktok.com/@nba/video/7255379108241198378?is_from_webapp=1", .tiktok, "7255379108241198378",
             "https://www.tiktok.com/player/v1/7255379108241198378"),
            ("https://m.tiktok.com/@a.b/video/7255379108241198378", .tiktok, "7255379108241198378",
             "https://www.tiktok.com/player/v1/7255379108241198378"),
            ("https://x.com/NASA/status/1383221042504638464", .x, "1383221042504638464",
             "https://platform.twitter.com/embed/Tweet.html?id=1383221042504638464&dnt=true"),
            ("https://mobile.twitter.com/NASA/status/1383221042504638464?s=20", .x, "1383221042504638464",
             "https://platform.twitter.com/embed/Tweet.html?id=1383221042504638464&dnt=true"),
            ("https://youtu.be/dQw4w9WgXcQ?si=x", .youtube, "dQw4w9WgXcQ",
             "https://www.youtube-nocookie.com/embed/dQw4w9WgXcQ?playsinline=1&enablejsapi=1&origin=https%3A%2F%2Fplainbrowser.com"),
            ("https://m.youtube.com/watch?v=dQw4w9WgXcQ&t=10", .youtube, "dQw4w9WgXcQ",
             "https://www.youtube-nocookie.com/embed/dQw4w9WgXcQ?playsinline=1&enablejsapi=1&origin=https%3A%2F%2Fplainbrowser.com"),
            ("https://www.youtube.com/shorts/tPEE9ZwTmy0", .youtube, "tPEE9ZwTmy0",
             "https://www.youtube-nocookie.com/embed/tPEE9ZwTmy0?playsinline=1&enablejsapi=1&origin=https%3A%2F%2Fplainbrowser.com"),
            ("https://www.youtube.com/live/dQw4w9WgXcQ", .youtube, "dQw4w9WgXcQ",
             "https://www.youtube-nocookie.com/embed/dQw4w9WgXcQ?playsinline=1&enablejsapi=1&origin=https%3A%2F%2Fplainbrowser.com"),
            ("https://www.reddit.com/r/space/comments/1bq1s8a/a_title/?share_id=x", .reddit, "1bq1s8a",
             "https://embed.reddit.com/r/space/comments/1bq1s8a/?embed=true&showmedia=true"),
            ("https://old.reddit.com/r/thespikegame/comments/1h8z1kd/enough_setters/kxyz12/", .reddit, "1h8z1kd",
             "https://embed.reddit.com/r/thespikegame/comments/1h8z1kd/?embed=true&showmedia=true"),
            ("https://m.facebook.com/reel/1234567890123456/?mibextid=x", .facebook, "1234567890123456",
             "https://www.facebook.com/plugins/video.php?href=https%3A%2F%2Fwww%2Efacebook%2Ecom%2Freel%2F1234567890123456%2F&show_text=false"),
            ("https://www.facebook.com/watch/?v=10153231379946729", .facebook, "10153231379946729",
             "https://www.facebook.com/plugins/video.php?href=https%3A%2F%2Fwww%2Efacebook%2Ecom%2Fwatch%2F%3Fv%3D10153231379946729&show_text=false"),
            ("https://www.facebook.com/facebook/videos/a-title/10153231379946729/", .facebook, "10153231379946729",
             "https://www.facebook.com/plugins/video.php?href=https%3A%2F%2Fwww%2Efacebook%2Ecom%2Fwatch%2F%3Fv%3D10153231379946729&show_text=false"),
            ("https://www.threads.net/@mosseri/post/C0j585AvsJq?xmt=1", .threads, "C0j585AvsJq",
             "https://www.threads.com/@mosseri/post/C0j585AvsJq/embed/"),
            ("https://www.threads.com/@a.b_c/post/Df0csMJDN7W", .threads, "Df0csMJDN7W",
             "https://www.threads.com/@a.b_c/post/Df0csMJDN7W/embed/"),
            ("https://open.spotify.com/track/4PTG3Z6ehGkBFwjybzWkR8?si=1", .spotify, "4PTG3Z6ehGkBFwjybzWkR8",
             "https://open.spotify.com/embed/track/4PTG3Z6ehGkBFwjybzWkR8"),
            ("https://open.spotify.com/intl-de/album/6N9PS4QXF1D0OWPk0Sxtb4", .spotify, "6N9PS4QXF1D0OWPk0Sxtb4",
             "https://open.spotify.com/embed/album/6N9PS4QXF1D0OWPk0Sxtb4"),
        ]
        for (address, platform, id, embed) in cases {
            let post = try #require(PostViewRules.post(for: url(address), final: url(address), navigation: .init()), "\(address)")
            #expect(post.platform == platform, "\(address)")
            #expect(post.id == id, "\(address)")
            let page = EmbedHostPage(post)
            #expect(page.embedURL.absoluteString == embed, "\(address)")
            #expect(page.embedURL.host() == URL(string: page.embedOrigin)?.host(), "\(address)")
        }
    }

    @Test func addressesWithNoEmbedStayPages() {
        for address in [
            "https://www.instagram.com/natgeo/", "https://www.instagram.com/stories/natgeo/1/",
            "https://www.instagram.com/share/reel/abc/", "https://www.tiktok.com/@nba",
            "https://vm.tiktok.com/ZMabc/", "https://x.com/NASA", "https://www.youtube.com/@NASA",
            // Reddit without its community (the address redirects to one with it), a share link,
            // a community; a Facebook post, page or share link; a Threads profile; Spotify's
            // artist and show pages.
            "https://www.reddit.com/comments/1bq1s8a/", "https://redd.it/1bq1s8a", "https://www.reddit.com/r/space/s/AbCdEf",
            "https://www.reddit.com/r/space/", "https://www.facebook.com/NASA/posts/1", "https://www.facebook.com/NASA/",
            "https://www.facebook.com/share/v/1AbCd/", "https://fb.watch/abc/", "https://www.threads.com/@zuck",
            "https://open.spotify.com/artist/0gxyHStUsqpMadRV0Di1Qt", "https://open.spotify.com/show/4rOoJ6Egrf8K2IrywzwOMk",
            "https://open.spotify.com/track/short", "https://www.reddit.com/r/space/comments/NOT-B36/x/",
            "https://example.com/p/C1a2B3c4D5e/", "ftp://www.instagram.com/p/C1a2B3c4D5e/",
        ] {
            #expect(PostViewRules.post(for: url(address), final: nil, navigation: .init()) == nil, "\(address)")
        }
    }

    @Test func historyReloadFormsAndRestoresKeepThePage() {
        let post = url("https://www.instagram.com/p/C1a2B3c4D5e/")
        for navigation in [
            PostViewRules.Navigation(isBackForward: true), PostViewRules.Navigation(isReload: true),
            PostViewRules.Navigation(isFormSubmission: true), PostViewRules.Navigation(isRestoring: true),
        ] {
            #expect(PostViewRules.post(for: post, final: post, navigation: navigation) == nil)
        }
    }

    /// Inside the platform's own site the user is using the site: no Post View.
    @Test func onlyFromOutsideThePlatformsSite() {
        let post = url("https://www.instagram.com/reel/DDmBy_zRria/")
        #expect(PostViewRules.post(for: post, final: post, navigation: .init(from: url("https://www.instagram.com/"))) == nil)
        #expect(PostViewRules.post(for: post, final: post, navigation: .init(from: url("https://instagr.am/natgeo"))) == nil)
        #expect(PostViewRules.post(for: post, final: post, navigation: .init(from: url("https://news.example/a"))) != nil)
        #expect(PostViewRules.post(for: post, final: post, navigation: .init(from: nil)) != nil)
        let tweet = url("https://x.com/NASA/status/1383221042504638464")
        #expect(PostViewRules.post(for: tweet, final: tweet, navigation: .init(from: url("https://twitter.com/home"))) == nil)
        #expect(PostViewRules.post(for: tweet, final: tweet, navigation: .init(from: url("https://t.co/abc"))) != nil)
    }

    /// As the default browser, or from a widget, Shortcuts or Handoff.
    @Test func aLinkFromOutsidePlainLoadsItsPage() {
        let posts = [
            "https://www.instagram.com/p/C1a2B3c4D5e/", "https://www.tiktok.com/@nba/video/7255379108241198378",
            "https://x.com/NASA/status/1383221042504638464", "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
            "https://www.reddit.com/r/space/comments/1bq1s8a/x/", "https://www.facebook.com/reel/1234567890123456",
            "https://www.threads.com/@mosseri/post/C0j585AvsJq", "https://open.spotify.com/track/4PTG3Z6ehGkBFwjybzWkR8",
        ]
        #expect(Set(posts.compactMap { SocialLink(url($0))?.platform }) == Set(FixedChoices.postFramePlatforms), "one post per platform")
        for address in posts {
            let post = url(address)
            #expect(PostViewRules.post(for: post, final: post, navigation: .init(isFromOutside: true)) == nil, "\(address)")
            #expect(
                PostViewRules.post(for: post, final: post, navigation: .init(from: url("https://t.co/abc"), isFromOutside: true)) == nil,
                "\(address)"
            )
            #expect(PostViewRules.post(for: post, final: post, navigation: .init(from: url("https://news.example/a"))) != nil, "\(address)")
            #expect(PostViewRules.post(for: post, final: post, navigation: .init()) != nil, "\(address)")
        }
    }

    /// Instagram's own redirect to its sign-in page is still the post.
    @Test func theAnswerMustBeTheSamePlatformsSite() {
        let post = url("https://www.instagram.com/p/C1a2B3c4D5e/")
        let login = url("https://www.instagram.com/accounts/login/?next=%2Fp%2FC1a2B3c4D5e%2F")
        #expect(PostViewRules.post(for: post, final: login, navigation: .init())?.id == "C1a2B3c4D5e")
        #expect(PostViewRules.post(for: post, final: url("https://example.com/"), navigation: .init()) == nil)
    }

    /// A share link and the canonical address of one post are the same post.
    @Test func showWebsiteIsRememberedPerPost() throws {
        let canonical = url("https://www.instagram.com/reel/DDmBy_zRria/")
        let link = try #require(SocialLink(canonical))
        let wanted: Set<String> = [PostViewRules.websiteKey(link)]
        #expect(PostViewRules.post(for: url("https://instagram.com/reels/DDmBy_zRria/?igsh=x"), final: canonical,
                                   navigation: .init(websiteWanted: wanted)) == nil)
        #expect(PostViewRules.post(for: url("https://www.instagram.com/p/Other123/"), final: nil,
                                   navigation: .init(websiteWanted: wanted)) != nil)
    }

    @Test func aTapToTheSamePostIsNotALeave() throws {
        let link = try #require(SocialLink(url("https://www.instagram.com/p/C1a2B3c4D5e/")))
        #expect(PostViewRules.isSamePost(url("https://www.instagram.com/p/C1a2B3c4D5e/?utm_source=ig_embed"), as: link))
        #expect(!PostViewRules.isSamePost(url("https://www.instagram.com/natgeo/"), as: link))
        #expect(!PostViewRules.isSamePost(url("https://www.instagram.com/p/Other123/"), as: link))
        #expect(!PostViewRules.isSamePost(nil, as: link))
    }

    @Test func youTubeErrorsFallBackToThePage() throws {
        let link = try #require(SocialLink(url("https://youtu.be/dQw4w9WgXcQ")))
        for code in [2, 5, 100, 101, 150, 153] {
            var watch = PostFrameWatch(EmbedHostPage(link))
            watch.begin()
            watch.note(.frameLoad(ms: 10))
            #expect(watch.phase == .shown)
            watch.note(.player(platform: .youtube, event: .error, value: code, ms: 20))
            #expect(watch.phase == .unavailable, "\(code)")
        }
    }

    @Test func aTabsPostHasNoCard() throws {
        let tiktok = FramedPost(link: try #require(SocialLink(url("https://www.tiktok.com/@nba/video/7255379108241198378"))))
        #expect(tiktok.title == "@nba · TikTok")
        let reel = FramedPost(link: try #require(SocialLink(url("https://www.instagram.com/reel/DDmBy_zRria/"))))
        #expect(reel.title == "Instagram post")
    }

    @Test func thePillSaysPostView() {
        #expect(PillLead.resolve(isPrivate: false, isReader: false, isTranslated: false, notSecure: false, isPostView: true) == .postView)
        #expect(PillLead.postView.word == "Post View")
        #expect(PillLead.resolve(isPrivate: true, isReader: false, isTranslated: false, notSecure: false, isPostView: true) == .private)
    }

    @Test func newSitesEmbedsSizeAndTheme() throws {
        let reddit = EmbedHostPage(try #require(SocialLink(url("https://www.reddit.com/r/space/comments/1bq1s8a/x/"))))
        #expect(reddit.measuresItself && reddit.source(dark: true).hasSuffix("&theme=dark") && !reddit.source(dark: false).contains("theme"))
        let threads = EmbedHostPage(try #require(SocialLink(url("https://www.threads.com/@mosseri/post/C0j585AvsJq"))))
        #expect(threads.measuresItself && threads.source(dark: true).hasSuffix("/embed/?theme=dark"))
        let reel = EmbedHostPage(try #require(SocialLink(url("https://www.facebook.com/reel/1234567890123456"))))
        #expect(!reel.measuresItself && reel.aspectRatio == 9.0 / 16.0 && reel.link.isVideoByAddress && reel.link.shape == .reel)
        let video = EmbedHostPage(try #require(SocialLink(url("https://www.facebook.com/watch?v=10153231379946729"))))
        #expect(video.aspectRatio == 16.0 / 9.0 && video.link.canonicalURL.absoluteString == "https://www.facebook.com/watch/?v=10153231379946729")
        let song = EmbedHostPage(try #require(SocialLink(url("https://open.spotify.com/track/4PTG3Z6ehGkBFwjybzWkR8"))))
        #expect(!song.measuresItself && !song.link.isVideoByAddress && song.link.scope == "track")
        // From its own origin only.
        for page in [reddit, threads] {
            let bridge = page.bridge()
            #expect(bridge.contains(EmbedHostPage.jsString(page.embedOrigin)) && bridge.contains("event.origin !== origin"))
        }
        #expect(reddit.bridge().contains("resize.embed") && threads.bridge().contains("typeof data === \"number\""))
    }

    /// Inside its own site (signed in, most likely) the page shows.
    @Test func newSitesFollowTheSameRules() {
        for address in [
            "https://www.reddit.com/r/space/comments/1bq1s8a/x/", "https://www.facebook.com/reel/1234567890123456",
            "https://www.threads.com/@mosseri/post/C0j585AvsJq", "https://open.spotify.com/track/4PTG3Z6ehGkBFwjybzWkR8",
        ] {
            let post = url(address)
            #expect(PostViewRules.post(for: post, final: post, navigation: .init(from: url("https://example.com/"))) != nil, "\(address)")
            #expect(PostViewRules.post(for: post, final: post, navigation: .init(from: post.deletingLastPathComponent())) == nil, "\(address)")
        }
        // Post View replaces the wall.
        let reel = url("https://www.facebook.com/reel/1234567890123456")
        #expect(PostViewRules.post(for: reel, final: url("https://m.facebook.com/login/?next=x"), navigation: .init()) != nil)
    }
}
