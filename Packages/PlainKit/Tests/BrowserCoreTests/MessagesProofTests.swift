#if DEBUG
@testable import BrowserCore
import Foundation
import Testing

/// The Messages phase 0 proofs' pure parts (docs/research/messages-proofs.md).
@Suite struct MessagesProofTests {
    @Test(arguments: [
        ("https://www.instagram.com/p/CUyGAcRJBLx/?igsh=abc", "instagram", "post", "CUyGAcRJBLx", "https://www.instagram.com/p/CUyGAcRJBLx/"),
        ("https://instagram.com/reel/DDmBy_zRria", "instagram", "reel", "DDmBy_zRria", "https://www.instagram.com/reel/DDmBy_zRria/"),
        ("https://www.instagram.com/natgeo/p/BJBGjUSDf2T/", "instagram", "post", "BJBGjUSDf2T", "https://www.instagram.com/p/BJBGjUSDf2T/"),
        ("https://m.youtube.com/watch?v=9bZkp7q19f0&t=10", "youtube", "post", "9bZkp7q19f0", "https://www.youtube.com/watch?v=9bZkp7q19f0"),
        ("https://youtu.be/dQw4w9WgXcQ?si=x", "youtube", "post", "dQw4w9WgXcQ", "https://www.youtube.com/watch?v=dQw4w9WgXcQ"),
        ("https://www.youtube.com/shorts/YlvcFJOE-OE", "youtube", "short", "YlvcFJOE-OE", "https://www.youtube.com/shorts/YlvcFJOE-OE"),
        ("https://www.tiktok.com/@khaby.lame/video/6948740634060639493?lang=en", "tiktok", "post", "6948740634060639493",
         "https://www.tiktok.com/@khaby.lame/video/6948740634060639493"),
        ("https://twitter.com/NASA/status/1383221042504638464", "x", "post", "1383221042504638464", "https://x.com/NASA/status/1383221042504638464"),
    ])
    func recognizes(url: String, platform: String, shape: String, id: String, canonical: String) throws {
        let link = try #require(SocialLink(URL(string: url)!))
        #expect(link.platform.rawValue == platform)
        #expect(link.shape.rawValue == shape)
        #expect(link.id == id)
        #expect(link.canonicalURL.absoluteString == canonical)
    }

    @Test(arguments: [
        "https://www.instagram.com/natgeo/",
        "https://www.instagram.com/p/<script>/",
        "https://www.youtube.com/watch?v=short",
        "https://www.tiktok.com/@a\"b/video/1",
        "https://example.com/p/abc",
        "ftp://www.instagram.com/p/abc/",
        "https://x.com/NASA",
    ])
    func refuses(url: String) {
        #expect(SocialLink(URL(string: url)!) == nil)
    }

    @Test func hostPageUsesThePlatformsEmbedAndEscapes() throws {
        let link = try #require(SocialLink(URL(string: "https://www.instagram.com/reel/DDmBy_zRria/")!))
        let page = try #require(EmbedHostPage(link))
        #expect(page.embedURL.absoluteString == "https://www.instagram.com/reel/DDmBy_zRria/embed/captioned/")
        #expect(page.embedOrigin == "https://www.instagram.com")
        let html = page.html(dark: false)
        #expect(html.contains("src=\"https://www.instagram.com/reel/DDmBy_zRria/embed/captioned/\""))
        // Never the camera, microphone or location.
        #expect(!html.contains("camera") && !html.contains("microphone") && !html.contains("geolocation"))
        #expect(EmbedHostPage.escapeHTML("<a href=\"x\">'&") == "&lt;a href=&quot;x&quot;&gt;&#39;&amp;")
        #expect(EmbedHostPage.jsString("</script>") == "\"\\u003C\\/script>\"")
    }

    @Test func youTubeHostPageAsksForThePlayerAPIFromPlainsOrigin() throws {
        let link = try #require(SocialLink(URL(string: "https://youtu.be/dQw4w9WgXcQ")!))
        let page = try #require(EmbedHostPage(link))
        #expect(page.embedURL.absoluteString.contains("playsinline=1"))
        #expect(page.embedURL.absoluteString.contains("origin=https%3A%2F%2Fplainbrowser.com"))
        #expect(EmbedHostPage.baseURL.absoluteString == "https://plainbrowser.com/")
        let post = try #require(SocialLink(URL(string: "https://x.com/NASA/status/1")!))
        #expect(EmbedHostPage(post) == nil)
    }

    @Test func messagesAreCheckedAndClamped() {
        #expect(EmbedMessage.parse(["kind": "measure", "height": 99999, "ms": 12]) == .measure(height: 4000, ms: 12))
        #expect(EmbedMessage.parse(["kind": "measure", "height": 10, "ms": 1]) == .measure(height: 200, ms: 1))
        #expect(EmbedMessage.parse(["kind": "youtube", "type": "onError", "value": 153, "ms": 5])
            == .player(platform: .youtube, event: .error, value: 153, ms: 5))
        #expect(EmbedMessage.parse(["kind": "tiktok", "type": "onStateChange", "value": 1, "ms": 5])
            == .player(platform: .tiktok, event: .stateChange, value: 1, ms: 5))
        #expect(EmbedMessage.parse(["kind": "youtube", "type": "navigate", "ms": 5]) == nil)
        // TikTok's mute, volume, clock and error code; never from another platform, never a wild number.
        #expect(EmbedMessage.parse(["kind": "tiktok", "type": "onMute", "value": 1, "ms": 5])
            == .player(platform: .tiktok, event: .mute, value: 1, ms: 5))
        #expect(EmbedMessage.parse(["kind": "tiktok", "type": "onCurrentTime", "value": 1500, "ms": 5])
            == .player(platform: .tiktok, event: .clock, value: 1500, ms: 5))
        #expect(EmbedMessage.parse(["kind": "tiktok", "type": "onPlayerError", "value": 3002, "ms": 5])
            == .player(platform: .tiktok, event: .playerError, value: 3002, ms: 5))
        #expect(EmbedMessage.parse(["kind": "youtube", "type": "onMute", "value": 1, "ms": 5]) == nil)
        #expect(EmbedMessage.parse(["kind": "tiktok", "type": "onVolumeChange", "value": 1e300, "ms": 5])
            == .player(platform: .tiktok, event: .volume, value: nil, ms: 5))
        #expect(EmbedMessage.parse(["kind": "eval"]) == nil)
        #expect(EmbedMessage.parse("MEASURE") == nil)
        #expect(EmbedMessage.parse(["kind": "frameLoad", "ms": -1]) == nil)
    }

    @Test func openGraphReadsTheHeadOnly() {
        let html = """
        <html><head><title>NASA &amp; friends</title>
        <meta property="og:title" content="NASA on Instagram: &quot;It takes two to tango&quot;">
        <meta content='https://cdn.example.com/a.jpg' property='og:image' />
        <META NAME="description" CONTENT="desc">
        <meta property="og:type" content="video">
        </head><body><meta property="og:title" content="body one"></body></html>
        """
        let tags = OpenGraph.parse(html)
        #expect(tags["og:title"] == "NASA on Instagram: &quot;It takes two to tango&quot;")
        #expect(tags["og:image"] == "https://cdn.example.com/a.jpg")
        #expect(OpenGraph.imageURL(["og:image": "https://cdn.example.com/a.jpg?a=1&amp;oe=2"])?.query == "a=1&oe=2")
        #expect(tags["description"] == "desc")
        #expect(tags["title"] == "NASA &amp; friends")
        var card = PostCard(url: URL(string: "https://www.instagram.com/p/CUyGAcRJBLx/")!, platform: .instagram)
        card.apply(openGraph: tags, link: SocialLink(card.url))
        #expect(card.authorName == "NASA")
        #expect(card.caption == "It takes two to tango")
        #expect(card.isVideo)
    }

    @Test func cardTextDropsControlsAndBidiOverrides() {
        #expect(CardText.clean("a\u{202E}b\u{0007}c\n\n d", limit: 50) == "abc d")
        #expect(CardText.clean("   ", limit: 10) == nil)
        #expect(CardText.clean("abcdefghij", limit: 5) == "abcd…")
        #expect(CardText.clean("Tom &#x26; Jerry", limit: 50) == "Tom & Jerry")
    }

    @Test(arguments: [
        ("https://www.instagram.com/p/x/", true),
        ("http://www.instagram.com/p/x/", false),
        ("https://192.168.1.1/a", false),
        ("https://[::1]/a", false),
        ("https://printer/a", false),
        ("https://nas.local/a", false),
        ("https://router.home.arpa/a", false),
        ("https://example.com:8443/a", false),
    ])
    func fetchRules(url: String, allowed: Bool) {
        #expect(LinkFetchRules.isAllowed(URL(string: url)!) == allowed)
    }

    @Test func xOEmbedTextComesFromTheBlockquote() throws {
        let json = #"{"author_name":"NASA","html":"<blockquote class=\"twitter-tweet\"><p lang=\"en\">Spin test <a href=\"x\">#Mars</a></p>&mdash; NASA</blockquote>"}"#
        let oembed = try JSONDecoder().decode(OEmbed.self, from: Data(json.utf8))
        #expect(oembed.authorName == "NASA")
        #expect(oembed.postText == "Spin test #Mars")
    }

    @Test func corpusHasTheShapesTheProofAsksFor() {
        let instagram = ProofCorpus.instagram
        #expect(instagram.count == 30)
        #expect(instagram.filter { $0.kind == .post }.count == 10)
        #expect(instagram.filter { $0.kind == .reel }.count == 8)
        #expect(instagram.filter { $0.kind == .carousel }.count == 6)
        #expect(instagram.filter { !$0.expectsEmbed }.count == 6)
        // Every link is recognized by Plain's own recognizer.
        for link in ProofCorpus.links { #expect(SocialLink(link.url)?.platform == link.platform, "\(link.url)") }
    }
}
#endif
