import BrowserCore
import Foundation
import Testing

/// A typed address whose site can't be found: which sites Plain offers, which it opens by itself,
/// and the rule that a guess never opens a lookalike (docs/decisions.md, "An address that can't be
/// found: correct, suggest or search").
@Suite struct HostCorrectionTests {
    private typealias C = HostCorrection.Candidate

    // MARK: Endings

    @Test func aMistypedEndingIsFixedAndSure() {
        #expect(HostCorrection.candidates(for: "developer.apple.clm").first
            == C(host: "developer.apple.com", confidence: .go, reason: .ending))
        for (typed, meant) in [
            ("example.con", "example.com"), ("example.cmo", "example.com"), ("example.ocm", "example.com"),
            ("example.comm", "example.com"), ("mozilla.ogr", "mozilla.org"), ("example.nte", "example.net"),
            ("www.example.xom", "www.example.com"),
        ] {
            let first = HostCorrection.candidates(for: typed).first
            #expect(first?.host == meant, "\(typed)")
            #expect(first?.confidence == .go, "\(typed)")
        }
    }

    @Test func aRealEndingThatMayBeMistypedIsOnlyOffered() {
        // `.co` is Colombia's: a name under it can exist.
        #expect(HostCorrection.candidates(for: "developer.apple.co").map(\.host) == ["developer.apple.com"])
        #expect(HostCorrection.candidates(for: "developer.apple.co").allSatisfy { $0.confidence == .suggest })
        #expect(HostCorrection.candidates(for: "shop.example.cm").first?.confidence == .suggest)
    }

    @Test func aMissingDotIsOnlyOffered() {
        let fixes = HostCorrection.candidates(for: "www.applecom")
        #expect(fixes.first?.host == "www.apple.com")
        // Where the name ends is a guess: `www.intercom` is not `inter.com`.
        #expect(fixes.allSatisfy { $0.confidence == .suggest })
    }

    @Test func anEndingFixChangesOnlyTheEnding() {
        for typed in ["a.b.example.clm", "login.secure-bank.con", "xn--80ak6aa92e.ogr"] {
            for candidate in HostCorrection.candidates(for: typed) where candidate.reason == .ending {
                let before = typed.split(separator: ".").dropLast()
                let after = candidate.host.split(separator: ".").dropLast()
                #expect(Array(before) == Array(after), "\(typed) → \(candidate.host)")
            }
        }
    }

    // MARK: Visited and well-known sites

    @Test func aVisitedSiteOneKeyAwayIsSure() {
        let known: Set = ["github.com", "news.ycombinator.com"]
        #expect(HostCorrection.candidates(for: "githb.com", known: known).first
            == C(host: "github.com", confidence: .go, reason: .visited))
        #expect(HostCorrection.candidates(for: "news.ycombniator.com", known: known).first?.host == "news.ycombinator.com")
        #expect(HostCorrection.candidates(for: "www.githbu.com", known: ["www.github.com"]).first?.host == "www.github.com")
        // Compared without `www.`, but the site opened is the host exactly as visited, never one
        // made from it: `www.customer.com` visited is no reason to open `customer.com`.
        let customer = HostCorrection.candidates(for: "custmer.com", known: ["www.customer.com"])
        #expect(customer.first == C(host: "www.customer.com", confidence: .go, reason: .visited))
        #expect(!customer.contains { $0.host == "customer.com" })
        // Two keys away is someone else's site.
        #expect(HostCorrection.candidates(for: "gthb.com", known: known).isEmpty)
    }

    @Test func noHistoryMeansNoVisitedCandidate() {
        // A private tab passes no known hosts: only the ending rules apply.
        #expect(HostCorrection.candidates(for: "githb.com").allSatisfy { $0.reason != .visited })
        #expect(HostCorrection.candidates(for: "githb.com").first?.confidence != .go)
    }

    @Test func aWellKnownSiteIsOnlyOffered() {
        let typo = HostCorrection.candidates(for: "developer.aple.com")
        #expect(typo == [C(host: "developer.apple.com", confidence: .suggest, reason: .wellKnown)])
        #expect(HostCorrection.candidates(for: "wikipeida.org").first?.host == "wikipedia.org")
        #expect(HostCorrection.candidates(for: "wikipeida.org").first?.confidence == .suggest)
    }

    @Test func shortNamesAreNotCompared() {
        // One key from `x.com` or `bbc.com` is too many other names.
        #expect(HostCorrection.candidates(for: "bbb.com", known: ["bbc.com"]).isEmpty)
    }

    // MARK: Never the wrong site

    @Test func aLookalikeNeverOpensByItself() {
        // Typos of big sites are offered, never taken: `paypa1.com` and the like resolve to
        // someone else, so Plain never guesses between names by itself.
        for typed in ["paypai.com", "gooogle.com", "arnazon.com", "faceb00k.com", "rnicrosoft.com"] {
            let candidates = HostCorrection.candidates(for: typed)
            #expect(candidates.allSatisfy { $0.confidence == .suggest }, "\(typed)")
            let resolving = Set(candidates.map(\.host))
            #expect(!{ if case .go = HostCorrection.outcome(for: candidates, resolving: resolving) { true } else { false } }(), "\(typed)")
        }
    }

    @Test func twoSureAnswersThatDifferAreBothOnlyOffered() {
        // `example.cm` (visited) and `example.com` (the ending fixed) are both one step from
        // `example.cpm`: neither is sure.
        let candidates = HostCorrection.candidates(for: "example.cpm", known: ["example.cm"])
        #expect(Set(candidates.map(\.host)) == ["example.com", "example.cm"])
        #expect(candidates.allSatisfy { $0.confidence == .suggest })
        #expect(HostCorrection.outcome(for: candidates, resolving: ["example.com", "example.cm"])
            == .suggest(["example.com", "example.cm"]))
    }

    @Test func aVisitedSiteThatIsAlsoTheEndingFixStaysSure() {
        let candidates = HostCorrection.candidates(for: "github.con", known: ["github.com"])
        #expect(candidates == [C(host: "github.com", confidence: .go, reason: .ending)])
    }

    // MARK: Outcome

    @Test func theOutcomeFollowsWhatResolves() {
        let sure = [C(host: "developer.apple.com", confidence: .go, reason: .ending)]
        #expect(HostCorrection.outcome(for: sure, resolving: ["developer.apple.com"]) == .go("developer.apple.com"))
        // A sure fix that doesn't resolve is no fix.
        #expect(HostCorrection.outcome(for: sure, resolving: []) == .search)
        let offered = [C(host: "developer.apple.com", confidence: .suggest, reason: .ending)]
        #expect(HostCorrection.outcome(for: offered, resolving: ["developer.apple.com"]) == .suggest(["developer.apple.com"]))
        // A sure one beside an offered one that also resolves: the person picks.
        let both = sure + [C(host: "developer.apple.co.uk", confidence: .suggest, reason: .wellKnown)]
        #expect(HostCorrection.outcome(for: both, resolving: ["developer.apple.com", "developer.apple.co.uk"])
            == .suggest(["developer.apple.com", "developer.apple.co.uk"]))
        #expect(HostCorrection.outcome(for: both, resolving: ["developer.apple.com"]) == .go("developer.apple.com"))
        // Nothing likely: search. A private name: the error page.
        #expect(HostCorrection.outcome(for: [], resolving: []) == .search)
        #expect(HostCorrection.outcome(for: sure, resolving: ["developer.apple.com"], isPublicName: false) == .showError)
        // At most three.
        let many = (1...5).map { C(host: "site\($0).com", confidence: .suggest, reason: .wellKnown) }
        #expect(HostCorrection.outcome(for: many, resolving: Set(many.map(\.host))) == .suggest(["site1.com", "site2.com", "site3.com"]))
    }

    @Test func privateAndLocalNamesAreNeverCorrectedOrSearched() {
        func url(_ s: String) -> URL { URL(string: s)! }
        #expect(HostCorrection.isPublicName(url("https://developer.apple.clm/documentation")))
        #expect(HostCorrection.isPublicName(url("http://example.com")))
        #expect(!HostCorrection.isPublicName(url("http://192.168.1.159")))
        #expect(!HostCorrection.isPublicName(url("http://localhost:8080")))
        #expect(!HostCorrection.isPublicName(url("https://example.com:8443")))
        #expect(!HostCorrection.isPublicName(url("http://printer.local")))
        #expect(!HostCorrection.isPublicName(url("http://router.lan")))
        #expect(!HostCorrection.isPublicName(url("https://buildbox.tail1234.ts.net")))
        #expect(!HostCorrection.isPublicName(url("http://intranet")))
        #expect(!HostCorrection.isPublicName(url("about:blank")))
        #expect(!HostCorrection.isPublicName(url("ftp://example.com")))
        // An ending of a private network's own: never searched.
        #expect(!HostCorrection.isPublicName(url("http://build.team/")))
        #expect(!HostCorrection.isPublicName(url("http://build.team1/")))
        // A password never goes into a search or to another host.
        #expect(!HostCorrection.isPublicName(url("https://alice:secret@unresolvable-host.com/")))
        #expect(HostCorrection.isPublicName(url("https://plaintest-zqxv.com")))
        #expect(HostCorrection.isPublicName(url("https://example.co.uk")))
    }

    @Test func oneEdit() {
        #expect(HostCorrection.isOneEdit("github", "githb"))
        #expect(HostCorrection.isOneEdit("github", "gihtub"))
        #expect(HostCorrection.isOneEdit("github", "githubb"))
        #expect(HostCorrection.isOneEdit("github", "gitxub"))
        #expect(HostCorrection.isOneEdit("a", ""))
        #expect(!HostCorrection.isOneEdit("github", "github"))
        #expect(!HostCorrection.isOneEdit("github", "gthb"))
        #expect(!HostCorrection.isOneEdit("github", "hitgub"))
        #expect(!HostCorrection.isOneEdit("abcd", "badc"))
    }

    @Test func theCorrectedAddressKeepsEverythingButTheHost() {
        let typed = URL(string: "https://developer.apple.clm/documentation/swiftui?x=1#top")!
        #expect(HostCorrection.url(typed, withHost: "developer.apple.com")?.absoluteString
            == "https://developer.apple.com/documentation/swiftui?x=1#top")
    }
}
