import BrowserCore
import Foundation
import Testing

/// What each platform's saved page gives a card (docs/research/post-previews.md). The pages are
/// the heads Plain's card fetch got on 2026-12-07, cut to their meta tags, signed picture links
/// shortened. No request leaves here.
@Suite struct PostPreviewTests {
    static func fixture(_ name: String) throws -> String {
        let folder = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/PostPreviews")
        return try String(contentsOf: folder.appending(path: name), encoding: .utf8)
    }

    /// The card the builder makes of `page`, answered for `address` with no redirect.
    static func card(_ address: String, page: String, final: String? = nil) throws -> (card: PostCard, tags: [String: String]) {
        let url = try #require(URL(string: address))
        let finalURL = final.flatMap(URL.init(string:))
        let read = OpenGraph.parse(try fixture(page))
        let link = SocialLink(url) ?? CardRead.link(original: url, final: finalURL, tags: read)
        let elsewhere = link == nil && CardRead.leftItsSite(original: url, final: finalURL)
        let tags = elsewhere || CardRead.isWall(original: url, final: finalURL, tags: read) ? [:] : read
        var card = PostCard(url: link?.canonicalURL ?? url, platform: link?.platform, handle: link?.handle, isVideo: link?.isVideoByAddress ?? false)
        if OpenGraph.imageURL(tags) != nil { card.imageAspect = OpenGraph.imageAspect(tags, link: link) }
        card.apply(openGraph: tags, link: link)
        return (card, tags)
    }

    @Test func instagramReel() throws {
        let (card, tags) = try Self.card("https://www.instagram.com/reel/DDmBy_zRria/?igsh=abc", page: "instagram-reel.html")
        #expect(card.url.absoluteString == "https://www.instagram.com/reel/DDmBy_zRria/")
        #expect(card.platform == .instagram && card.isVideo)
        #expect(card.authorName == "SunshineNate" && card.handle == "sunshinenateastro")
        #expect(card.caption == "Jupiter & Moon Friday the 13th #jupiter #moon #telescope #astronomy")
        #expect(card.imageAspect == 9.0 / 16.0)
        // The signed picture link's entities are decoded, or the CDN refuses it.
        #expect(OpenGraph.imageURL(tags)?.query == "a=1&b=2")
        #expect(!card.isFallback)
    }

    /// Instagram's share links (`/share/reel/…`) answer with the post's page: the card is the
    /// post's, by the page's own `og:url` on the same site.
    @Test func instagramShareLinkIsThePostItLeadsTo() throws {
        let (card, _) = try Self.card("https://www.instagram.com/share/reel/BAJfQmVdTz", page: "instagram-reel.html")
        #expect(card.platform == .instagram)
        #expect(card.url.absoluteString == "https://www.instagram.com/reel/DDmBy_zRria/")
        #expect(card.isVideo && card.authorName == "SunshineNate")
        #expect(card.imageAspect == 9.0 / 16.0)
        // The share link's own code is never taken for a post's.
        #expect(SocialLink(URL(string: "https://www.instagram.com/share/reel/BAJfQmVdTz")!) == nil)
        #expect(SocialLink(URL(string: "https://www.instagram.com/share/p/BAJfQmVdTz")!) == nil)
        #expect(SocialLink(URL(string: "https://www.instagram.com/nasa/reel/DDmBy_zRria/")!)?.id == "DDmBy_zRria")
    }

    /// A page of another site that says its address is an Instagram post gets no Instagram mark.
    @Test func aPageCannotClaimAnotherSitesPost() throws {
        let (card, _) = try Self.card("https://example.com/share/reel/x", page: "instagram-reel.html")
        #expect(card.platform == nil && card.site == nil)
        #expect(card.url.absoluteString == "https://example.com/share/reel/x")
    }

    @Test func instagramPostProfileStoryAndUnavailable() throws {
        let post = try Self.card("https://www.instagram.com/p/CUyGAcRJBLx/", page: "instagram-post.html").card
        #expect(post.authorName == "NASA" && post.handle == "nasa" && !post.isVideo && post.imageAspect == 1)
        #expect(post.caption?.hasPrefix("It takes two to tango") == true)

        let profile = try Self.card("https://www.instagram.com/natgeo/", page: "instagram-profile.html").card
        #expect(profile.platform == nil && profile.site?.key == .instagram)
        #expect(profile.authorName == "National Geographic" && profile.handle == "natgeo")
        #expect(profile.caption?.contains("Followers") == true)

        let story = try Self.card("https://www.instagram.com/stories/natgeo/", page: "instagram-story.html").card
        #expect(story.site?.key == .instagram && story.title?.hasPrefix("Watch this story by National Geographic") == true)

        // Private, removed or asking for a login: the page is Instagram's shell, and the card
        // says only what the address does.
        let gone = try Self.card("https://www.instagram.com/p/CPrivate000/", page: "instagram-unavailable.html").card
        #expect(gone.isFallback && gone.platform == .instagram && gone.fallbackTitle == "Instagram post")
        let reel = PostCard(url: URL(string: "https://www.instagram.com/reel/DDmBy_zRria/")!, platform: .instagram)
        #expect(reel.fallbackTitle == "Instagram reel")
    }

    @Test func tikTokGivesOnlyItsAddress() throws {
        let (card, _) = try Self.card("https://www.tiktok.com/@nba/video/7255379108241198378", page: "tiktok-video.html")
        #expect(card.platform == .tiktok && card.handle == "nba" && card.isVideo)
        // "TikTok - Make Your Day" is the site's slogan, not the video's title.
        #expect(card.title == nil && card.caption == nil && card.isFallback)
        // A short link is the video it leads to.
        let short = try Self.card(
            "https://vm.tiktok.com/ZMabc123/", page: "tiktok-video.html", final: "https://www.tiktok.com/@nba/video/7255379108241198378?_r=1"
        ).card
        #expect(short.platform == .tiktok && short.handle == "nba")
        #expect(short.url.absoluteString == "https://www.tiktok.com/@nba/video/7255379108241198378")
        // What the sharing app handed over fills it.
        let filled = card.filled(title: "NBA on TikTok", picture: (Data([1]), 9.0 / 16.0))
        #expect(filled.title == "NBA on TikTok" && filled.imageData != nil && filled.imageAspect == 9.0 / 16.0 && !filled.isFallback)
    }

    @Test func youTubeOEmbed() throws {
        let video = try JSONDecoder().decode(OEmbed.self, from: Data(Self.fixture("youtube-video.oembed.json").utf8))
        #expect(video.title?.contains("Never Gonna Give You Up") == true && video.authorName == "Rick Astley")
        #expect(video.thumbnailURL?.hasPrefix("https://i.ytimg.com/") == true)
        let link = try #require(SocialLink(URL(string: "https://youtu.be/dQw4w9WgXcQ?si=x")!))
        #expect(CardRead.youTubeAspect(link) == 16.0 / 9.0)
        let short = try #require(SocialLink(URL(string: "https://youtube.com/shorts/tPEE9ZwTmy0?si=x")!))
        #expect(short.shape == .short && CardRead.youTubeAspect(short) == 9.0 / 16.0)
        #expect(PostCard(url: short.canonicalURL, platform: .youtube).fallbackTitle == "YouTube Short")
    }

    @Test func xPost() throws {
        let (card, tags) = try Self.card("https://x.com/NASA/status/1383221042504638464", page: "x-post.html")
        #expect(card.platform == .x && card.authorName == "NASA" && card.handle == "NASA")
        #expect(card.caption?.hasPrefix("Encouraging news: #MarsHelicopter") == true)
        #expect(OpenGraph.imageURL(tags)?.host() == "pbs.twimg.com")
        #expect(card.imageAspect == 1024.0 / 576.0)
    }

    @Test func redditPost() throws {
        // Reddit's page answers a logged-out phone with a check page: nothing is read from it.
        let page = try Self.card("https://www.reddit.com/r/thespikegame/comments/1h8z1kd/enough_setters/", page: "reddit-botcheck.html").card
        #expect(page.isFallback && page.site?.key == .reddit && page.platform == .reddit && page.fallbackTitle == "Reddit post")
        // Its keyless oEmbed gives the title and the author.
        let url = try #require(URL(string: "https://old.reddit.com/r/thespikegame/comments/1h8z1kd/enough_setters/?share_id=1"))
        #expect(CardRead.redditOEmbed(url)?.absoluteString
            == "https://www.reddit.com/oembed?url=https%3A%2F%2Fwww%2Ereddit%2Ecom%2Fr%2Fthespikegame%2Fcomments%2F1h8z1kd%2Fenough%5Fsetters%2F")
        #expect(CardRead.subreddit(url) == "r/thespikegame")
        #expect(CardRead.redditOEmbed(URL(string: "https://www.reddit.com/r/space/")!) == nil)
        let oembed = try JSONDecoder().decode(OEmbed.self, from: Data(Self.fixture("reddit-post.oembed.json").utf8))
        #expect(oembed.title == "ENOUGH SETTERS!?!?" && oembed.authorName == "Nitsuj116")
    }

    @Test func facebookAndThreads() throws {
        let page = try Self.card("https://www.facebook.com/NASA/", page: "facebook-page.html").card
        #expect(page.site?.key == .facebook && page.title == "NASA - National Aeronautics and Space Administration")
        // A video's address answers with the login page: none of it goes on the card.
        let login = try Self.card(
            "https://www.facebook.com/NASA/videos/10155497958441772/", page: "facebook-login.html",
            final: "https://m.facebook.com/login/?next=https%3A%2F%2Fwww.facebook.com%2FNASA%2Fvideos%2F10155497958441772%2F"
        ).card
        #expect(login.isFallback && login.fallbackTitle == "Facebook video" && login.isVideo)

        let profile = try Self.card("https://www.threads.com/@zuck", page: "threads-profile.html").card
        #expect(profile.site?.key == .threads && profile.authorName == "Mark Zuckerberg" && profile.handle == "zuck")
        // A post Threads will not show logged out is sent to the front page ("Threads • Log in").
        let wall = try Self.card(
            "https://www.threads.com/@mosseri/post/C8QWTWWxKQH", page: "threads-wall.html", final: "https://www.threads.com/?error=invalid_post"
        ).card
        #expect(wall.isFallback && wall.fallbackTitle == "Threads post")
    }

    @Test func songs() throws {
        let spotify = try Self.card("https://open.spotify.com/track/4PTG3Z6ehGkBFwjybzWkR8?si=1", page: "spotify-track.html").card
        #expect(spotify.site?.key == .spotify && spotify.title == "Never Gonna Give You Up" && spotify.authorName == "Rick Astley")
        #expect(spotify.durationSeconds == 214 && spotify.imageAspect == 1 && !spotify.isVideo)

        let apple = try Self.card("https://music.apple.com/us/album/never-gonna-give-you-up/1559885420?i=1559885421", page: "apple-music-song.html").card
        #expect(apple.site?.key == .appleMusic && apple.title == "Never Gonna Give You Up" && apple.authorName == "Rick Astley")
        var appleLive = PostCard(url: URL(string: "https://music.apple.com/us/album/x/1?i=2")!, platform: nil)
        appleLive.apply(openGraph: ["og:title": "Never Gonna Give You Up by Rick Astley on Apple\u{00A0}Music"], link: nil)
        #expect(appleLive.title == "Never Gonna Give You Up" && appleLive.authorName == "Rick Astley")
        #expect(apple.durationSeconds == 213)
        #expect(CardRead.seconds("PT1H2M3S") == 3723 && CardRead.seconds("PT") == nil && CardRead.seconds("soon") == nil)
    }

    @Test func articleAndVideoPage() throws {
        let article = try Self.card("https://arstechnica.com/", page: "article.html").card
        #expect(article.platform == nil && article.site == nil)
        #expect(article.authorName == "Ars Technica" && article.title == "Ars Technica" && article.imageAspect == 1)
        #expect(article.caption?.hasPrefix("News and reviews") == true)
        let vimeo = try Self.card("https://vimeo.com/76979871", page: "vimeo-video.html").card
        #expect(vimeo.site?.key == .vimeo && vimeo.isVideo && vimeo.title == "The New Vimeo Player (You Know, For Videos)")
    }

    @Test func wallsAreNotRead() throws {
        let post = try #require(URL(string: "https://www.instagram.com/p/CUyGAcRJBLx/"))
        #expect(CardRead.isWall(original: post, final: URL(string: "https://www.instagram.com/accounts/login/?next=%2Fp%2FCUyGAcRJBLx%2F")))
        #expect(CardRead.isWall(original: post, final: URL(string: "https://www.instagram.com/")))
        #expect(CardRead.isWall(original: post, final: URL(string: "https://consent.youtube.com/m?continue=x")))
        #expect(!CardRead.isWall(original: post, final: URL(string: "https://www.instagram.com/nasa/p/CUyGAcRJBLx/")))
        #expect(!CardRead.isWall(original: post, final: nil))
        // A front page shared as itself is no wall.
        #expect(!CardRead.isWall(original: URL(string: "https://arstechnica.com/")!, final: URL(string: "https://arstechnica.com/")))
        // A wall served at the post's own address says so in its `og:url`.
        let video = try Self.card("https://www.facebook.com/NASA/videos/10155497958441772/", page: "facebook-login.html").card
        #expect(video.isFallback && video.title == nil)
        let thread = try Self.card("https://www.threads.com/@mosseri/post/C8QWTWWxKQH", page: "threads-wall.html").card
        #expect(thread.isFallback)
        // An unknown site that names its front page in every `og:url` is still read.
        let article = try #require(URL(string: "https://blog.example.com/2026/a-post"))
        #expect(!CardRead.isWall(original: article, final: article, tags: ["og:url": "https://blog.example.com/"]))
        #expect(CardRead.isWall(original: article, final: article, tags: ["og:url": "https://blog.example.com/login"]))
    }

    /// A known site's link that ends on another site keeps its mark and address, and takes
    /// nothing from that page.
    @Test func anotherSitesPageIsNotReadUnderAKnownSitesMark() throws {
        let out = try Self.card("https://l.facebook.com/l.php?u=https%3A%2F%2Farstechnica.com%2F", page: "article.html", final: "https://arstechnica.com/").card
        #expect(out.site?.key == .facebook && out.isFallback && out.authorName == nil)
        // A shortener has no mark to borrow: it reads where it ends.
        let short = try Self.card("https://sho.rt/abc", page: "article.html", final: "https://arstechnica.com/").card
        #expect(short.site == nil && short.title == "Ars Technica" && short.url.absoluteString == "https://sho.rt/abc")
        #expect(CardRead.leftItsSite(original: URL(string: "https://instagr.am/p/abc/")!, final: URL(string: "https://www.instagram.com/p/abc/")) == false)
    }

    @Test func aLengthFromAPageCannotOverflow() {
        #expect(CardRead.seconds("PT9223372036854775807H") == nil)
        #expect(CardRead.seconds("PT99999H99999M") == nil)
        #expect(CardRead.seconds("9223372036854775808") == nil)
        #expect(CardRead.seconds("PT59M59S") == 3599)
    }

    @Test func sitesAreReadFromTheHostOnly() {
        func key(_ address: String) -> CardSite.Key? { CardSite(URL(string: address)!)?.key }
        #expect(key("https://old.reddit.com/r/x") == .reddit && key("https://redd.it/abc") == .reddit)
        #expect(key("https://m.facebook.com/x") == .facebook && key("https://fb.watch/x/") == .facebook)
        #expect(key("https://www.threads.net/@a") == .threads && key("https://music.apple.com/us/album/x/1") == .appleMusic)
        #expect(key("https://open.spotify.com/track/1") == .spotify && key("https://vm.tiktok.com/x/") == .tiktok)
        // Not by a name inside another host, nor Apple's or Spotify's other pages.
        #expect(key("https://notinstagram.com/p/x") == nil && key("https://instagram.com.evil.example/p/x") == nil)
        #expect(key("https://www.apple.com/music/") == nil && key("https://www.spotify.com/us/") == nil)
    }

    @Test func aProfileIsToldFromAPost() {
        func profile(_ link: String) -> Bool {
            let url = URL(string: link)!
            return PostCard(url: url, platform: SocialLink(url)?.platform).isProfile
        }
        #expect(profile("https://www.instagram.com/natgeo/") && profile("https://www.threads.com/@zuck") && profile("https://www.facebook.com/NASA/"))
        #expect(profile("https://www.instagram.com/stories/natgeo/"))
        #expect(!profile("https://www.instagram.com/p/CUyGAcRJBLx/") && !profile("https://www.threads.com/@zuck/post/abc"))
        #expect(!profile("https://arstechnica.com/gadgets") && !profile("https://www.facebook.com/NASA/videos/1/"))
    }
}
