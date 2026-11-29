@testable import BrowserCore
import Foundation
import Testing

@Suite struct ChatKeyTests {
    // MARK: Hash

    /// The contract's vector: SHA-256 of the 14 bytes `example.com\n/a`.
    @Test func hashVector() {
        #expect(ChatKey.urlHash(site: "example.com", pathKey: "/a") == "f7de61da927c03ffdf32302aa05056f2b23461a90e54ba8c45e967e6e1700727")
        #expect(ChatKey.urlHash(site: "example.com", pathKey: "") == "391196688aa55d3321deffa736f8d103b4813470952b748e9c2c9deb17fa60f5")
    }

    /// The hashes are made with the keys, off the main thread, and stored.
    @Test func keysCarryTheirHashes() async throws {
        let keys = try #require(await ChatKey.keys(for: url("https://www.example.com/a/")))
        #expect(keys.pathKey == "/a")
        #expect(keys.pageHash == "f7de61da927c03ffdf32302aa05056f2b23461a90e54ba8c45e967e6e1700727")
        #expect(keys.siteHash == "391196688aa55d3321deffa736f8d103b4813470952b748e9c2c9deb17fa60f5")
        let siteOnly = try #require(await ChatKey.keys(for: url("https://example.com/")))
        #expect(siteOnly.pageHash == nil)
        #expect(siteOnly.siteHash == keys.siteHash)
    }

    // MARK: Site key

    @Test(arguments: [
        // Registrable domain, from the Public Suffix List; never a path.
        ("https://www.nytimes.com/2026/11/29/story", "nytimes.com"),
        ("https://news.bbc.co.uk/x", "bbc.co.uk"),
        ("http://EXAMPLE.com/x", "example.com"),
        ("https://example.com./x", "example.com"),
        ("https://github.com/apple/swift/issues/5", "github.com"),
        ("https://www.youtube.com/@mkbhd/videos", "youtube.com"),
        ("https://www.reddit.com/r/swift/comments/abc/title/", "reddit.com"),
        ("https://medium.com/@alice/a-post", "medium.com"),
        // The private section: each GitHub Pages user is a site.
        ("https://alice.github.io/x", "alice.github.io"),
        ("https://bob.github.io/x", "bob.github.io"),
        // A host that is itself a listed public suffix is its own site.
        ("https://github.io/x", "github.io"),
        // Hosted platforms outside the list: each subdomain is a site.
        ("https://alice.substack.com/p/post", "alice.substack.com"),
        ("https://www.substack.com/x", "substack.com"),
        ("https://x.alice.substack.com/p/post", "alice.substack.com"),
        ("https://alice.medium.com/post", "alice.medium.com"),
        ("https://alice.wordpress.com/2026/post", "alice.wordpress.com"),
        ("https://alice.tumblr.com/post/1", "alice.tumblr.com"),
        // Hacker News is its own site, not Y Combinator's.
        ("https://news.ycombinator.com/item?id=42", "news.ycombinator.com"),
        // Same-site labels are stripped only above the site's own host.
        ("https://m.github.io/story", "m.github.io"),
        ("https://mobile.wordpress.com/story", "mobile.wordpress.com"),
        ("https://www.co.uk/story", "www.co.uk"),
        ("https://www.alice.substack.com/p/post", "alice.substack.com"),
        ("https://m.alice.github.io/story", "alice.github.io"),
        // Mobile, AMP and alias hosts.
        ("https://m.youtube.com/watch?v=abc", "youtube.com"),
        ("https://mobile.twitter.com/alice/status/1", "x.com"),
        ("https://old.reddit.com/r/swift/comments/abc", "reddit.com"),
        ("https://amp.theguardian.com/world/story", "theguardian.com"),
        ("https://www.google.com/amp/s/www.bbc.co.uk/news/story", "bbc.co.uk"),
        ("https://www-bbc-co-uk.cdn.ampproject.org/c/s/www.bbc.co.uk/news/story", "bbc.co.uk"),
        ("https://youtu.be/abc", "youtube.com"),
        // Internationalised hosts, in punycode.
        ("https://bücher.de/x", "xn--bcher-kva.de"),
        ("https://www.食狮.公司.cn/x", "xn--85x722f.xn--55qx5d.cn"),
        ("https://xn--bcher-kva.de/x", "xn--bcher-kva.de"),
        ("https://www.xn--bcherbestellung-online-xyz12.de/x", "xn--bcherbestellung-online-xyz12.de"),
        // A production site on a preview platform.
        ("https://myapp.vercel.app/x", "myapp.vercel.app"),
        // Readable tenant names pass the stricter host-label rule (review 3, item 2).
        ("https://my-blog-2024.github.io/report", "my-blog-2024.github.io"),
        ("https://rust-lang.github.io/report", "rust-lang.github.io"),
        ("https://web3-guide.github.io/report", "web3-guide.github.io"),
        // A wildcard suffix's own label, readable, under a further label.
        ("https://shop.myservice.run.app/report", "shop.myservice.run.app"),
    ])
    func site(address: String, site: String) async throws {
        let keys = try #require(await ChatKey.keys(for: url(address)))
        #expect(keys.site == site)
        #expect(matchesSiteContract(keys.site))
    }

    // MARK: Page key

    @Test(arguments: [
        // http and https, default ports, `www.`, `m.` and `mobile.` are one page.
        ("https://example.com/a", "/a"),
        ("http://example.com/a", "/a"),
        ("https://example.com:443/a", "/a"),
        ("http://example.com:80/a", "/a"),
        ("https://www.example.com/a", "/a"),
        ("https://m.example.com/a", "/a"),
        ("https://mobile.example.com/a", "/a"),
        ("https://www.m.example.com/a", "/a"),
        // Trailing slashes, fragments, and every parameter but identity ones dropped.
        ("https://example.com/a/", "/a"),
        ("https://example.com/a//", "/a"),
        ("https://example.com/a#section-2", "/a"),
        ("https://example.com/a?utm_source=x&fbclid=y&gclid=z&ref=home", "/a"),
        ("https://example.com/a?page=2&sort=new", "/a"),
        ("https://example.com/story?amp=1", "/story"),
        // A site's own `/amp` ending is a page of its own (review 2, B6).
        ("https://example.com/story/amp", "/story/amp"),
        ("https://github.com/topics/amp", "/topics/amp"),
        ("https://github.com/topics", "/topics"),
        // AMP hosts and caches map back to the article.
        ("https://amp.example.com/story", "/story"),
        ("https://www.google.com/amp/s/www.example.com/story", "/story"),
        // Hash routes are pages; their identity parameters stay (B4).
        ("https://example.com/app#/photos/summer-trip", "/app#/photos/summer-trip"),
        ("https://example.com/#!/post/1", "/#!/post/1"),
        ("https://example.com/app#/", "/app"),
        ("https://example.com/app#/photos?view=grid", "/app#/photos"),
        ("https://example.com/app#/article?id=42", "/app#/article?id=42"),
        ("https://example.com/app#/article?id=43", "/app#/article?id=43"),
        // Identity parameters, per site and common ones, in name order (B4).
        ("https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42s&si=track", "/watch?v=dQw4w9WgXcQ"),
        ("https://m.youtube.com/watch?feature=share&v=dQw4w9WgXcQ", "/watch?v=dQw4w9WgXcQ"),
        ("https://www.youtube.com/watch?v=dQw4w9WgXcQ&list=PLx0sYbCqOb8TBPRdmBHs5Iftvv9TPboYG&index=3&pp=ygU", "/watch?v=dQw4w9WgXcQ"),
        ("https://youtu.be/dQw4w9WgXcQ?si=track", "/watch?v=dQw4w9WgXcQ"),
        ("https://news.ycombinator.com/item?id=42", "/item?id=42"),
        ("https://news.ycombinator.com/item?id=42&p=2", "/item?id=42"),
        ("https://play.google.com/store/apps/details?id=com.example.app&hl=en", "//play.google.com/store/apps/details?id=com.example.app"),
        ("https://example.com/item?id=42", "/item?id=42"),
        ("https://example.com/?p=123", "/?p=123"),
        ("https://example.com/read?story=9&article=2", "/read?article=2&story=9"),
        ("https://en.wikipedia.org/w/index.php?title=Earth", "//en.wikipedia.org/w/index.php?title=Earth"),
        ("https://en.wikipedia.org/w/index.php?title=Mars", "//en.wikipedia.org/w/index.php?title=Mars"),
        ("https://www.phpbb.com/community/viewtopic.php?t=2158221", "/community/viewtopic.php?t=2158221"),
        ("https://www.phpbb.com/community/viewtopic.php?t=2158222", "/community/viewtopic.php?t=2158222"),
        ("https://www.phpbb.com/community/viewtopic.php?t=2158221&utm_source=x", "/community/viewtopic.php?t=2158221"),
        ("https://x.com/alice/status/1234567890123456789?s=20&t=AbCdEfGhIjKlMnOpQrStUv", "/alice/status/1234567890123456789"),
        // YouTube's parameters by route (review 3, item 3): a playlist is its `list`; a video in
        // a playlist is its `v` alone.
        ("https://www.youtube.com/playlist?list=PLx0sYbCqOb8TBPRdmBHs5Iftvv9TPboYG", "/playlist?list=PLx0sYbCqOb8TBPRdmBHs5Iftvv9TPboYG"),
        ("https://www.youtube.com/playlist?list=PL590L5WQmH8fJ54F369BLDSqIwcs-TCfs&si=abc", "/playlist?list=PL590L5WQmH8fJ54F369BLDSqIwcs-TCfs"),
        ("https://www.youtube.com/watch?v=dQw4w9WgXcQ&list=PLx0sYbCqOb8TBPRdmBHs5Iftvv9TPboYG", "/watch?v=dQw4w9WgXcQ"),
        // Amazon and Stack Exchange forms (item 4).
        ("https://www.amazon.com/Apple-iPhone-15-128GB-Black/dp/B0CHX1W1XY", "/dp/B0CHX1W1XY"),
        ("https://www.amazon.com/gp/product/B0CHX1W1XY", "/dp/B0CHX1W1XY"),
        ("https://www.amazon.com/dp/B0CHX1W1XY/ref=sr_1_3", "/dp/B0CHX1W1XY"),
        ("https://www.amazon.co.uk/Some-Book/dp/0141036141/ref=x", "/dp/0141036141"),
        ("https://stackoverflow.com/questions/12345/how-do-i-reset-a-git-branch", "/questions/12345"),
        ("https://stackoverflow.com/questions/12345", "/questions/12345"),
        ("https://stackoverflow.com/q/12345/111", "/questions/12345"),
        ("https://stackoverflow.com/questions/12345/how-do-i-reset-a-git-branch/67890", "/a/67890"),
        ("https://stackoverflow.com/a/67890/111", "/a/67890"),
        ("https://stackoverflow.com/questions/tagged/swift", "/questions/tagged/swift"),
        ("https://unix.stackexchange.com/questions/12345/some-title", "//unix.stackexchange.com/questions/12345"),
        // Slugs the stricter token rules keep (item 2).
        ("https://example.com/p/how-to-do-it", "/p/how-to-do-it"),
        ("https://example.com/p/how-to-do-it-on-a-mac-in-a-day", "/p/how-to-do-it-on-a-mac-in-a-day"),
        ("https://example.com/p/iphone-15-pro-max", "/p/iphone-15-pro-max"),
        ("https://example.com/p/v2-0-1", "/p/v2-0-1"),
        ("https://example.com/2024-11-06/facade-and-decade", "/2024-11-06/facade-and-decade"),
        ("https://example.com/p/hello-world-a1b2c3d4e5f", "/p/hello-world-a1b2c3d4e5f"),
        // Other addresses of one page (B7).
        ("https://www.youtube.com/embed/dQw4w9WgXcQ", "/watch?v=dQw4w9WgXcQ"),
        ("https://www.youtube.com/embed/dQw4w9WgXcQ?start=30", "/watch?v=dQw4w9WgXcQ"),
        ("https://www.youtube.com/shorts/dQw4w9WgXcQ", "/watch?v=dQw4w9WgXcQ"),
        ("https://www.reddit.com/r/swift/comments/1h2abcd/using_swift_on_linux/", "/r/swift/comments/1h2abcd"),
        ("https://www.reddit.com/r/swift/comments/1h2abcd/", "/r/swift/comments/1h2abcd"),
        ("https://www.reddit.com/r/swift/comments/1h2abcd/using_swift_on_linux/kx9yz12/", "/r/swift/comments/1h2abcd/comment/kx9yz12"),
        ("https://www.reddit.com/r/swift/comments/1h2abcd/comment/kx9yz12/", "/r/swift/comments/1h2abcd/comment/kx9yz12"),
        // A page on a subdomain keeps its host, so two subdomains' `/intro` are two pages.
        ("https://docs.example.com/intro", "//docs.example.com/intro"),
        ("https://blog.example.com/intro", "//blog.example.com/intro"),
        ("https://docs.example.com/", "//docs.example.com"),
        // Percent-encoding in one form: unreserved decoded, others in capital hex, Unicode NFC.
        ("https://example.com/%7Euser/a%2db", "/~user/a-b"),
        ("https://example.com/a%2fb", "/a%2Fb"),
        ("https://example.com/caf%C3%A9", "/caf%C3%A9"),
        ("https://example.com/café", "/caf%C3%A9"),
        ("https://example.com/cafe%CC%81", "/caf%C3%A9"),
        ("https://example.com/%e4%b8%ad%e6%96%87", "/%E4%B8%AD%E6%96%87"),
        ("https://example.com/中文", "/%E4%B8%AD%E6%96%87"),
        ("https://example.com/100%25", "/100%25"),
        ("https://example.com/a%20b", "/a%20b"),
        ("https://example.com/%FF", "/%FF"),
        // Case in a path is kept: servers treat it as different.
        ("https://example.com/Wiki/Swift", "/Wiki/Swift"),
    ])
    func pathKey(address: String, pathKey: String) async throws {
        let keys = try #require(await ChatKey.keys(for: url(address)))
        #expect(keys.pathKey == pathKey)
        #expect(keys.eligibility == .siteAndPage)
    }

    /// Every spelling of one article gives one page hash.
    @Test func spellingsOfOnePageShareAHash() async throws {
        let spellings = [
            "https://www.example.com/story", "http://example.com/story/", "https://m.example.com/story?utm_source=x",
            "https://amp.example.com/story", "https://www.google.com/amp/s/example.com/story", "https://EXAMPLE.com:443/story#comments",
            "https://example.com/story?amp=1",
        ]
        var hashes = Set<String>()
        for spelling in spellings {
            hashes.insert(try #require(await ChatKey.keys(for: url(spelling))?.pageHash))
        }
        #expect(hashes == [ChatKey.urlHash(site: "example.com", pathKey: "/story")])
    }

    // MARK: Front page

    @Test(arguments: [
        "https://example.com", "https://example.com/", "https://www.example.com/?utm_source=x", "https://example.com/#top",
        "https://alice.substack.com/", "https://news.ycombinator.com/", "https://github.com/",
    ])
    func frontPageIsTheSiteThread(address: String) async throws {
        let keys = try #require(await ChatKey.keys(for: url(address)))
        #expect(keys.pathKey == nil)
        #expect(keys.pageHash == nil)
        #expect(keys.eligibility == .siteOnly(.siteHome))
    }

    // MARK: Canonical

    @Test func canonicalOnTheSameSiteNamesThePage() async throws {
        let keys = try #require(await ChatKey.keys(
            for: url("https://example.com/story-12345?share=abc"), canonical: url("https://www.example.com/2026/story/")
        ))
        #expect(keys.pathKey == "/2026/story")
    }

    @Test func canonicalOnAnotherSubdomainOfTheSiteKeepsItsHost() async throws {
        let keys = try #require(await ChatKey.keys(for: url("https://example.com/a"), canonical: url("https://news.example.com/a")))
        #expect(keys.pathKey == "//news.example.com/a")
    }

    /// A subdomain's front page is still a front page.
    @Test func canonicalFrontOfASubdomainIsIgnored() async throws {
        let keys = try #require(await ChatKey.keys(for: url("https://docs.example.com/article"), canonical: url("https://docs.example.com/")))
        #expect(keys.pathKey == "//docs.example.com/article")
    }

    /// A stripped label never makes a parent site the same site.
    @Test func canonicalOnTheParentOfATenantIsIgnored() async throws {
        let keys = try #require(await ChatKey.keys(for: url("https://m.github.io/story"), canonical: url("https://github.io/other")))
        #expect(keys.site == "m.github.io")
        #expect(keys.pathKey == "/story")
    }

    /// A canonical maps a site's own AMP copy back, which the rules no longer guess.
    @Test func canonicalMapsAnAMPPageBack() async throws {
        let keys = try #require(await ChatKey.keys(for: url("https://example.com/story/amp"), canonical: url("https://example.com/story")))
        #expect(keys.pathKey == "/story")
    }

    @Test(arguments: [
        // Another site: a syndicated copy does not take the original's thread.
        ("https://example.com/story", "https://other.com/story"),
        // The front page for a deeper page: a broken template's canonical.
        ("https://example.com/story", "https://example.com/"),
        // Not a web page, or a page that may not have a thread.
        ("https://example.com/story", "ftp://example.com/story"),
        ("https://example.com/story", "https://example.com/login"),
        ("https://example.com/story", "https://example.com/story?token=abc"),
        ("https://example.com/story", "https://docs.google.com/story"),
    ])
    func canonicalIgnored(address: String, canonical: String) async throws {
        let keys = try #require(await ChatKey.keys(for: url(address), canonical: url(canonical)))
        #expect(keys.pathKey == "/story")
    }

    /// A canonical cannot give a page thread to an address that may not have one.
    @Test func canonicalDoesNotOverrideSiteOnly() async throws {
        let keys = try #require(await ChatKey.keys(for: url("https://example.com/s?token=abc"), canonical: url("https://example.com/story")))
        #expect(keys.pathKey == nil)
    }

    // MARK: No thread at all

    @Test(arguments: [
        ("ftp://example.com/a", ChatNoThreadReason.notWeb),
        ("file:///Users/a/page.html", .notWeb),
        ("about:blank", .notWeb),
        ("data:text/html,hi", .notWeb),
        ("plainbrowser://t/abc", .notWeb),
        ("https://user:pw@example.com/a", .credentials),
        ("https://user@example.com/a", .credentials),
        ("https://192.168.1.1/admin", .ipAddress),
        ("https://10.0.0.2/a", .ipAddress),
        ("https://8.8.8.8/a", .ipAddress),
        ("http://127.0.0.1/a", .ipAddress),
        ("http://0x7f.1/a", .ipAddress),
        ("http://[::1]/a", .ipAddress),
        ("http://[fe80::1]/a", .ipAddress),
        ("http://[2001:db8::1]/a", .ipAddress),
        ("http://localhost/a", .localNetwork),
        ("http://app.localhost/a", .localNetwork),
        ("http://printer.local/a", .localNetwork),
        ("http://router.lan/a", .localNetwork),
        ("https://wiki.corp.internal/a", .localNetwork),
        ("http://nas.home.arpa/a", .localNetwork),
        ("https://macdesk.tail1234.ts.net/a", .localNetwork),
        ("https://site.test/a", .localNetwork),
        ("http://intranet/a", .singleLabel),
        ("http://COM/a", .singleLabel),
        ("https://example.com:8443/a", .port),
        ("http://example.com:443/a", .port),
        ("https://example.com:80/a", .port),
        ("https://exa_mple.com/a", .invalidHost),
        ("https://example..com/a", .invalidHost),
        ("https://.example.com/a", .invalidHost),
        // An unlisted suffix is a private DNS zone (review 2, B2).
        ("http://payroll.corp/report", .unlistedSuffix),
        ("https://wiki.acme.intranet/a", .unlistedSuffix),
        ("https://git.example.notatld/a", .unlistedSuffix),
        // Tunnels, workspaces and previews (B2).
        ("https://a3f9c0e1b2d4f6a8.ngrok-free.app/report", .tunnelHost),
        ("https://happy-otter.ngrok.io/a", .tunnelHost),
        ("https://words-here.trycloudflare.com/a", .tunnelHost),
        ("https://alice-repo-abc123.github.dev/a", .tunnelHost),
        ("https://myapp-git-feature-x-team.vercel.app/", .tunnelHost),
        ("https://deploy-preview-42--mysite.netlify.app/", .tunnelHost),
        // A token for the label that names the site (B2).
        ("https://a3f9c0e1b2d4f6a8c0e2.github.io/x", .opaqueSite),
        ("https://qmzprtwxybncvjkhlfdsgahu.substack.com/p/x", .opaqueSite),
        // Wildcard suffix labels (review 3, item 1): a host that is only `*.run.app`'s expansion,
        // and a token swallowed into the suffix under a further label.
        ("https://a3f9c0e1b2d4f6a8.run.app/report", .opaqueSite),
        ("https://app.a3f9c0e1b2d4f6a8.run.app/report", .opaqueSite),
        ("https://myservice.run.app/report", .opaqueSite),
        // A tenant label made of a token's chunks (item 2), and hex with a digit.
        ("https://a3f9-bec-d2c8-efa.github.io/report", .opaqueSite),
        ("https://a3f9c0e1.github.io/report", .opaqueSite),
        ("https://abc123def456.substack.com/p/x", .opaqueSite),
        // An AMP copy of an address that may not have a thread.
        ("https://www.google.com/amp/s/localhost/a", .localNetwork),
        // The original address is checked before it is rewritten.
        ("https://user:pw@youtu.be:8443/abc", .credentials),
        ("https://youtu.be:8443/abc", .port),
        ("https://user:pw@www.google.com/amp/s/example.com/story", .credentials),
        // A host too long to read.
        ("https://" + String(repeating: "a", count: 300) + ".com/a", .invalidHost),
    ])
    func noThread(address: String, reason: ChatNoThreadReason) async {
        let address = url(address)
        #expect(await ChatKey.eligibility(of: address) == .none(reason))
        #expect(await ChatKey.keys(for: address) == nil)
    }

    /// Strings `URL` takes but that have no host get no chat. Each must build, so the test can
    /// never pass without checking anything.
    @Test(arguments: ["https:///a", "http:a", "https:?q=1"])
    func hostlessAddressesHaveNoThread(address: String) async throws {
        let address = try #require(URL(string: address))
        #expect(await !ChatKey.eligibility(of: address).allowsSiteThread)
        #expect(await ChatKey.keys(for: address) == nil)
    }

    /// The main thread's gate reads only the facts and the scheme.
    @Test func quickRefusal() {
        #expect(ChatKey.quickRefusal(for: url("https://example.com/a")) == nil)
        #expect(ChatKey.quickRefusal(for: url("http://localhost/a")) == nil)
        #expect(ChatKey.quickRefusal(for: url("about:blank")) == .notWeb)
        #expect(ChatKey.quickRefusal(for: url("file:///a")) == .notWeb)
        #expect(ChatKey.quickRefusal(for: url("https://example.com/a"), facts: ChatPageFacts(isPrivate: true)) == .privateTab)
        #expect(ChatKey.quickRefusal(for: url("about:blank"), facts: ChatPageFacts(siteOptedOut: true)) == .siteOptedOut)
    }

    @Test func callerFactsRuleChatOut() async {
        let page = url("https://example.com/story")
        #expect(await ChatKey.eligibility(of: page, facts: ChatPageFacts(isPrivate: true)) == .none(.privateTab))
        #expect(await ChatKey.eligibility(of: page, facts: ChatPageFacts(siteOptedOut: true)) == .none(.siteOptedOut))
        // A private tab wins over everything else, so its reason is the one reported.
        #expect(await ChatKey.eligibility(of: url("http://localhost/"), facts: ChatPageFacts(isPrivate: true)) == .none(.privateTab))
        #expect(await ChatKey.keys(for: page, facts: ChatPageFacts(isPrivate: true)) == nil)
        #expect(await ChatKey.keys(for: page, facts: ChatPageFacts(siteOptedOut: true)) == nil)
    }

    // MARK: Site thread only

    @Test(arguments: [
        // Private first segments, after an optional locale.
        ("https://example.com/login", ChatSiteOnlyReason.privatePath),
        ("https://example.com/Account/Orders/123", .privatePath),
        ("https://example.com/en/account/orders", .privatePath),
        ("https://example.com/en-US/settings", .privatePath),
        ("https://example.com/wp-login.php", .privatePath),
        ("https://example.com/wp-admin/edit.php", .privatePath),
        ("https://mail.example.com/mail/u/0/", .privatePath),
        ("https://example.com/checkout/step-2", .privatePath),
        ("https://www.reddit.com/message/inbox", .privatePath),
        ("https://example.com/app#/settings", .privatePath),
        ("https://example.com/reset-password/abcdef", .privatePath),
        ("https://example.com/forgot-password", .privatePath),
        ("https://example.com/signIn", .privatePath),
        ("https://example.com/admin;session=abc/report", .privatePath),
        ("https://example.com/account%2Forders/123", .privatePath),
        ("https://example.com/%5Cadmin/x", .privatePath),
        ("https://example.com/dl/abc", .shareLink),
        // B3: a compound private first segment of any length.
        ("https://example.com/reset-your-account-password/abcdef", .privatePath),
        // B8: personal lists.
        ("https://www.youtube.com/feed/history", .privatePath),
        ("https://example.com/notifications", .privatePath),
        ("https://example.com/wishlist/3", .privatePath),
        ("https://www.amazon.com/your-orders/orders", .privatePath),
        // Search results, including B8's parameters.
        ("https://www.google.com/search?q=swift", .searchResults),
        ("https://www.youtube.com/results?search_query=swift", .searchResults),
        ("https://example.com/shop?q=shoes", .searchResults),
        ("https://www.amazon.com/s?k=medical+test", .searchResults),
        ("https://example.com/products?keyword=shoes", .searchResults),
        ("https://example.com/products?keywords=shoes", .searchResults),
        ("https://example.com/glossary?term=x", .searchResults),
        ("https://example.com/?s=bread", .searchResults),
        ("https://example.com/app#/search?q=medical", .searchResults),
        // Share routes and known share-link hosts (B3).
        ("https://example.com/s/QmZpRtWxYbNcVjKhLfDsGaHu!", .shareLink),
        ("https://example.com/s/correct-horse-battery-staple", .shareLink),
        ("https://example.com/s/12345678901234567890", .shareLink),
        ("https://example.com/share/f47ac10b-58cc-4372-a567-0e02b2c3d479", .shareLink),
        ("https://example.com/invite/abc123", .shareLink),
        ("https://example.com/join/abc", .shareLink),
        ("https://example.com/verify-email/abc", .shareLink),
        ("https://example.com/unsubscribe?email=a@b.com", .shareLink),
        ("https://docs.google.com/document/d/1BxiMVs0XRA5nFMdKvBdBZjgmUUqptlbs74OgvE2upms/edit", .shareLink),
        ("https://drive.google.com/file/d/abc/view", .shareLink),
        ("https://www.dropbox.com/scl/fi/abc/notes.pdf", .shareLink),
        ("https://us02web.zoom.us/j/12345678901", .shareLink),
        ("https://meet.google.com/abc-defg-hij", .shareLink),
        ("https://www.figma.com/design/abc/Plain", .shareLink),
        ("https://www.notion.so/My-Page-abc", .shareLink),
        ("https://www.icloud.com/iclouddrive/abc", .shareLink),
        ("https://contoso.sharepoint.com/sites/team/doc", .shareLink),
        ("https://1drv.ms/w/s!abc", .shareLink),
        ("https://discord.gg/abcdef", .shareLink),
        ("https://www.google.com/amp/s/docs.google.com/document/d/abc", .shareLink),
        // Secret parameters: names, values, hash routes, matrix parameters, fragments.
        ("https://example.com/a?token=abc", .secretParameter),
        ("https://example.com/a?access_token=abc", .secretParameter),
        ("https://example.com/a?code=abc&state=xyz", .secretParameter),
        ("https://example.com/file?X-Amz-Signature=abc", .secretParameter),
        ("https://example.com/a?apiKey=abc", .secretParameter),
        ("https://example.com/a?APIKey=abc", .secretParameter),
        ("https://example.com/document?accesstoken=abc", .secretParameter),
        ("https://example.com/a?authorization=abc", .secretParameter),
        ("https://example.com/a?jwt=abc", .secretParameter),
        ("https://example.com/a?csrftoken=abc", .secretParameter),
        ("https://example.com/a?client_secret=abc", .secretParameter),
        ("https://example.com/a?sessionid=abc", .secretParameter),
        ("https://example.com/a?pwd=abc", .secretParameter),
        ("https://example.com/a?ref2=QmZpRtWxYbNcVjKhLfDsGaHu", .secretParameter),
        ("https://example.com/document?download=QmZpRtWxYbNcVjKhLfDsGaHu!", .secretParameter),
        ("https://example.com/a?u=f47ac10b-58cc-4372-a567-0e02b2c3d479", .secretParameter),
        ("https://example.com/app#/doc?token=abc", .secretParameter),
        ("https://example.com/page#access_token=abc&state=x", .secretParameter),
        ("https://example.com/report;session=abc", .secretParameter),
        ("https://youtu.be/abc?token=secret", .secretParameter),
        // Opaque segments: mixed, hex, UUID, base64url, mixed-case letters, punctuation (B1, B3).
        ("https://example.com/d/1BxiMVs0XRA5nFMdKvBdBZjgmUUqptlbs74OgvE2upms/edit", .secretSegment),
        ("https://example.com/files/f47ac10b-58cc-4372-a567-0e02b2c3d479", .secretSegment),
        ("https://example.com/p/a3f9c0e1b2d4f6a8c0e2b4d6", .secretSegment),
        ("https://example.com/p/a3f9c0e1-b2d4f6a8-c0e2b4d6", .secretSegment),
        ("https://example.com/p/QmZpRtWxYbNcVjKhLfDsGaHu", .secretSegment),
        ("https://example.com/p/QmZpRtWxYbNcVjKhLfDsGaHu!", .secretSegment),
        ("https://example.com/p/Qm_ZpRtWxYb-NcVjKhLfDsG", .secretSegment),
        ("https://example.com/p/qmzprtwxybncvjkhlfdsgahu", .secretSegment),
        ("https://github.com/alice/AbCd-EfGh-IjKl-MnOp/x", .secretSegment),
        ("https://example.com/i/eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0", .secretSegment),
        ("https://example.com/#!/doc/Zk3pQ9xLm2Rt7Vw1Yb5Nc8", .secretSegment),
        ("https://chat.example.com/AbCdEfGhIjKlMnOpQrStUv", .secretSegment),
        // Review 3, item 2: tokens split into short chunks, hex letters, a UUID with an extension,
        // in a path, a parameter value and a hash route.
        ("https://example.com/p/a3f9-bec-d2c8-efa", .secretSegment),
        ("https://example.com/document?download=a3f9-bec-d2c8-efa", .secretParameter),
        ("https://example.com/app#/doc/a3f9-bec-d2c8-efa", .secretSegment),
        ("https://example.com/p/Qm-Zp-Rt-Wx-Yb-Nc-Vj-Kh-Lf-Ds-Ga-Hu", .secretSegment),
        ("https://example.com/document?download=Qm-Zp-Rt-Wx-Yb-Nc-Vj-Kh-Lf-Ds-Ga-Hu", .secretParameter),
        ("https://example.com/app#/doc/Qm-Zp-Rt-Wx-Yb-Nc-Vj-Kh-Lf-Ds-Ga-Hu", .secretSegment),
        ("https://example.com/p/eacbafedcafeabedfeacbafedcafeabedf", .secretSegment),
        ("https://example.com/document?download=eacbafedcafeabedfeacbafedcafeabedf", .secretParameter),
        ("https://example.com/app#/doc/eacbafedcafeabedfeacbafedcafeabedf", .secretSegment),
        ("https://example.com/p/12345678-abcd-4abc-abcd-a1b2c3d4e5f6.pdf", .secretSegment),
        ("https://example.com/document?download=12345678-abcd-4abc-abcd-a1b2c3d4e5f6.pdf", .secretParameter),
        ("https://example.com/app#/doc/12345678-abcd-4abc-abcd-a1b2c3d4e5f6.pdf", .secretSegment),
        ("https://example.com/p/hello-a1b2c3d4e5f", .secretSegment),
        // A personal playlist's id is not a public one.
        ("https://www.youtube.com/playlist?list=LLx0sYbCqOb8TBPRdmBHs5Iftvv9TPboYG", .secretParameter),
        // A run of letters and digits as long as a token reads as one (a known false positive).
        ("https://example.com/p/verylongarticletitle2026", .secretSegment),
        // An opaque label above the site (B2).
        ("https://a3f9c0e1b2d4f6a8.example.com/report", .opaqueHost),
        // A script page whose identity cannot be told (B4).
        ("https://www.phpbb.com/community/viewtopic.php?f=64&t=2158221", .unclearIdentity),
        ("https://example.com/index.php?page=report&user=42", .unclearIdentity),
        ("https://en.wikipedia.org/w/index.php?title=Earth&action=edit", .unclearIdentity),
        // A real path starting with `//` would collide with a subdomain's key.
        ("https://example.com//docs.example.com/a", .ambiguousPath),
    ])
    func siteOnly(address: String, reason: ChatSiteOnlyReason) async throws {
        let address = url(address)
        #expect(await ChatKey.eligibility(of: address) == .siteOnly(reason))
        let keys = try #require(await ChatKey.keys(for: address))
        #expect(keys.pathKey == nil)
        #expect(keys.eligibility == .siteOnly(reason))
        #expect(matchesSiteContract(keys.site))
    }

    @Test func passwordFieldIsSiteOnly() async throws {
        let facts = ChatPageFacts(hasPasswordField: true)
        #expect(await ChatKey.eligibility(of: url("https://example.com/story"), facts: facts) == .siteOnly(.passwordField))
        let keys = try #require(await ChatKey.keys(for: url("https://example.com/story"), facts: facts))
        #expect(keys.site == "example.com")
        #expect(keys.pathKey == nil)
    }

    // MARK: Realistic addresses, both ways

    /// Public pages that must get a page thread: news, video, code hosting, forums,
    /// encyclopedias, documentation, shops and social posts. Two real shapes stay site only and
    /// are in `knownSiteOnlyPublicPages` instead.
    static let publicPages: [(String, String, String)] = [
        ("https://www.nytimes.com/2024/11/06/us/politics/trump-wins-election.html", "nytimes.com", "/2024/11/06/us/politics/trump-wins-election.html"),
        ("https://www.theguardian.com/technology/2024/sep/09/apple-iphone-16-launch", "theguardian.com", "/technology/2024/sep/09/apple-iphone-16-launch"),
        ("https://www.bbc.co.uk/news/articles/c4g0lexz9l2o", "bbc.co.uk", "/news/articles/c4g0lexz9l2o"),
        ("https://www.bbc.com/news/world-us-canada-67891234", "bbc.com", "/news/world-us-canada-67891234"),
        ("https://www.washingtonpost.com/technology/2026/11/28/ai-chips-export-rules/", "washingtonpost.com", "/technology/2026/11/28/ai-chips-export-rules"),
        ("https://www.reuters.com/world/europe/eu-leaders-meet-brussels-2026-11-28/", "reuters.com", "/world/europe/eu-leaders-meet-brussels-2026-11-28"),
        ("https://www.lemonde.fr/international/article/2026/11/28/la-france-et-l-europe_6400000_3210.html", "lemonde.fr", "/international/article/2026/11/28/la-france-et-l-europe_6400000_3210.html"),
        ("https://arstechnica.com/gadgets/2026/11/review-the-new-iphone/", "arstechnica.com", "/gadgets/2026/11/review-the-new-iphone"),
        ("https://www.theverge.com/2026/11/29/24312345/apple-iphone-duo-review", "theverge.com", "/2026/11/29/24312345/apple-iphone-duo-review"),
        ("https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42s", "youtube.com", "/watch?v=dQw4w9WgXcQ"),
        ("https://www.youtube.com/watch?v=dQw4w9WgXcQ&list=PLx0sYbCqOb8TBPRdmBHs5Iftvv9TPboYG&index=3", "youtube.com", "/watch?v=dQw4w9WgXcQ"),
        ("https://www.youtube.com/@mkbhd", "youtube.com", "/@mkbhd"),
        ("https://vimeo.com/76979871", "vimeo.com", "/76979871"),
        ("https://www.twitch.tv/videos/2012345678", "twitch.tv", "/videos/2012345678"),
        ("https://github.com/swiftlang/swift/issues/12345", "github.com", "/swiftlang/swift/issues/12345"),
        ("https://github.com/apple/swift-nio/blob/main/Sources/NIOCore/ByteBuffer-core.swift", "github.com", "/apple/swift-nio/blob/main/Sources/NIOCore/ByteBuffer-core.swift"),
        ("https://github.com/alice/merger-plans-2027/issues/1", "github.com", "/alice/merger-plans-2027/issues/1"),
        ("https://gitlab.com/gitlab-org/gitlab/-/merge_requests/123456", "gitlab.com", "/gitlab-org/gitlab/-/merge_requests/123456"),
        ("https://www.reddit.com/r/swift/comments/1h2abcd/using_swift_on_linux/", "reddit.com", "/r/swift/comments/1h2abcd"),
        ("https://news.ycombinator.com/item?id=42345678", "news.ycombinator.com", "/item?id=42345678"),
        ("https://lobste.rs/s/abc123/some_story_title", "lobste.rs", "/s/abc123/some_story_title"),
        ("https://stackoverflow.com/questions/12345/how-do-i-reset-a-git-branch", "stackoverflow.com", "/questions/12345"),
        ("https://discourse.mozilla.org/t/firefox-sync-issues/123456", "mozilla.org", "//discourse.mozilla.org/t/firefox-sync-issues/123456"),
        ("https://www.phpbb.com/community/viewtopic.php?t=2158221", "phpbb.com", "/community/viewtopic.php?t=2158221"),
        ("https://en.wikipedia.org/wiki/United_States_Declaration_of_Independence", "wikipedia.org", "//en.wikipedia.org/wiki/United_States_Declaration_of_Independence"),
        ("https://en.wikipedia.org/wiki/Internationalization_and_localization", "wikipedia.org", "//en.wikipedia.org/wiki/Internationalization_and_localization"),
        ("https://en.wikipedia.org/wiki/Password", "wikipedia.org", "//en.wikipedia.org/wiki/Password"),
        ("https://en.wikipedia.org/w/index.php?title=Earth", "wikipedia.org", "//en.wikipedia.org/w/index.php?title=Earth"),
        ("https://de.wikipedia.org/wiki/Bundesrepublik_Deutschland", "wikipedia.org", "//de.wikipedia.org/wiki/Bundesrepublik_Deutschland"),
        ("https://www.britannica.com/biography/Albert-Einstein", "britannica.com", "/biography/Albert-Einstein"),
        ("https://developer.mozilla.org/en-US/docs/Web/JavaScript/Reference/Global_Objects/encodeURIComponent", "mozilla.org", "//developer.mozilla.org/en-US/docs/Web/JavaScript/Reference/Global_Objects/encodeURIComponent"),
        ("https://docs.djangoproject.com/en/5.2/topics/auth/default/", "djangoproject.com", "//docs.djangoproject.com/en/5.2/topics/auth/default"),
        ("https://developer.apple.com/documentation/foundation/urlsessionconfiguration", "apple.com", "//developer.apple.com/documentation/foundation/urlsessionconfiguration"),
        ("https://docs.python.org/3/library/asyncio-task.html", "python.org", "//docs.python.org/3/library/asyncio-task.html"),
        ("https://doc.rust-lang.org/std/collections/struct.HashMap.html", "rust-lang.org", "//doc.rust-lang.org/std/collections/struct.HashMap.html"),
        ("https://learn.microsoft.com/en-us/dotnet/api/system.collections.generic.dictionary-2", "microsoft.com", "//learn.microsoft.com/en-us/dotnet/api/system.collections.generic.dictionary-2"),
        ("https://kubernetes.io/docs/concepts/workloads/pods/", "kubernetes.io", "/docs/concepts/workloads/pods"),
        ("https://www.amazon.com/dp/B0CHX1W1XY", "amazon.com", "/dp/B0CHX1W1XY"),
        ("https://www.amazon.com/Apple-iPhone-15-128GB-Black/dp/B0CHX1W1XY", "amazon.com", "/dp/B0CHX1W1XY"),
        ("https://www.ebay.com/itm/123456789012", "ebay.com", "/itm/123456789012"),
        ("https://www.etsy.com/listing/1234567890/handmade-ceramic-mug", "etsy.com", "/listing/1234567890/handmade-ceramic-mug"),
        ("https://www.ikea.com/us/en/p/billy-bookcase-white-00263850/", "ikea.com", "/us/en/p/billy-bookcase-white-00263850"),
        ("https://x.com/alice/status/1234567890123456789?s=20&t=AbCdEfGhIjKlMnOpQrStUv", "x.com", "/alice/status/1234567890123456789"),
        ("https://www.instagram.com/p/C1a2B3c4D5e/", "instagram.com", "/p/C1a2B3c4D5e"),
        ("https://www.linkedin.com/posts/alice-smith_product-launch-activity-7123456789012345678-AbCd", "linkedin.com", "/posts/alice-smith_product-launch-activity-7123456789012345678-AbCd"),
        ("https://mastodon.social/@alice/112233445566778899", "mastodon.social", "/@alice/112233445566778899"),
        ("https://bsky.app/profile/alice.bsky.social/post/3kabcdefghi2x", "bsky.app", "/profile/alice.bsky.social/post/3kabcdefghi2x"),
        ("https://alice.substack.com/p/why-browsers-matter", "alice.substack.com", "/p/why-browsers-matter"),
        ("https://medium.com/@alice/my-long-post-title-here-3f9a8b7c6d5e", "medium.com", "/@alice/my-long-post-title-here-3f9a8b7c6d5e"),
        ("https://www.imdb.com/title/tt0111161/", "imdb.com", "/title/tt0111161"),
        ("https://www.goodreads.com/book/show/5907.The_Hobbit", "goodreads.com", "/book/show/5907.The_Hobbit"),
        ("https://www.allrecipes.com/recipe/20144/banana-banana-bread/", "allrecipes.com", "/recipe/20144/banana-banana-bread"),
        ("https://example.com/2026/11/29/the-strengths-of-plain-browsers", "example.com", "/2026/11/29/the-strengths-of-plain-browsers"),
        ("https://www.figma.com/community/file/123", "figma.com", "/community/file/123"),
        ("https://example.com/a?keyword_id=7&fbclid=IwAR2xQmZpRtWxYbNcVjKhLfDsGaHu&utm_campaign=QmZpRtWxYbNcVjKhLfDsGaHu", "example.com", "/a"),
        ("https://arxiv.org/abs/1706.03762", "arxiv.org", "/abs/1706.03762"),
        ("https://www.npmjs.com/package/react", "npmjs.com", "/package/react"),
        ("https://www.youtube.com/playlist?list=PLx0sYbCqOb8TBPRdmBHs5Iftvv9TPboYG", "youtube.com", "/playlist?list=PLx0sYbCqOb8TBPRdmBHs5Iftvv9TPboYG"),
        ("https://stackoverflow.com/questions/12345/how-do-i-reset-a-git-branch/67890", "stackoverflow.com", "/a/67890"),
        ("https://unix.stackexchange.com/questions/12345/some-title", "stackexchange.com", "//unix.stackexchange.com/questions/12345"),
        ("https://my-blog-2024.github.io/report", "my-blog-2024.github.io", "/report"),
        ("https://rust-lang.github.io/report", "rust-lang.github.io", "/report"),
        ("https://example.com/p/how-to-do-it-on-a-mac-in-a-day", "example.com", "/p/how-to-do-it-on-a-mac-in-a-day"),
        ("https://example.com/p/iphone-15-pro-max", "example.com", "/p/iphone-15-pro-max"),
    ]

    @Test(arguments: publicPages)
    func publicPageGetsAPageThread(address: String, site: String, pathKey: String) async throws {
        let keys = try #require(await ChatKey.keys(for: url(address)))
        #expect(keys.eligibility == .siteAndPage)
        #expect(keys.site == site)
        #expect(keys.pathKey == pathKey)
    }

    /// Review 3, item 4, and the playlists of item 3: alternate forms of one page share a key and
    /// a hash; two pages that look alike do not.
    @Test(arguments: [
        ("https://www.amazon.com/dp/B0CHX1W1XY", "https://www.amazon.com/Apple-iPhone-15-128GB-Black/dp/B0CHX1W1XY", true),
        ("https://www.amazon.com/dp/B0CHX1W1XY", "https://www.amazon.com/gp/product/B0CHX1W1XY", true),
        ("https://stackoverflow.com/questions/12345", "https://stackoverflow.com/questions/12345/how-do-i-reset-a-git-branch", true),
        ("https://stackoverflow.com/a/67890", "https://stackoverflow.com/questions/12345/how-do-i-reset-a-git-branch/67890", true),
        ("https://stackoverflow.com/questions/12345", "https://stackoverflow.com/a/67890", false),
        ("https://www.youtube.com/watch?v=dQw4w9WgXcQ", "https://www.youtube.com/watch?v=dQw4w9WgXcQ&list=PLx0sYbCqOb8TBPRdmBHs5Iftvv9TPboYG", true),
        ("https://www.youtube.com/playlist?list=PLx0sYbCqOb8TBPRdmBHs5Iftvv9TPboYG", "https://www.youtube.com/playlist?list=PL590L5WQmH8fJ54F369BLDSqIwcs-TCfs", false),
        ("https://github.com/topics/amp", "https://github.com/topics", false),
        ("https://en.wikipedia.org/w/index.php?title=Earth", "https://en.wikipedia.org/w/index.php?title=Mars", false),
    ])
    func pairs(first: String, second: String, same: Bool) async throws {
        let one = try #require(await ChatKey.keys(for: url(first)))
        let two = try #require(await ChatKey.keys(for: url(second)))
        #expect(one.pageHash != nil && two.pageHash != nil)
        #expect((one.pathKey == two.pathKey) == same)
        #expect((one.pageHash == two.pageHash) == same)
    }

    /// Public pages the rules cannot tell from a capability link: a slug followed by a 32-digit
    /// hex id or a UUID, the shape of Notion and Outline share pages. Site only, on purpose.
    @Test(arguments: [
        "https://apnews.com/article/election-results-2026-a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6",
        "https://www.spiegel.de/politik/deutschland/bundestag-debatte-a-1234abcd-5678-90ef-1234-567890abcdef",
    ])
    func knownSiteOnlyPublicPages(address: String) async {
        #expect(await ChatKey.eligibility(of: url(address)) == .siteOnly(.secretSegment))
    }

    /// Private, capability, search and internal addresses that must not get a page thread.
    static let privateAddresses: [(String, ChatEligibility)] = [
        ("https://accounts.google.com/signin/v2/identifier", .siteOnly(.privatePath)),
        ("https://www.amazon.com/s?k=medical+test", .siteOnly(.searchResults)),
        ("https://www.youtube.com/feed/history", .siteOnly(.privatePath)),
        ("https://www.youtube.com/results?search_query=swift", .siteOnly(.searchResults)),
        ("https://www.google.com/search?q=swift", .siteOnly(.searchResults)),
        ("https://www.bing.com/search?q=swift", .siteOnly(.searchResults)),
        ("https://duckduckgo.com/?q=swift", .siteOnly(.searchResults)),
        ("https://github.com/settings/tokens", .siteOnly(.privatePath)),
        ("https://github.com/login/oauth/authorize?client_id=abc&state=xyz", .siteOnly(.privatePath)),
        ("https://mail.google.com/mail/u/0/#inbox", .siteOnly(.privatePath)),
        ("https://outlook.live.com/mail/0/inbox", .siteOnly(.privatePath)),
        ("https://www.facebook.com/messages/t/123456", .siteOnly(.privatePath)),
        ("https://www.amazon.com/gp/cart/view.html", .siteOnly(.privatePath)),
        ("https://www.amazon.com/your-orders/orders", .siteOnly(.privatePath)),
        ("https://www.paypal.com/myaccount/summary", .siteOnly(.privatePath)),
        ("https://example.com/checkout/step-2", .siteOnly(.privatePath)),
        ("https://example.com/account/settings", .siteOnly(.privatePath)),
        ("https://example.com/wp-admin/edit.php", .siteOnly(.privatePath)),
        ("https://example.com/reset-your-account-password/abcdef", .siteOnly(.privatePath)),
        ("https://example.com/reset-password?token=abc", .siteOnly(.privatePath)),
        ("https://example.com/callback#access_token=abc&state=x", .siteOnly(.privatePath)),
        ("https://example.com/s/correct-horse-battery-staple", .siteOnly(.shareLink)),
        ("https://example.com/s/12345678901234567890", .siteOnly(.shareLink)),
        ("https://discord.com/invite/abcdef", .siteOnly(.shareLink)),
        ("https://discord.gg/abcdef", .siteOnly(.shareLink)),
        ("https://chat.whatsapp.com/AbCdEfGhIjKlMnOpQrStUv", .siteOnly(.shareLink)),
        ("https://docs.google.com/spreadsheets/d/1BxiMVs0XRA5nFMdKvBdBZjgmUUqptlbs74OgvE2upms/edit", .siteOnly(.shareLink)),
        ("https://drive.google.com/file/d/1AbCdEf/view?usp=sharing", .siteOnly(.shareLink)),
        ("https://www.dropbox.com/scl/fi/abc/notes.pdf?rlkey=xyz&dl=0", .siteOnly(.shareLink)),
        ("https://us02web.zoom.us/j/12345678901?pwd=AbCdEfGhIjKl", .siteOnly(.shareLink)),
        ("https://www.figma.com/design/AbCdEf123/Plain", .siteOnly(.shareLink)),
        ("https://www.notion.so/My-Page-0123456789abcdef0123456789abcdef", .siteOnly(.shareLink)),
        ("https://example.com/document?download=QmZpRtWxYbNcVjKhLfDsGaHu!", .siteOnly(.secretParameter)),
        ("https://example.com/a?APIKey=abc", .siteOnly(.secretParameter)),
        ("https://storage.example.com/f.pdf?X-Amz-Credential=abc&X-Amz-Signature=def", .siteOnly(.secretParameter)),
        ("https://example.com/d/1BxiMVs0XRA5nFMdKvBdBZjgmUUqptlbs74OgvE2upms/edit", .siteOnly(.secretSegment)),
        ("https://a3f9c0e1b2d4f6a8.example.com/report", .siteOnly(.opaqueHost)),
        ("https://www.phpbb.com/community/viewtopic.php?f=64&t=2158221", .siteOnly(.unclearIdentity)),
        ("https://a3f9c0e1b2d4f6a8.ngrok-free.app/report", .none(.tunnelHost)),
        ("https://myapp-git-feature-x-team.vercel.app/", .none(.tunnelHost)),
        ("http://payroll.corp/report", .none(.unlistedSuffix)),
        ("https://wiki.corp.internal/a", .none(.localNetwork)),
        ("https://a3f9c0e1b2d4f6a8c0e2.github.io/x", .none(.opaqueSite)),
        ("https://user:pw@example.com/a", .none(.credentials)),
        ("http://192.168.1.1/admin", .none(.ipAddress)),
        ("http://localhost:3000/dashboard", .none(.port)),
    ]

    @Test(arguments: privateAddresses)
    func privateAddressGetsNoPageThread(address: String, eligibility: ChatEligibility) async {
        #expect(await ChatKey.eligibility(of: url(address)) == eligibility)
        #expect(await ChatKey.keys(for: url(address))?.pathKey == nil)
    }

    // MARK: Length and nasty inputs

    @Test func pageKeyLongerThanTheLimitIsSiteOnly() async throws {
        let limit = FixedChoices.chatMaxPathKeyBytes
        // Short segments, so no run reads as a token: `/x/x/.../x`.
        let fits = try #require(await ChatKey.keys(for: url("https://example.com/" + String(repeating: "x/", count: limit / 2 - 1) + "x")))
        #expect(fits.pathKey?.utf8.count == limit)
        let long = try #require(await ChatKey.keys(for: url("https://example.com/" + String(repeating: "x/", count: limit / 2) + "x")))
        #expect(long.pathKey == nil)
        #expect(long.eligibility == .siteOnly(.tooLong))
        // Escapes count as their bytes: 700 Chinese characters are 6,300 bytes of key.
        let wide = try #require(await ChatKey.keys(for: url("https://example.com/" + String(repeating: "中", count: 700))))
        #expect(wide.eligibility == .siteOnly(.tooLong))
    }

    /// Past `chatMaxAddressBytes` only the host is read: the site's thread, keyed by the domain.
    @Test func overlongAddressIsSiteOnly() async throws {
        let address = url("https://github.com/apple/swift/a?" + (0..<20_000).map { "p\($0)=\($0)" }.joined(separator: "&"))
        let keys = try #require(await ChatKey.keys(for: address))
        #expect(keys.site == "github.com")
        #expect(keys.pathKey == nil)
        #expect(keys.eligibility == .siteOnly(.tooLong))
    }

    /// An overlong address with a huge authority is refused before its host is read.
    @Test func overlongAuthorityHasNoThread() async throws {
        let labels = try #require(URL(string: "https://" + String(repeating: "a.", count: 100_000) + "com/x"))
        #expect(await ChatKey.eligibility(of: labels) == .none(.invalidHost))
        let user = try #require(URL(string: "https://" + String(repeating: "u", count: 10_000) + "@example.com/x"))
        #expect(await ChatKey.eligibility(of: user) == .none(.invalidHost))
    }

    @Test func siteKeysMatchTheContract() async throws {
        for address in [
            "https://www.nytimes.com/x", "https://alice.github.io/x", "https://github.com/a.b/c-d_e/x",
            "https://bücher.de/x", "https://a.b.c.d.example.co.uk/x", "https://alice.substack.com/x",
        ] {
            let keys = try #require(await ChatKey.keys(for: url(address)))
            #expect(matchesSiteContract(keys.site), "\(keys.site)")
        }
    }

    // MARK: Helpers

    private func url(_ string: String) -> URL {
        URL(string: string)!
    }

    /// The server's check (docs/research/site-chat-api.md, "Keys").
    private func matchesSiteContract(_ site: String) -> Bool {
        site.utf8.count <= 253 && site.wholeMatch(of: /[a-z0-9\-]{1,63}(\.[a-z0-9\-]{1,63}){1,10}/) != nil
    }
}
