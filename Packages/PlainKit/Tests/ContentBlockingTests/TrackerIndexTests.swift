// The Privacy Report's matching (`TrackerIndex`): plain data, no WebKit, so it runs on macOS too.
import BrowserCore
@testable import ContentBlocking
import Foundation
import Testing

@Suite struct TrackerIndexTests {
    /// A small index in the generated format: hosts sorted by bytes.
    static let trackers = """
        # plain-tracker-index 2
        # blocklist-01 0000
        ads.example
        cdn.example\t\t\\/pixel\\.gif
        metrics.example\t3p
        script-only.example\tt=script\t[/:]
        tag.example\t3p;t=image,script\t\\/collect
        """ + "\n"

    static let exceptions = """
        [
          {"filter": "^[^:]+://+([^:/]+\\\\.)?ads\\\\.example\\\\/allowed\\\\/", "host": "ads.example"},
          {"filter": "^[^:]+://+([^:/]+\\\\.)?ads\\\\.example[/:]", "host": "ads.example", "ifDomain": ["*partner.test"]},
          {"filter": ".*", "ifDomain": ["*trusted.test"]},
          {"filter": "\\\\/broad-exception\\\\.", "unlessDomain": ["*strict.test"]}
        ]
        """

    func index() throws -> TrackerIndex {
        try TrackerIndex(trackers: Data(Self.trackers.utf8), exceptions: Data(Self.exceptions.utf8))
    }

    func tracker(_ url: String, type: String? = "image", page: String = "news.test", secure: Bool = true) throws -> String? {
        try index().tracker(for: BlockedLoad(url: url, resourceType: type), pageHost: page, pageIsSecure: secure)?.tracker
    }

    @Test func outrightHostsAndTheirSubdomains() throws {
        #expect(try tracker("https://ads.example/banner.png") == "ads.example")
        #expect(try tracker("https://x.y.ads.example/a?b=c") == "ads.example")
        #expect(try tracker("https://notads.example/banner.png") == nil)
        #expect(try tracker("https://example/banner.png") == nil)
        // The same host, the page's own: an outright rule blocks it there too.
        #expect(try tracker("https://ads.example/a", page: "ads.example") == "ads.example")
    }

    @Test func pathRulesMatchTheirRegex() throws {
        #expect(try tracker("https://cdn.example/pixel.gif?id=1") == "cdn.example")
        #expect(try tracker("https://img.cdn.example/PIXEL.GIF") == "cdn.example", "case-insensitive, as WebKit")
        #expect(try tracker("https://cdn.example/photo.jpg") == nil)
    }

    @Test func thirdPartyRulesCountOnlyCertainlyThirdPartyLoads() throws {
        #expect(try tracker("https://metrics.example/m.js", page: "news.test") == "metrics.example")
        #expect(try tracker("https://metrics.example/m.js", page: "www.metrics.example") == nil)
        #expect(try tracker("https://metrics.example/m.js", page: "metrics.example") == nil)
        // Sharing the last two labels might be one site (`co.uk`): not counted.
        #expect(TrackerIndex.isCertainlyThirdParty("a.co.uk", "b.co.uk") == false)
        #expect(TrackerIndex.isCertainlyThirdParty("a.example", "b.test"))
        #expect(TrackerIndex.isCertainlyThirdParty("10.0.0.1", "10.0.0.2"))
    }

    @Test func resourceTypeRulesNeedAKnownMatchingType() throws {
        #expect(try tracker("https://script-only.example/s.js", type: "script") == "script-only.example")
        #expect(try tracker("https://script-only.example/s.gif", type: "image") == nil)
        #expect(try tracker("https://script-only.example/s.js", type: nil) == nil)
        #expect(try tracker("https://tag.example/collect?v=1", type: "image") == "tag.example")
        #expect(try tracker("https://tag.example/collect?v=1", type: "style-sheet") == nil)
    }

    @Test func aPossibleExceptionMeansNoCount() throws {
        #expect(try tracker("https://ads.example/allowed/x.png") == nil)
        // An exception for one page domain applies there only.
        #expect(try tracker("https://ads.example/a.png", page: "www.partner.test") == nil)
        #expect(try tracker("https://ads.example/a.png", page: "other.test") == "ads.example")
        // A whole-page exception: nothing counted on that site.
        #expect(try tracker("https://ads.example/a.png", page: "trusted.test") == nil)
        #expect(try tracker("https://ads.example/a.png", page: "Trusted.Test.") == nil, "the same site")
        // A generic exception, except where `unless-domain` rules it out.
        #expect(try tracker("https://ads.example/broad-exception.js") == nil)
        #expect(try tracker("https://ads.example/broad-exception.js", page: "strict.test") == "ads.example")
    }

    @Test func genericIfDomainExactWildcardUnlessAndInvalidRegex() throws {
        let exceptions = """
            [
              {"filter": ".*", "ifDomain": ["exact.test"]},
              {"filter": "\\\\/special\\\\.js", "ifDomain": ["*alpha.test", "Beta.Test"], "unlessDomain": ["*blocked.alpha.test"]},
              {"filter": ".*", "ifDomain": []},
              {"filter": "[invalid", "ifDomain": ["*broken-regex.test"]}
            ]
            """
        let index = try TrackerIndex(trackers: Data(Self.trackers.utf8), exceptions: Data(exceptions.utf8))
        func match(_ url: String, page: String) -> String? {
            index.tracker(for: BlockedLoad(url: url, resourceType: "image"), pageHost: page, pageIsSecure: true)?.tracker
        }
        // Exact ifDomain matches only itself, never a subdomain.
        #expect(match("https://ads.example/a.png", page: "exact.test") == nil)
        #expect(match("https://ads.example/a.png", page: "sub.exact.test") == "ads.example")
        // Multi-entry ifDomain with both wildcard and exact + unlessDomain.
        #expect(match("https://ads.example/special.js", page: "www.alpha.test") == nil)
        #expect(match("https://ads.example/special.js", page: "alpha.test") == nil)
        #expect(match("https://ads.example/special.js", page: "blocked.alpha.test") == "ads.example")
        #expect(match("https://ads.example/special.js", page: "sub.blocked.alpha.test") == "ads.example")
        #expect(match("https://ads.example/special.js", page: "beta.test") == nil)
        #expect(match("https://ads.example/special.js", page: "sub.beta.test") == "ads.example")
        // Empty ifDomain matches nothing.
        #expect(match("https://ads.example/a.png", page: "other.test") == "ads.example")
        // Uncompilable exception regex still suppresses count on its domain.
        #expect(match("https://ads.example/a.png", page: "www.broken-regex.test") == nil)
        // Repeated rule.rest lookups stay consistent with cached rule regex.
        #expect(match("https://cdn.example/pixel.gif?id=1", page: "other.test") == "cdn.example")
        #expect(match("https://cdn.example/pixel.gif?id=2", page: "other.test") == "cdn.example")
        #expect(match("https://cdn.example/other.gif", page: "other.test") == nil)
    }

    @Test func ruleRegexCacheStaysBoundedAcrossManyPathRules() throws {
        let count = FixedChoices.trackerRuleRegexCacheLimit + 40
        var lines = ["# plain-tracker-index 2", "# blocklist-01 0000"]
        lines.reserveCapacity(count + 2)
        for i in 0..<count {
            let host = String(format: "r%04d.example", i)
            lines.append("\(host)\t\t\\/pixel\\.gif")
        }
        let text = lines.joined(separator: "\n") + "\n"
        let index = try TrackerIndex(trackers: Data(text.utf8), exceptions: Data("[]".utf8))
        for i in 0..<count {
            let host = String(format: "r%04d.example", i)
            let matched = index.tracker(
                for: BlockedLoad(url: "https://\(host)/pixel.gif", resourceType: "image"),
                pageHost: "news.test",
                pageIsSecure: true
            )?.tracker
            #expect(matched == host)
            #expect(index.cachedRuleRegexCount <= FixedChoices.trackerRuleRegexCacheLimit)
        }
        // A rule evicted by the cache cap still matches when queried again.
        let again = index.tracker(
            for: BlockedLoad(url: "https://r0000.example/pixel.gif", resourceType: "image"),
            pageHost: "news.test",
            pageIsSecure: true
        )?.tracker
        #expect(again == "r0000.example")
        #expect(index.cachedRuleRegexCount <= FixedChoices.trackerRuleRegexCacheLimit)
    }

    @Test func addressesPlainCantJudgeAreLeftOut() throws {
        #expect(try tracker("http://ads.example/a.png", secure: true) == nil, "mixed content")
        #expect(try tracker("http://ads.example/a.png", secure: false) == "ads.example")
        #expect(try tracker("https://ads.example:8443/a.png") == nil)
        #expect(try tracker("https://user@ads.example/a.png") == nil)
        #expect(try tracker("https://ads.example./a.png") == nil)
        #expect(try tracker("data:image/png;base64,AAAA") == nil)
    }

    @Test func theShortestRuleDomainNamesTheTracker() throws {
        let text = "# plain-tracker-index 2\nexample.net\nsub.example.net\n"
        let index = try TrackerIndex(trackers: Data(text.utf8), exceptions: Data("[]".utf8))
        let found = index.tracker(for: BlockedLoad(url: "https://a.sub.example.net/x", resourceType: nil), pageHost: "p.test", pageIsSecure: true)
        #expect(found == BlockedTracker(tracker: "example.net", host: "a.sub.example.net"))
    }

    @Test func pageTrackersCountDomainsNotLoads() {
        var page = PageTrackers()
        let first = page.add([BlockedTracker(tracker: "a.example", host: "x.a.example"), BlockedTracker(tracker: "a.example", host: "y.a.example")])
        #expect(first == ["a.example"])
        #expect(page.add([BlockedTracker(tracker: "a.example", host: "x.a.example")]).isEmpty)
        #expect(page.count == 1)
        #expect(page.sorted.first?.hosts == ["x.a.example", "y.a.example"])
    }

    // MARK: The bundled index

    /// The index describes exactly the lists the app compiles: a list update without
    /// `plain-tracker-index` fails here.
    @Test func bundledIndexMatchesTheManifest() async throws {
        let index = try TrackerIndex.bundled()
        let manifest = try await RuleListManifest.load(from: RuleListManifest.bundledDirectory!)
        let blocking = manifest.lists.filter { $0.kind == .blocking }
        #expect(index.sourceHashes == Dictionary(uniqueKeysWithValues: blocking.map { ($0.name, $0.sha256) }))
    }

    @Test func bundledIndexKnowsCommonTrackers() throws {
        let index = try TrackerIndex.bundled()
        func name(_ url: String, _ type: String) -> String? {
            index.tracker(for: BlockedLoad(url: url, resourceType: type), pageHost: "news.test", pageIsSecure: true)?.tracker
        }
        #expect(name("https://www.googletagmanager.com/gtm.js?id=GTM-X", "script") == "googletagmanager.com")
        #expect(name("https://www.google-analytics.com/analytics.js", "script") == "google-analytics.com")
        #expect(name("https://pagead2.googlesyndication.com/pagead/js/adsbygoogle.js", "script") != nil)
        // Not trackers.
        #expect(name("https://www.google.com/", "image") == nil)
        #expect(name("https://cdn.jsdelivr.net/npm/x.js", "script") == nil)
    }
}
