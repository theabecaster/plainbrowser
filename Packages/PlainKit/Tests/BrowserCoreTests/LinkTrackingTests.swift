import BrowserCore
import Foundation
import Testing

/// Link tracking parameters (docs/decisions.md, "Link tracking parameters").
@Suite struct LinkTrackingTests {
    private func clean(_ string: String, _ use: LinkTracking.Use = .sharing) -> String {
        LinkTracking.cleaned(URL(string: string)!, for: use).absoluteString
    }

    @Test func sharingRemovesClickIdsCampaignTagsAndKeepsTheRest() {
        #expect(clean("https://example.com/a?id=7&utm_source=news&utm_medium=email&fbclid=AbC") == "https://example.com/a?id=7")
        #expect(clean("https://example.com/?gclid=1&q=plain+browser&mc_cid=2&mc_eid=3#top") == "https://example.com/?q=plain+browser#top")
        // Every tracked name: nothing left, and no bare "?".
        #expect(clean("https://example.com/path?utm_campaign=x&msclkid=y") == "https://example.com/path")
        #expect(clean("https://example.com/path?utm_campaign=x#frag") == "https://example.com/path#frag")
    }

    @Test func navigationRemovesOnlyClickIds() {
        let url = "https://shop.example/item?utm_source=ad&gclid=Cj0K&color=red"
        #expect(clean(url, .navigation) == "https://shop.example/item?utm_source=ad&color=red")
        #expect(clean("https://example.com/?utm_source=x", .navigation) == "https://example.com/?utm_source=x")
    }

    @Test func untouchedAddressesComeBackAsTheyWere() {
        for string in [
            "https://example.com/", "https://example.com/?q=a%20b&x=%2F", "https://example.com/?utm=1&utm_=2",
            "https://example.com/?&&", "http://localhost:8080/?id=1", "mailto:a@b.c?subject=utm_source",
            "https://example.com/#utm_source=x", "file:///tmp/a?fbclid=1",
        ] {
            let url = URL(string: string)!
            #expect(LinkTracking.cleaned(url, for: .sharing) == url, "\(string)")
        }
    }

    @Test func otherParametersKeepTheirExactEncodingAndOrder() {
        #expect(clean("https://example.com/s?q=%E2%9C%93+ok&fbclid=1&b=a%26b&a=") == "https://example.com/s?q=%E2%9C%93+ok&b=a%26b&a=")
    }

    @Test func namesMatchWhateverTheirCaseOrEncoding() {
        #expect(clean("https://example.com/?UTM_Source=x&FBCLID=1&hsCtaTracking=2&keep=1") == "https://example.com/?keep=1")
        #expect(clean("https://example.com/?utm%5Fsource=x&keep=1") == "https://example.com/?keep=1")
    }

    @Test func shareIdsGoOnlyOnTheirOwnSites() {
        #expect(clean("https://youtu.be/dQw4w9WgXcQ?si=abc&t=42") == "https://youtu.be/dQw4w9WgXcQ?t=42")
        #expect(clean("https://www.youtube.com/watch?v=1&si=abc") == "https://www.youtube.com/watch?v=1")
        #expect(clean("https://m.youtube.com/watch?v=1&si=abc") == "https://m.youtube.com/watch?v=1")
        #expect(clean("https://open.spotify.com/track/1?si=abc") == "https://open.spotify.com/track/1")
        #expect(clean("https://www.instagram.com/reel/x/?igsh=abc") == "https://www.instagram.com/reel/x/")
        // `si` is any site's own name elsewhere.
        #expect(clean("https://example.com/?si=abc") == "https://example.com/?si=abc")
        // And never on a navigation.
        #expect(clean("https://youtu.be/x?si=abc", .navigation) == "https://youtu.be/x?si=abc")
    }

    @Test func marketoTokensStay() {
        // Marketo's unsubscribe and preference pages need `mkt_tok`.
        #expect(clean("https://go.example.com/index.php/email/emailWebview?mkt_tok=abc") == "https://go.example.com/index.php/email/emailWebview?mkt_tok=abc")
    }

    @Test func isTrackedSaysWhetherAnythingWouldGo() {
        #expect(LinkTracking.isTracked(URL(string: "https://a.example/?fbclid=1")!, for: .navigation))
        #expect(!LinkTracking.isTracked(URL(string: "https://a.example/?utm_source=1")!, for: .navigation))
        #expect(LinkTracking.isTracked(URL(string: "https://a.example/?utm_source=1")!, for: .sharing))
    }
}
