import ContentBlocking
import Foundation
import Testing
@testable import WebEngine

/// Three functions name a page's site for what Plain remembers per site: `NavigationRules.siteKey`
/// (desktop or mobile, zoom, page appearance, hidden items), `FaviconRules.siteKey` (icons) and
/// `SiteKey.site(forHost:)` (blocking and cookie banners off). For any web page they must agree, so
/// one site is one site everywhere: the host, lowercased, without a leading `www.`, any port and
/// path aside, subdomains kept.
@Suite struct SiteKeyAgreementTests {
    @Test(arguments: [
        ("https://www.Example.com/a?b=c#d", "example.com"),
        ("http://EXAMPLE.com:8080/", "example.com"),
        ("https://m.example.com/", "m.example.com"),
        ("https://www.m.example.com/", "m.example.com"),
        ("https://wwwexample.com/", "wwwexample.com"),
        ("https://user@www.example.org/", "example.org"),
        ("http://192.168.1.1/admin", "192.168.1.1"),
        ("http://localhost:3000/", "localhost"),
    ])
    func everyKeyNamesAPageTheSameWay(page: String, site: String) throws {
        let url = try #require(URL(string: page))
        #expect(NavigationRules.siteKey(for: url) == site)
        #expect(FaviconRules.siteKey(for: url) == site)
        #expect(SiteKey.site(forHost: url.host()) == site)
    }

    @Test func noKeyForAPageWithoutAHost() throws {
        for page in ["about:blank", "file:///tmp/a.html", "data:text/html,hi"] {
            let url = try #require(URL(string: page))
            #expect(NavigationRules.siteKey(for: url) == nil, "\(page)")
            #expect(FaviconRules.siteKey(for: url) == nil, "\(page)")
            #expect(SiteKey.site(forHost: url.host()) == nil, "\(page)")
        }
    }
}
