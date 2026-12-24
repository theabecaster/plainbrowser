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

    @Test func navigationRemovesOnlyAdClickIds() {
        let url = "https://shop.example/item?utm_source=ad&gclid=Cj0K&color=red"
        #expect(clean(url, .navigation) == "https://shop.example/item?utm_source=ad&color=red")
        #expect(clean("https://example.com/?utm_source=x", .navigation) == "https://example.com/?utm_source=x")
        // Unsubscribe and preference pages, and deep links, load with their identifiers.
        for page in [
            "https://hs-123.hubspot.com/hs/manage-preferences/unsubscribe-all?_hsenc=p2A&_hsmi=987",
            "https://example.us1.list-manage.com/unsubscribe?u=abc&id=def&mc_eid=123",
            "https://unsubscribe.mailerlite.com/unsubscribe/1?ml_subscriber=4&ml_subscriber_hash=de",
            "https://example.app.link/route?_branch_match_id=123",
        ] {
            #expect(clean(page, .navigation) == page)
        }
        // Shared, they go: they would name the person to everyone who opens the link.
        #expect(clean("https://example.us1.list-manage.com/unsubscribe?u=abc&mc_eid=123") == "https://example.us1.list-manage.com/unsubscribe?u=abc")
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

    /// Names match exactly as the lists write them (decoded): a site's own `GCLID` stays.
    @Test func namesMatchExactlyAsListed() {
        #expect(clean("https://example.com/?UTM_Source=x&FBCLID=1&hsCtaTracking=2&keep=1") == "https://example.com/?UTM_Source=x&FBCLID=1&keep=1")
        #expect(clean("https://example.com/?GCLID=1&gclid=2", .navigation) == "https://example.com/?GCLID=1")
        #expect(clean("https://example.com/?utm%5Fsource=x&keep=1") == "https://example.com/?keep=1")
    }

    /// Only Google Analytics' own `utm_` names: a map's `utm_zone` is a place, not a campaign.
    @Test func onlyTheListedCampaignNamesGo() {
        #expect(clean("https://maps.example.com/convert?utm_zone=18N&utm_easting=585628&utm_source=x") == "https://maps.example.com/convert?utm_zone=18N&utm_easting=585628")
        #expect(clean("https://example.com/?utm_social-type=x&utm_id=1&utm_reader=2") == "https://example.com/")
    }

    /// A signed address is never changed: its signature covers the query as written.
    @Test func signedAddressesStayWhole() {
        for signed in [
            "https://example.test/download?file=report&gclid=abc&signature=S",
            "https://bucket.s3.amazonaws.com/f.pdf?X-Amz-Algorithm=A&fbclid=abc&X-Amz-Signature=dead",
            "https://storage.googleapis.com/b/f?utm_source=app&X-Goog-Signature=beef",
            "https://api.example.com/cb?oauth_signature=x&fbclid=1",
            "https://d1.cloudfront.net/f?Expires=1&Signature=s&Key-Pair-Id=k&utm_source=x",
            "https://example.blob.core.windows.net/c/f?sv=1&sig=abc&utm_source=x",
            "https://example.com/reset?token=abc&utm_source=mail",
        ] {
            #expect(clean(signed) == signed, "\(signed)")
            #expect(clean(signed, .navigation) == signed, "\(signed)")
        }
    }

    /// A relative address is left whole; a host's trailing dot is the same site.
    @Test func relativeAddressesAndTrailingDots() {
        let relative = URL(string: "/watch?v=1&fbclid=abc", relativeTo: URL(string: "https://example.com")!)!
        #expect(LinkTracking.cleaned(relative, for: .navigation) == relative)
        #expect(clean("https://youtube.com./watch?v=1&si=abc") == "https://youtube.com./watch?v=1")
        #expect(clean("https://example.com/?&fbclid=1") == "https://example.com/")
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
