import Foundation
import Testing
@testable import BrowserCore

/// Frameless mode's rules (docs/research/frameless-plan.md, section 2).
@Suite struct FramelessRulesTests {
    private func url(_ text: String) -> URL? { URL(string: text) }

    private var reading: FramelessState { FramelessState(url: url("https://site.example/a"), isBarAway: true) }

    @Test func offeredWhileReadingAWebPage() {
        #expect(FramelessRules.mayOffer(reading))
        #expect(!FramelessRules.mayOffer(with { $0.isBarAway = false }))
        #expect(!FramelessRules.mayOffer(with { $0.url = nil }))
        #expect(!FramelessRules.mayOffer(with { $0.url = url("about:blank") }))
        #expect(!FramelessRules.mayOffer(with { $0.url = url("file:///a.html") }))
        for condition in [PageCondition.loading, .failed, .crashed, .awaitingResubmit] {
            #expect(!FramelessRules.mayOffer(with { $0.condition = condition }))
        }
    }

    /// What ends it also keeps it from being offered.
    @Test func endsAndIsNotOffered() throws {
        let origin = try #require(FramelessOrigin(reading.url))
        let cases: [(FramelessEnd, (inout FramelessState) -> Void)] = [
            (.accessibility, { $0.usesAssistiveTech = true }),
            (.origin, { $0.url = URL(string: "https://other.example/") }),
            (.origin, { $0.url = nil }),
            (.page, { $0.condition = .failed }),
            (.page, { $0.condition = .crashed }),
            (.page, { $0.condition = .awaitingResubmit }),
            (.field, { $0.isPageFieldFocused = true }),
            (.screen, { $0.isCovered = true }),
            (.panes, { $0.hasOtherPane = true }),
        ]
        for (reason, change) in cases {
            let state = with(change)
            #expect(FramelessRules.ending(state, origin: origin) == reason)
            if reason != .origin || state.url == nil { #expect(!FramelessRules.mayOffer(state)) }
        }
    }

    /// Loading on the same site, and a bar that is not away, are no reasons.
    @Test func staysOnTheSite() throws {
        let origin = try #require(FramelessOrigin(reading.url))
        let state = with {
            $0.condition = .loading
            $0.isBarAway = false
            $0.url = url("https://www.site.example/b?c#d")
        }
        #expect(FramelessRules.ending(state, origin: origin) == nil)
    }

    @Test func originIsSchemeHostAndPort() throws {
        let cases: [(String, String, Bool)] = [
            ("https://site.example/a", "https://site.example/b", true),
            ("https://www.site.example/", "https://site.example/", true),
            ("https://site.example/", "https://WWW.Site.example:443/", true),
            ("http://site.example/", "https://site.example/", true),
            ("https://site.example/", "http://site.example/", false),
            ("https://site.example/", "https://shop.site.example/", false),
            ("https://site.example/", "https://site.example.evil.example/", false),
            ("https://site.example/", "https://site.example:8443/", false),
            ("http://site.example:8080/", "https://site.example/", false),
            ("https://www.www.site.example/", "https://site.example/", false),
            ("https://site.example/", "about:blank", false),
        ]
        for (from, to, stays) in cases {
            let origin = try #require(FramelessOrigin(url(from)))
            #expect(origin.covers(url(to)) == stays, "\(from) to \(to)")
        }
    }

    /// The move to https counts once it has committed, and there is no way back from it.
    @Test func anUpgradeNeverGoesBack() throws {
        let plain = try #require(FramelessOrigin(url("http://site.example/")))
        let secure = plain.committed(url("https://www.site.example/a"))
        #expect(secure.covers(url("https://site.example/b")))
        #expect(!secure.covers(url("http://site.example/")))
        #expect(secure.committed(url("http://site.example/")) == secure)
        #expect(plain.committed(url("http://site.example/b")) == plain)
        #expect(plain.committed(url("https://other.example/")) == plain)
    }

    @Test func aLayoutWithASplitOrAnotherBarEndsIt() {
        #expect(FramelessRules.ending(keepsBarKind: true, showsSplit: false) == nil)
        #expect(FramelessRules.ending(keepsBarKind: true, showsSplit: true) == .panes)
        #expect(FramelessRules.ending(keepsBarKind: false, showsSplit: false) == .barKind)
    }

    /// The icon comes back over the bars once the page is ready, not while it loads or is typed in.
    @Test func offeredAgainOnceThePageIsReady() {
        #expect(FramelessRules.mayOfferAgain(with { $0.isBarAway = false }))
        #expect(!FramelessRules.mayOfferAgain(with { $0.condition = .loading }))
        #expect(!FramelessRules.mayOfferAgain(with { $0.isPageFieldFocused = true }))
        #expect(!FramelessRules.mayOfferAgain(with { $0.url = nil }))
    }

    /// Under a top bar: a page of two screens, read as far past the band as hides the bottom bar.
    @Test func topBarAsksForReading() {
        let far = FixedChoices.chromeHideDistance
        #expect(FramelessRules.hasReadEnough(pastBand: far, pageHeight: 1600, screenHeight: 800))
        #expect(!FramelessRules.hasReadEnough(pastBand: far - 1, pageHeight: 1600, screenHeight: 800))
        #expect(!FramelessRules.hasReadEnough(pastBand: far, pageHeight: 1599, screenHeight: 800))
        #expect(!FramelessRules.hasReadEnough(pastBand: far, pageHeight: 0, screenHeight: 0))
    }

    @Test func iconComesOncePerHideAndTwicePerPage() {
        var offers = FramelessOffers()
        #expect(offers.mayOffer)
        offers.offered()
        #expect(!offers.mayOffer, "not again while the bar stays away")
        offers.barCameBack()
        #expect(offers.mayOffer)
        offers.offered()
        offers.barCameBack()
        #expect(!offers.mayOffer, "ignored twice on this page")
        offers.pageChanged()
        #expect(offers.mayOffer)
        offers.offered()
        offers.taken()
        offers.barCameBack()
        offers.offered()
        offers.barCameBack()
        #expect(offers.mayOffer, "an offer taken is not an ignored one")
    }

    @Test func hintShowsUntilItWasReadAndTheEdgeUsed() throws {
        let suite = "FramelessRulesTests"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(FramelessHintRecord.mayShow(in: defaults))
        // A tap on the edge before the hint could be read, and every other way back, teach nothing.
        FramelessHintRecord.cameBack(.edge, wasRead: false, in: defaults)
        for end in FramelessEnd.allCases where end != .edge { FramelessHintRecord.cameBack(end, wasRead: true, in: defaults) }
        #expect(FramelessHintRecord.mayShow(in: defaults))
        // What the first builds noted for any tap no longer counts, and is gone.
        defaults.set(true, forKey: FramelessHintRecord.retiredKey)
        #expect(FramelessHintRecord.mayShow(in: defaults))
        #expect(defaults.object(forKey: FramelessHintRecord.retiredKey) == nil)
        FramelessHintRecord.cameBack(.edge, wasRead: true, in: defaults)
        #expect(!FramelessHintRecord.mayShow(in: defaults))
    }

    private func with(_ change: (inout FramelessState) -> Void) -> FramelessState {
        var state = reading
        change(&state)
        return state
    }
}
