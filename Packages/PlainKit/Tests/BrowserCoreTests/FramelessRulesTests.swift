import Foundation
import Testing
@testable import BrowserCore

/// Frameless mode's rules (docs/research/frameless-plan.md, section 2).
@Suite struct FramelessRulesTests {
    private func url(_ text: String) -> URL? { URL(string: text) }

    private var reading: FramelessState { FramelessState(url: url("https://site.example/a")) }

    /// Any web page, whatever it did to its fields and however far its load is.
    @Test func aWebPageMayHideItsControls() {
        #expect(FramelessRules.mayHide(reading))
        for change: (inout FramelessState) -> Void in [
            { $0.condition = .loading }, { $0.condition = .loading; $0.hasDrawn = false }, { $0.hasDrawn = false },
            { $0.isInPageField = true },
        ] { #expect(FramelessRules.mayHide(with(change))) }
        #expect(!FramelessRules.mayHide(with { $0.isKeyboardUp = true }), "somebody types")
        #expect(!FramelessRules.mayHide(with { $0.isInFront = false }), "nobody sees it")
        for condition in [PageCondition.loading, .loaded] {
            for address in [nil, "about:blank", "file:///a.html"] {
                #expect(!FramelessRules.mayHide(with { $0.condition = condition; $0.url = address.flatMap(url) }))
            }
        }
    }

    /// Only an assistive technology ends it. Whatever else needs the bars has them for a while.
    @Test func whatNeedsTheBarsIsAPause() {
        typealias Change = (inout FramelessState) -> Void
        let pauses: [(FramelessPause, Change)] = [
            (.page, { $0.url = nil }), (.page, { $0.url = URL(string: "about:blank") }),
            (.page, { $0.condition = .failed }), (.page, { $0.condition = .crashed }), (.page, { $0.condition = .awaitingResubmit }),
            (.screen, { $0.isCovered = true }), (.panes, { $0.hasOtherPane = true }), (.question, { $0.hasOpenQuestion = true }),
            (.field, { $0.isKeyboardUp = true }), (.field, { $0.isInPageField = true }), (.reader, { $0.isReaderOpen = true }),
        ]
        for (cause, change) in pauses {
            let state = with(change)
            #expect(FramelessRules.outcome(state) == .pause(cause))
            #expect(!FramelessRules.mayReturn(state))
            #expect(FramelessRules.mayHide(state) == state.isInPageField, "a push says more than a focus nobody types in")
            #expect(FramelessRules.outcome(with { change(&$0); $0.usesAssistiveTech = true }) == .end(.accessibility))
        }
        // Find has its own bar: it stays, but nothing begins under it.
        #expect(FramelessRules.outcome(with { $0.isFindOpen = true }) == .stay)
        #expect(!FramelessRules.mayHide(with { $0.isFindOpen = true }))
    }

    /// Another site, a load, and a link's new tab before it has an address.
    @Test func itStaysThroughEveryLoad() {
        for address in ["https://site.example/b", "https://other.example/", nil] {
            #expect(FramelessRules.outcome(with { $0.condition = .loading; $0.url = address.flatMap(url) }) == .stay)
        }
    }

    /// By itself it goes on only where there is something to see.
    @Test func itComesBackToAPageThatShowsSomething() {
        #expect(FramelessRules.mayReturn(reading))
        #expect(FramelessRules.mayReturn(with { $0.condition = .loading }))
        #expect(FramelessRules.mayReturn(with { $0.hasDrawn = false }), "loaded, and an empty page")
        #expect(!FramelessRules.mayReturn(with { $0.condition = .loading; $0.hasDrawn = false }))
        #expect(!FramelessRules.mayReturn(with { $0.isInFront = false }))
    }

    @Test func aQuestionNamesItsSiteByItsHost() {
        for site in ["https://site.example", "http://127.0.0.1:8080"] { #expect(FramelessRules.namesItsSite(site)) }
        for site in ["", "null", "://", "about:blank", "file:///"] { #expect(!FramelessRules.namesItsSite(site), "\(site)") }
    }

    /// Over a page alone, a question that names no site is asked by that page only.
    @Test func whoMayAskWithoutAName() {
        let page = FramelessOrigin(url("https://site.example/a")), other = FramelessOrigin(url("https://other.example"))
        let tab = TabID()
        func mayAsk(_ asker: TabID, _ origin: FramelessOrigin?, away: Bool = true, underSheet: Bool = false) -> Bool {
            FramelessRules.mayAsk(from: (asker, origin), over: (tab, page), barsAreAway: away, isUnderSheet: underSheet)
        }
        #expect(mayAsk(tab, page))
        #expect(!mayAsk(TabID(), page), "another tab's")
        #expect(!mayAsk(tab, other), "from the page before this one")
        #expect(!mayAsk(tab, page, underSheet: true), "no address to be seen")
        #expect(mayAsk(TabID(), other, away: false, underSheet: true), "with the bars here, as ever")
        #expect(!FramelessRules.mayAsk(from: (tab, page), over: nil, barsAreAway: true, isUnderSheet: false))
    }

    /// The certificate warning names its host itself, but its answer is for the tab whose address is seen.
    @Test func whereACertificateIsWarnedOf() {
        let tab = TabID()
        #expect(FramelessRules.mayWarn(of: tab, over: tab, barsAreAway: true, isUnderSheet: false))
        #expect(!FramelessRules.mayWarn(of: TabID(), over: tab, barsAreAway: true, isUnderSheet: false), "a tab that is not on screen")
        #expect(!FramelessRules.mayWarn(of: tab, over: tab, barsAreAway: true, isUnderSheet: true), "no address to be seen")
        #expect(!FramelessRules.mayWarn(of: tab, over: nil, barsAreAway: true, isUnderSheet: false))
        #expect(FramelessRules.mayWarn(of: TabID(), over: tab, barsAreAway: false, isUnderSheet: true), "with the bars here, as ever")
    }

    /// Only the input that closes the reader is no use of the bars.
    @Test func usingTheBarsInTheReaderCounts() {
        var use = FramelessControlUse()
        use.touched(at: 1)
        use.touched(at: 1)
        #expect(use.happened)
        use.forgiveNewest()
        #expect(!use.happened, "the tap that closed it, whoever reported it")
        use.touched(at: 2)
        var byKey = use
        use.touched(at: 3)
        use.forgiveNewest()
        #expect(use.happened, "one before it")
        byKey.keyPressed()
        byKey.forgiveNewest()
        #expect(byKey.happened, "closed by a key: the touch before was for something else")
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

    @Test func itComesBackOnceThePageIsQuiet() {
        var quiet = FramelessQuiet()
        func looks(_ offsets: [Double?]) -> [Bool] { offsets.map { quiet.look($0) } }
        #expect(looks([nil, nil, 10, nil, 10, 12, 12]) == [false, false, false, false, false, false, true])
    }

    @Test func aPageThatTakesTheKeysOverAndOverKeepsTheBarsForAWhile() {
        var pauses = FramelessPauses()
        let start = ContinuousClock.now, window = FixedChoices.framelessPauseWindow
        func another(after seconds: Double) -> ContinuousClock.Instant? { pauses.another(at: start + .seconds(seconds)) }
        #expect(another(after: 0) == nil && another(after: 5) == nil)
        #expect(another(after: 10) == start + .seconds(window), "the third: until the first is long enough ago")
        #expect(another(after: 11) == start + .seconds(5 + window))
        #expect(another(after: 11 + window) == nil)
    }

    @Test func pushEntersPastTheLineOrByAFlick() {
        let line = FixedChoices.framelessPushDistance, flick = FixedChoices.framelessPushFlick
        let whole = FramelessPush(from: 0, to: 2, length: 56)
        #expect(whole.enters(travel: line, speed: 0))
        #expect(!whole.enters(travel: line - 1, speed: flick - 1))
        #expect(whole.enters(travel: 5, speed: flick))
        #expect(!whole.enters(travel: line * 3, speed: -flick), "a flick back cancels")
        #expect(!whole.enters(travel: -5, speed: flick), "never past where it began")
    }

    /// The small pill goes on from where it stands, and back to there.
    @Test func pushMovesTheBarFromWhereItIs() {
        let pill = FramelessPush(from: 1, to: 2, length: 66, room: 40)
        #expect(pill.place(at: 0) == 1 && pill.place(at: 33) == 1.5)
        #expect(pill.place(at: -20) == 1, "turned back it stops where it began")
        #expect(pill.place(at: 200) == 2)
        #expect(FramelessPush(from: 0, to: 1, length: 0).place(at: 1) == 1, "a bar of no height")
    }

    /// Near the edge less is enough, and never as little as a slipping tap.
    @Test(arguments: [(80.0, 24.0), (30, 21), (20, 14), (6, 12)])
    func pushNearTheEdgeIsShorter(room: Double, distance: Double) {
        #expect(abs(FramelessPush(from: 1, to: 2, length: 66, room: room).distance - distance) < 0.001)
    }

    @Test func pushBelongsToThePageItBeganOn() throws {
        let origin = try #require(FramelessOrigin(reading.url))
        #expect(FramelessRules.pushGoesOn(reading, from: origin))
        #expect(!FramelessRules.pushGoesOn(with { $0.url = url("https://other.example/") }, from: origin))
        #expect(!FramelessRules.pushGoesOn(with { $0.isKeyboardUp = true }, from: origin))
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
