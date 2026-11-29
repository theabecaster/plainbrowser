import BrowserCore
import Foundation
import Testing

@Suite struct ChatKeyTests {
    // MARK: Hash

    /// The contract's vector: SHA-256 of the 14 bytes `example.com\n/a`.
    @Test func hashVector() {
        #expect(ChatKey.urlHash(site: "example.com", pathKey: "/a") == "f7de61da927c03ffdf32302aa05056f2b23461a90e54ba8c45e967e6e1700727")
        #expect(ChatKey.urlHash(site: "example.com", pathKey: "") == "391196688aa55d3321deffa736f8d103b4813470952b748e9c2c9deb17fa60f5")
    }

    @Test func keysCarryTheirHashes() async throws {
        let keys = try #require(await ChatKey.keys(for: url("https://www.example.com/a/")))
        #expect(keys.pathKey == "/a")
        #expect(keys.pageHash == ChatKey.urlHash(site: "example.com", pathKey: "/a"))
        #expect(keys.siteHash == ChatKey.urlHash(site: "example.com", pathKey: ""))
    }

    // MARK: Site key

    @Test(arguments: [
        // Registrable domain, from the Public Suffix List.
        ("https://www.nytimes.com/2026/11/29/story", "nytimes.com"),
        ("https://news.bbc.co.uk/x", "bbc.co.uk"),
        ("http://EXAMPLE.com/x", "example.com"),
        ("https://example.com./x", "example.com"),
        // The private section: each GitHub Pages user is a site.
        ("https://alice.github.io/x", "alice.github.io"),
        ("https://bob.github.io/x", "bob.github.io"),
        // A host that is itself a public suffix is its own site.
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
        // Same-site labels are stripped only above the site's own host (review 1, finding 7).
        ("https://m.github.io/story", "m.github.io"),
        ("https://mobile.wordpress.com/story", "mobile.wordpress.com"),
        ("https://www.co.uk/story", "www.co.uk"),
        ("https://www.alice.substack.com/p/post", "alice.substack.com"),
        ("https://m.alice.github.io/story", "alice.github.io"),
        // A repository named `amp` keeps its name (finding 9).
        ("https://github.com/alice/amp/issues/1", "github.com/alice/amp"),
        // Path-based sites, lowercased.
        ("https://github.com/Apple/Swift/issues/5", "github.com/apple/swift"),
        ("https://github.com/apple/swift", "github.com/apple/swift"),
        ("https://www.youtube.com/@MKBHD/videos", "youtube.com/@mkbhd"),
        ("https://www.reddit.com/r/Swift/comments/abc/title/", "reddit.com/r/swift"),
        ("https://old.reddit.com/r/swift/comments/abc", "reddit.com/r/swift"),
        ("https://medium.com/@Alice/a-post-1a2b3c", "medium.com/@alice"),
        // Not a path site: too few segments, a GitHub section, a name outside the contract's
        // characters, or another host of the platform.
        ("https://github.com/apple", "github.com"),
        ("https://github.com/features/actions", "github.com"),
        ("https://github.com/topics/swift", "github.com"),
        ("https://youtube.com/watch?v=abc", "youtube.com"),
        ("https://youtube.com/@%E3%81%82/videos", "youtube.com"),
        ("https://reddit.com/user/alice", "reddit.com"),
        ("https://gist.github.com/alice/123", "github.com"),
        // Mobile, AMP and alias hosts.
        ("https://m.youtube.com/watch?v=abc", "youtube.com"),
        ("https://mobile.twitter.com/alice/status/1", "x.com"),
        ("https://amp.theguardian.com/world/story", "theguardian.com"),
        ("https://www.google.com/amp/s/www.bbc.co.uk/news/story", "bbc.co.uk"),
        ("https://www-bbc-co-uk.cdn.ampproject.org/c/s/www.bbc.co.uk/news/story", "bbc.co.uk"),
        ("https://youtu.be/abc", "youtube.com"),
        // Internationalised hosts, in punycode.
        ("https://bücher.de/x", "xn--bcher-kva.de"),
        ("https://www.食狮.公司.cn/x", "xn--85x722f.xn--55qx5d.cn"),
        ("https://xn--bcher-kva.de/x", "xn--bcher-kva.de"),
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
        // Trailing slashes, fragments, and every query parameter but identity ones dropped.
        ("https://example.com/a/", "/a"),
        ("https://example.com/a//", "/a"),
        ("https://example.com/a#section-2", "/a"),
        ("https://example.com/a?utm_source=x&fbclid=y&gclid=z&ref=home", "/a"),
        ("https://example.com/a?page=2&sort=new", "/a"),
        // Hash routes are pages.
        ("https://example.com/app#/photos/summer-trip", "/app#/photos/summer-trip"),
        // A route's query is state: the key keeps the route's path.
        ("https://example.com/app#/photos?view=grid", "/app#/photos"),
        ("https://example.com/#!/post/1", "/#!/post/1"),
        ("https://example.com/app#/", "/app"),
        // AMP copies map back to the article.
        ("https://example.com/story/amp", "/story"),
        ("https://example.com/story/amp/", "/story"),
        ("https://example.com/story?amp=1", "/story"),
        ("https://amp.example.com/story", "/story"),
        ("https://www.google.com/amp/s/www.example.com/story", "/story"),
        ("https://www.google.com/amp/s/example.com/story/amp", "/story"),
        // Identity parameters, per site, in name order.
        ("https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42s&si=track", "/watch?v=dQw4w9WgXcQ"),
        ("https://m.youtube.com/watch?feature=share&v=dQw4w9WgXcQ", "/watch?v=dQw4w9WgXcQ"),
        ("https://youtu.be/dQw4w9WgXcQ?si=track", "/watch?v=dQw4w9WgXcQ"),
        ("https://news.ycombinator.com/item?id=42", "/item?id=42"),
        ("https://news.ycombinator.com/item?id=42&p=2", "/item?id=42"),
        ("https://play.google.com/store/apps/details?id=com.example.app&hl=en", "//play.google.com/store/apps/details?id=com.example.app"),
        // A query on a page of a site without identity parameters is dropped.
        ("https://example.com/item?id=42", "/item"),
        // A page on a subdomain keeps its host, so two subdomains' `/intro` are two pages.
        ("https://docs.example.com/intro", "//docs.example.com/intro"),
        ("https://blog.example.com/intro", "//blog.example.com/intro"),
        ("https://docs.example.com/", "//docs.example.com"),
        // Path-based sites: the path after the site's own segments.
        ("https://github.com/apple/swift/issues/5", "/issues/5"),
        ("https://www.reddit.com/r/swift/comments/abc/title/", "/comments/abc/title"),
        ("https://youtube.com/@mkbhd/videos", "/videos"),
        ("https://github.com/features/actions", "/features/actions"),
        // Percent-encoding in one form: unreserved decoded, others in capital hex, Unicode NFC.
        ("https://example.com/%7Euser/a%2db", "/~user/a-b"),
        ("https://example.com/a%2fb", "/a%2Fb"),
        ("https://example.com/a%2Fb", "/a%2Fb"),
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
        ("https://en.wikipedia.org/wiki/United_States_Declaration_of_Independence", "//en.wikipedia.org/wiki/United_States_Declaration_of_Independence"),
        // Finding 9: AMP endings are a page form, never a repository's name.
        ("https://github.com/alice/amp/issues/1", "/issues/1"),
        ("https://github.com/alice/repo/amp", "/amp"),
        // Finding 8: a subdomain's page key.
        ("https://docs.example.com/a", "//docs.example.com/a"),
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
            "https://example.com/story/amp", "https://amp.example.com/story", "https://www.google.com/amp/s/example.com/story",
            "https://EXAMPLE.com:443/story#comments",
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
        "https://github.com/apple/swift", "https://github.com/apple/swift/", "https://alice.substack.com/",
        "https://example.com/amp", "https://github.com/alice/amp", "https://news.ycombinator.com/",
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

    /// Finding 10: a subdomain's front page is still a front page.
    @Test func canonicalFrontOfASubdomainIsIgnored() async throws {
        let keys = try #require(await ChatKey.keys(for: url("https://docs.example.com/article"), canonical: url("https://docs.example.com/")))
        #expect(keys.pathKey == "//docs.example.com/article")
    }

    /// Finding 7: a stripped label never makes a parent site the same site.
    @Test func canonicalOnTheParentOfATenantIsIgnored() async throws {
        let keys = try #require(await ChatKey.keys(for: url("https://m.github.io/story"), canonical: url("https://github.io/other")))
        #expect(keys.site == "m.github.io")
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
        #expect(keys.eligibility == .siteOnly(.secretParameter))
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
        // An AMP copy of an address that may not have a thread.
        ("https://www.google.com/amp/s/localhost/a", .localNetwork),
        // Finding 6: the original address is checked before it is rewritten.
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

    @Test func hostlessAddressesHaveNoThread() async {
        for address in ["https://", "https:///a", "http:a"] {
            guard let address = URL(string: address) else { continue }
            #expect(await !ChatKey.eligibility(of: address).allowsSiteThread)
            #expect(await ChatKey.keys(for: address) == nil)
        }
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
        ("https://example.com/login", ChatSiteOnlyReason.privatePath),
        ("https://example.com/Account/Orders/123", .privatePath),
        ("https://example.com/wp-login.php", .privatePath),
        ("https://example.com/wp-admin/edit.php", .privatePath),
        ("https://mail.example.com/mail/u/0/", .privatePath),
        ("https://example.com/checkout/step-2", .privatePath),
        ("https://www.reddit.com/message/inbox", .privatePath),
        ("https://example.com/app#/settings", .privatePath),
        ("https://example.com/users/password/reset", .privatePath),
        ("https://github.com/apple/swift/settings", .privatePath),
        ("https://www.google.com/search?q=swift", .searchResults),
        ("https://www.youtube.com/results?search_query=swift", .searchResults),
        ("https://example.com/shop?q=shoes", .searchResults),
        ("https://example.com/find?query=x", .searchResults),
        ("https://example.com/a?token=abc", .secretParameter),
        ("https://example.com/a?access_token=abc", .secretParameter),
        ("https://example.com/a?code=abc&state=xyz", .secretParameter),
        ("https://example.com/file?X-Amz-Signature=abc", .secretParameter),
        ("https://example.com/a?apiKey=abc", .secretParameter),
        ("https://example.com/a?sessionid=abc", .secretParameter),
        ("https://example.com/a?SIG=abc", .secretParameter),
        ("https://example.com/a?auth=1", .secretParameter),
        ("https://example.com/a?reset=1", .secretParameter),
        ("https://example.com/d/1BxiMVs0XRA5nFMdKvBdBZjgmUUqptlbs74OgvE2upms/edit", .secretSegment),
        // Share links by route, however ordinary they look.
        ("https://docs.google.com/document/d/1BxiMVs0XRA5nFMdKvBdBZjgmUUqptlbs74OgvE2upms/edit", .shareLink),
        ("https://drive.google.com/file/d/abc/view", .shareLink),
        ("https://www.dropbox.com/s/abc/notes.pdf", .shareLink),
        ("https://www.dropbox.com/scl/fi/abc/notes.pdf", .shareLink),
        ("https://us02web.zoom.us/j/12345678901", .shareLink),
        ("https://meet.google.com/abc-defg-hij", .shareLink),
        ("https://www.figma.com/design/abc/Plain", .shareLink),
        ("https://www.notion.so/My-Page-abc", .shareLink),
        ("https://www.icloud.com/iclouddrive/abc", .shareLink),
        ("https://contoso.sharepoint.com/sites/team/doc", .shareLink),
        ("https://1drv.ms/w/s!abc", .shareLink),
        ("https://www.google.com/amp/s/docs.google.com/document/d/abc", .shareLink),
        // Finding 1: hash routes are checked like paths and queries.
        ("https://example.com/app#/doc?token=abc", .secretParameter),
        ("https://example.com/app#/search?q=medical", .searchResults),
        ("https://example.com/app#/login?next=x", .privatePath),
        ("https://example.com/app#!reset?code=abc", .privatePath),
        ("https://example.com/callback#access_token=abc&state=x", .privatePath),
        ("https://example.com/page#access_token=abc&state=x", .secretParameter),
        // Finding 3: alphabetic and hyphenated tokens.
        ("https://example.com/s/QmZpRtWxYbNcVjKhLfDsGaHu", .secretSegment),
        ("https://example.com/s/a3f9c0e1-b2d4f6a8-c0e2b4d6", .secretSegment),
        ("https://example.com/s/Qm_ZpRtWxYb-NcVjKhLfDsG", .secretSegment),
        ("https://example.com/s/qmzprtwxybncvjkhlfdsgahu", .secretSegment),
        ("https://example.com/s/a3f9c0e1b2d4f6a8", .secretSegment),
        // Finding 4: name forms and values.
        ("https://example.com/document?accesstoken=abc", .secretParameter),
        ("https://example.com/a?APIKey=abc", .secretParameter),
        ("https://example.com/a?authorization=abc", .secretParameter),
        ("https://example.com/a?jwt=abc", .secretParameter),
        ("https://example.com/a?csrftoken=abc", .secretParameter),
        ("https://example.com/a?client_secret=abc", .secretParameter),
        ("https://example.com/a?pwd=abc", .secretParameter),
        ("https://example.com/a?invite=abc", .secretParameter),
        ("https://example.com/a?ref=QmZpRtWxYbNcVjKhLfDsGaHu", .secretParameter),
        ("https://example.com/a?u=f47ac10b-58cc-4372-a567-0e02b2c3d479", .secretParameter),
        // Finding 5: compound routes, matrix parameters, escaped separators.
        ("https://example.com/reset-password/abcdef", .privatePath),
        ("https://example.com/forgot-password", .privatePath),
        ("https://example.com/signIn", .privatePath),
        ("https://example.com/admin;session=abc/report", .privatePath),
        ("https://example.com/report;session=abc", .secretParameter),
        ("https://example.com/account%2Forders/123", .privatePath),
        ("https://example.com/a%5Cadmin/x", .privatePath),
        // Finding 6: a short link's own query is checked before it is dropped.
        ("https://youtu.be/abc?token=secret", .secretParameter),
        // Finding 8: a real path starting with `//` would collide with a subdomain's key.
        ("https://example.com//docs.example.com/a", .ambiguousPath),
        // A run of letters and digits as long as a token reads as one (a known false positive).
        ("https://example.com/verylongarticletitle2026", .secretSegment),
        ("https://example.com/share/f47ac10b-58cc-4372-a567-0e02b2c3d479", .secretSegment),
        ("https://example.com/s/a3f9c0e1b2d4f6a8c0e2b4d6", .secretSegment),
        ("https://example.com/i/eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0", .secretSegment),
        ("https://example.com/#!/doc/Zk3pQ9xLm2Rt7Vw1Yb5Nc8", .secretSegment),
    ])
    func siteOnly(address: String, reason: ChatSiteOnlyReason) async throws {
        let address = url(address)
        #expect(await ChatKey.eligibility(of: address) == .siteOnly(reason))
        let keys = try #require(await ChatKey.keys(for: address))
        #expect(keys.pathKey == nil)
        #expect(keys.eligibility == .siteOnly(reason))
        #expect(matchesSiteContract(keys.site))
    }

    /// Readable segments, short ids and words that merely contain a secret word keep their page.
    @Test(arguments: [
        "https://example.com/2026/11/29/how-to-bake-bread-at-home-in-2026",
        "https://medium.com/@alice/my-long-post-title-here-3f9a8b7c6d5e",
        "https://example.com/photos/IMG_20261129_123456.jpg",
        "https://example.com/researching-search-engines-in-2026",
        "https://example.com/a?fbclid=IwAR2xQmZpRtWxYbNcVjKhLfDsGaHu&utm_campaign=QmZpRtWxYbNcVjKhLfDsGaHu",
        "https://www.figma.com/community/file/123",
        "https://en.wikipedia.org/wiki/United_States_Declaration_of_Independence",
        "https://example.com/2026/11/29/the-strengths-of-plain-browsers",
        "https://example.com/products/12345678901234567890",
        "https://www.amazon.com/dp/B0CHX1W1XY",
        "https://example.com/a?keyword=shoes",
        "https://example.com/a?postcode=12345",
        "https://example.com/blog/accounting-basics",
        "https://x.com/alice/status/1234567890123456789?s=20",
    ])
    func pagesThatKeepTheirThread(address: String) async {
        #expect(await ChatKey.eligibility(of: url(address)) == .siteAndPage)
    }

    @Test func passwordFieldIsSiteOnly() async throws {
        let facts = ChatPageFacts(hasPasswordField: true)
        #expect(await ChatKey.eligibility(of: url("https://example.com/story"), facts: facts) == .siteOnly(.passwordField))
        let keys = try #require(await ChatKey.keys(for: url("https://example.com/story"), facts: facts))
        #expect(keys.site == "example.com")
        #expect(keys.pathKey == nil)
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

    /// Finding 2: a site-only page never puts an unsafe segment in its site key.
    @Test(arguments: [
        ("https://github.com/login/a3f9c0e1b2d4f6a8c0e2b4d6", "github.com"),
        ("https://github.com/alice/a3f9c0e1b2d4f6a8c0e2b4d6/x", "github.com"),
        ("https://github.com/settings/tokens", "github.com"),
        ("https://www.reddit.com/r/QmZpRtWxYbNcVjKhLfDsGaHu/x", "reddit.com"),
        ("https://youtube.com/@a3f9c0e1b2d4f6a8c0e2b4d6/x", "youtube.com"),
        ("https://github.com/apple/swift/settings", "github.com/apple/swift"),
    ])
    func siteKeyHoldsNoSecret(address: String, site: String) async throws {
        let keys = try #require(await ChatKey.keys(for: url(address)))
        #expect(keys.site == site)
        #expect(keys.pathKey == nil)
    }

    @Test func siteKeysMatchTheContract() async throws {
        for address in [
            "https://www.nytimes.com/x", "https://alice.github.io/x", "https://github.com/a.b/c-d_e/x",
            "https://youtube.com/@a.b-c_d~e/x", "https://bücher.de/x", "https://a.b.c.d.example.co.uk/x",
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
        site.wholeMatch(of: /[a-z0-9.\-]{1,253}(\/[A-Za-z0-9._~@\-]{1,100}){0,2}/) != nil
            && !site.hasPrefix(".") && !(site.split(separator: "/").first?.hasSuffix(".") ?? true)
    }
}
