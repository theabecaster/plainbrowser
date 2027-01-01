// Plain data, no WebKit, so it runs on macOS too.
import BrowserCore
@testable import ContentBlocking
import Foundation
import Testing

@Suite struct TrackerIndexTests {
    /// In the generated format: hosts sorted by bytes.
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
        // An outright rule blocks the page's own host too.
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
        #expect(try tracker("https://ads.example/a.png", page: "www.partner.test") == nil)
        #expect(try tracker("https://ads.example/a.png", page: "other.test") == "ads.example")
        // A whole-page exception: nothing counted on that site.
        #expect(try tracker("https://ads.example/a.png", page: "trusted.test") == nil)
        #expect(try tracker("https://ads.example/a.png", page: "Trusted.Test.") == nil, "the same site")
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
        let first = page.add([BlockedTracker(tracker: "a.example", host: "x.a.example"), BlockedTracker(tracker: "a.example", host: "y.a.example")], onPageHost: "p.test")
        #expect(first == ["a.example"])
        #expect(page.add([BlockedTracker(tracker: "a.example", host: "x.a.example")], onPageHost: "p.test").isEmpty)
        #expect(page.count == 1)
        #expect(page.pageHost == "p.test")
        #expect(page.sorted.first?.hosts == ["x.a.example", "y.a.example"])
    }

    // MARK: The bundled index

    /// A list update without `plain-tracker-index` fails here.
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

    // MARK: The work an address may cost

    /// The longest address that is judged, where each `.*` of a pattern has many places to end.
    static func costly(_ start: String, _ pieces: [(text: String, count: Int)]) -> String {
        let text = pieces.reduce(start) { $0 + String(repeating: $1.text, count: $1.count) }
        return String((text + String(repeating: "a", count: FixedChoices.blockedLoadAddressLimit)).prefix(FixedChoices.blockedLoadAddressLimit))
    }

    static let costlyRule = costly(
        "https://youtube.com/ptracking?html5=1&video_id=", [("&cpn=", 270), ("&ei=", 340), ("&ptk=youtube_", 100)]
    )
    static let costlyException = costly(
        "https://www.google.com", [("/search?q=", 100), ("&oq=", 250), ("&aqs=chrome.", 80)]
    )

    /// The most costly pattern of the shipped lists stops, and the load is not counted.
    @Test(.timeLimit(.minutes(1))) func aCostlyAddressIsLeftOut() throws {
        let index = try TrackerIndex.bundled()
        var calls = FixedChoices.blockedLoadMatchCalls
        let load = BlockedLoad(url: Self.costlyRule, resourceType: "image")
        #expect(index.tracker(for: load, pageHost: "news.test", pageIsSecure: true, calls: &calls) == nil)
        #expect(calls == 0)
    }

    /// An exception that ran out counts as one that applies.
    @Test(.timeLimit(.minutes(1))) func aCostlyExceptionLeavesTheLoadOut() throws {
        let exceptions = #"[{"filter": "^[^:]+://+([^:/]+\\.)?www\\.google\\..*\\/search\\?q=.*&oq=.*&aqs=chrome\\..*&sourceid=chrome&"}]"#
        let index = try TrackerIndex(trackers: Data("google.com\n".utf8), exceptions: Data(exceptions.utf8))
        func name(_ url: String) -> String? {
            index.tracker(for: BlockedLoad(url: url, resourceType: "image"), pageHost: "news.test", pageIsSecure: true)?.tracker
        }
        #expect(name("https://www.google.com/search?q=a&oq=b&aqs=chrome.1&sourceid=chrome&x=1") == nil, "the exception applies")
        #expect(name("https://www.google.com/search?q=a&oq=b") == "google.com")
        #expect(name(Self.costlyException) == nil)
    }

    /// Every host with a pattern, on an ordinary address of the longest length: the answer is the one
    /// without a bound, with most of the work left.
    @Test func ordinaryAddressesNeverRunOut() throws {
        let index = try TrackerIndex.bundled()
        let directory = try #require(RuleListManifest.bundledDirectory)
        let text = try String(contentsOf: directory.appendingPathComponent("trackers.txt"), encoding: .utf8)
        let hosts = Set(text.split(separator: "\n").filter { !$0.hasPrefix("#") }.compactMap { line -> String? in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            return fields.count > 2 && fields[2] != "[/:]" ? String(fields[0]) : nil
        })
        #expect(hosts.count > 1000)
        let query = (0..<400).map { "k\($0)=v\($0 &* 7919)" }.joined(separator: "&")
        var least = FixedChoices.blockedLoadMatchCalls
        for host in hosts {
            for path in ["/pixel.gif?", "/js/v2/collect.php?site=1&s=2&"] {
                let url = String("https://\(host)\(path)\(query)".prefix(FixedChoices.blockedLoadAddressLimit))
                let load = BlockedLoad(url: url, resourceType: "image")
                var calls = FixedChoices.blockedLoadMatchCalls, free = Int.max / 2
                let bounded = index.tracker(for: load, pageHost: "news.test", pageIsSecure: true, calls: &calls)
                let whole = index.tracker(for: load, pageHost: "news.test", pageIsSecure: true, calls: &free)
                #expect(bounded == whole, "\(host)\(path)")
                least = min(least, calls)
            }
        }
        #expect(least >= FixedChoices.blockedLoadMatchCalls / 2, "left: \(least)")
    }

    /// A page's whole report at its worst: printed, and bounded.
    @Test func theWorstPageEnds() throws {
        let index = try TrackerIndex.bundled()
        let long = "https://" + String(repeating: "a.", count: 2030) + "youtube.com/"
        // On a tracker's host, for the exceptions that apply to every host.
        let generic = Self.costly("https://doubleclick.net", [("/wp-content/plugins/bwp-minify/min/?", 110)])
        for (name, url) in [("rule", Self.costlyRule), ("exception", Self.costlyException), ("generic exception", generic), ("host", long)] {
            let start = ContinuousClock.now
            for i in 0..<FixedChoices.blockedLoadsPerPage {
                let load = BlockedLoad(url: String(url.dropLast(3)) + String(100 + i), resourceType: "image")
                _ = index.tracker(for: load, pageHost: "news.test", pageIsSecure: true)
            }
            let took = ContinuousClock.now - start
            print("worst page, \(name): \(took)")
            #expect(took < .seconds(30))
        }
    }
}
