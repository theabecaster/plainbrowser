import Foundation
import Testing
@testable import BrowserCore

/// Facebook's and Threads' refusals look like a post to the embed's own signs; their documents
/// do not (`EmbedDocumentCheck`). The pieces below are cut from the real documents of
/// 2026-12-08 (a public video, a video Facebook would not show, a public thread, a thread that
/// is gone), in English and in Spanish.
@Suite struct EmbedDocumentCheckTests {
    private func link(_ address: String) throws -> SocialLink {
        try #require(SocialLink(URL(string: address)!))
    }

    private func page(_ address: String) throws -> PostFrameWatch {
        var watch = PostFrameWatch(EmbedHostPage(try link(address)))
        watch.begin()
        return watch
    }

    private let facebookShown = #"<div data-sigil="inlineVideo" data-store="{&quot;videoID&quot;:&quot;10153231379946729&quot;,&quot;src&quot;:&quot;https:\/\/video.xx.fbcdn.net\/v\/t42.1790-2\/a.mp4?_nc_cat=1&quot;}"></div>"#
    private let facebookRefused = #"<div id="root" role="main"><div class="_4968"><div class="_4969"><div class="_496d">Video Unavailable</div><div class="_496e">This video may no longer exist</div></div></div></div>"#
    private let facebookRefusedSpanish = #"<div class="_4969"><div class="_496d">Video no disponible</div></div>"#
    private let threadsShown = #"<div class="BodyTextContainer"><span>Threads Update</span></div>"#
    private let threadsRefused = #"<svg aria-label="Threads"></svg><span class="ErrorText">Thread not available</span>"#
    private let threadsRefusedSpanish = #"<span class="ErrorText">El hilo no está disponible</span>"#

    @Test func onlyFacebookAndThreadsAreRead() throws {
        #expect(EmbedDocumentCheck.applies(to: try link("https://www.facebook.com/watch/?v=10153231379946729")))
        #expect(EmbedDocumentCheck.applies(to: try link("https://www.threads.com/@mosseri/post/C0j585AvsJq")))
        for other in ["https://www.instagram.com/p/BJBGjUSDf2T/", "https://www.reddit.com/r/space/comments/1h8z1kd/",
                      "https://open.spotify.com/track/4PTG3Z6ehGkBFwjybzWkR8", "https://youtu.be/dQw4w9WgXcQ"] {
            #expect(!EmbedDocumentCheck.applies(to: try link(other)), "\(other)")
        }
    }

    @Test func theDocumentTellsARefusalInAnyLanguage() {
        #expect(EmbedDocumentCheck.showsPost(facebookShown, on: .facebook))
        #expect(!EmbedDocumentCheck.showsPost(facebookRefused, on: .facebook))
        #expect(!EmbedDocumentCheck.showsPost(facebookRefusedSpanish, on: .facebook))
        #expect(EmbedDocumentCheck.showsPost(threadsShown, on: .threads))
        #expect(!EmbedDocumentCheck.showsPost(threadsRefused, on: .threads))
        #expect(!EmbedDocumentCheck.showsPost(threadsRefusedSpanish, on: .threads))
    }

    /// The read follows redirects on the platform's own site over https, nowhere else.
    @Test func theReadStaysOnThePlatformsSite() {
        let follows = { (address: String, platform: SocialLink.Platform) in
            EmbedDocumentCheck.mayFollow(URL(string: address), on: platform)
        }
        #expect(follows("https://m.facebook.com/plugins/video.php?href=x", .facebook))
        #expect(follows("https://www.threads.net/@a/post/b/embed/", .threads))
        #expect(!follows("http://m.facebook.com/plugins/video.php", .facebook))
        #expect(!follows("https://facebook.com.evil.example/x", .facebook))
        #expect(!follows("https://evilfacebook.com/x", .facebook))
        #expect(!follows("https://www.threads.com/x", .facebook))
        #expect(!follows("https://www.reddit.com/x", .reddit))
    }

    /// A document of another shape (the platform changed it, a consent page) shows the post:
    /// the embed's own signs decide, never a wall for a playable post.
    @Test func anUnknownDocumentShowsThePost() {
        for document in ["", "<html><body>Something else</body></html>"] {
            #expect(EmbedDocumentCheck.showsPost(document, on: .facebook))
            #expect(EmbedDocumentCheck.showsPost(document, on: .threads))
        }
    }

    /// The post shows once both the embed and its document say so, in either order; a refusal
    /// is the fallback even after the embed said it was in.
    @Test func thePostShowsOnlyWhenTheDocumentAgrees() throws {
        var video = try page("https://www.facebook.com/watch/?v=10153231379946729")
        video.note(.frameLoad(ms: 300))
        #expect(video.phase == .loading, "waits for the document")
        video.noteDocument(showsPost: true)
        #expect(video.phase == .shown)

        var early = try page("https://www.facebook.com/watch/?v=10153231379946729")
        early.noteDocument(showsPost: true)
        #expect(early.phase == .loading, "waits for the embed")
        early.note(.frameLoad(ms: 300))
        #expect(early.phase == .shown)

        var gone = try page("https://www.threads.com/@mosseri/post/C8QWTWWxKQH")
        gone.note(.frameLoad(ms: 300))
        gone.note(.measure(height: 240, ms: 400))
        // The measure wait ends while the document is still read: not a fallback by itself.
        gone.noteMeasureWaitEnded()
        #expect(gone.phase == .loading)
        gone.noteDocument(showsPost: false)
        #expect(gone.phase == .unavailable)
    }

    /// Facebook's landscape video keeps 16:9 at full width on Plain's ground; a reel fills the
    /// frame as a player does.
    @Test func aFacebookVideoKeepsItsShape() throws {
        let video = EmbedHostPage(try link("https://www.facebook.com/watch/?v=10153231379946729"))
        #expect(!video.fillsFrame)
        let html = video.html(dark: true, framed: true)
        #expect(html.contains("aspect-ratio:1.7778;width:min(100vw,calc(100vh * 1.7778))") && !html.contains("height:100vh"))
        #expect(html.contains("background:transparent"))
        let reel = EmbedHostPage(try link("https://www.facebook.com/reel/1234567890123456/"))
        #expect(reel.fillsFrame && reel.html(dark: true, framed: true).contains("height:100vh"))
    }
}
