@testable import ContentBlocking
import Testing

@Suite struct SiteKeyTests {
    @Test func siteDropsWwwAndCase() {
        #expect(SiteKey.site(forHost: "WWW.Example.COM") == "example.com")
        #expect(SiteKey.site(forHost: "example.com.") == "example.com")
        #expect(SiteKey.site(forHost: "m.example.com") == "m.example.com")
        #expect(SiteKey.site(forHost: nil) == nil)
        #expect(SiteKey.site(forHost: "") == nil)
    }

    @Test func entryCoversHostAndSubdomains() {
        let sites: Set = ["example.com"]
        #expect(SiteKey.host("example.com", isIn: sites))
        #expect(SiteKey.host("www.example.com", isIn: sites))
        #expect(SiteKey.host("a.b.example.com", isIn: sites))
        #expect(!SiteKey.host("notexample.com", isIn: sites))
        #expect(!SiteKey.host("example.com.evil.net", isIn: sites))
        #expect(!SiteKey.host(nil, isIn: sites))
    }

    @Test func subdomainEntryDoesNotCoverParent() {
        let sites: Set = ["m.example.com"]
        #expect(SiteKey.host("m.example.com", isIn: sites))
        #expect(!SiteKey.host("example.com", isIn: sites))
    }

    /// Forgetting a site takes it and the entries covering it, nothing else: a subdomain entry
    /// and an unrelated site stay.
    @Test func removingCoveringEntriesKeepsTheRest() {
        var sites: Set = ["example.com", "m.example.com", "a.m.example.com", "other.com", "com"]
        SiteKey.removeEntries(covering: "m.example.com", from: &sites)
        #expect(sites == ["a.m.example.com", "other.com"])
    }

    /// The private session's overlay gives what replaying every choice in order over the regular
    /// set gives (the old way, run on each check), with the regular set changing in between.
    @Test func overlayMatchesReplayingEveryChoice() {
        func replay(_ base: Set<String>, _ choices: [(String, Bool)]) -> Set<String> {
            var sites = base
            for (site, included) in choices {
                if included { sites.insert(site) } else { sites = sites.filter { !SiteKey.host(site, isIn: [$0]) } }
            }
            return sites
        }
        let pool = ["example.com", "m.example.com", "a.m.example.com", "example.org", "news.example.org", "com", "org"]
        var generator = SplitMix(seed: 7)
        for _ in 0..<300 {
            var base = Set(pool.filter { _ in generator.next() % 3 == 0 })
            var overlay = SiteOverlay()
            var choices: [(String, Bool)] = []
            for _ in 0..<12 {
                let site = pool[Int(generator.next() % UInt64(pool.count))]
                switch generator.next() % 4 {
                case 0:
                    // The regular set changes (a regular tab's choice, or the stored set loading).
                    base = Set(pool.filter { _ in generator.next() % 3 == 0 })
                    overlay.rebase(base)
                case 1:
                    overlay.insert(site, over: base)
                    choices.append((site, true))
                default:
                    overlay.removeEntries(covering: site, over: base)
                    choices.append((site, false))
                }
                let expected = replay(base, choices)
                #expect((overlay.isActive ? overlay.sites : base) == expected, "\(choices) over \(base)")
            }
        }
    }
}

/// A small seeded generator, so a failure repeats.
private struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
