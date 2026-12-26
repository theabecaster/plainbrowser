import Foundation
import Testing
@testable import BrowserCore

/// Frameless mode's rules (docs/research/frameless-plan.md, section 2).
@Suite struct FramelessRulesTests {
    private func url(_ text: String) -> URL? { URL(string: text) }

    private var reading: FramelessState { FramelessState(url: url("https://site.example/a")) }

    @Test func aWebPageMayHideItsControls() {
        #expect(FramelessRules.mayHide(reading))
        #expect(!FramelessRules.mayHide(with { $0.isInFront = false }), "nobody sees it")
        #expect(!FramelessRules.mayHide(with { $0.url = nil }))
        #expect(!FramelessRules.mayHide(with { $0.url = url("about:blank") }))
        #expect(!FramelessRules.mayHide(with { $0.url = url("file:///a.html") }))
        #expect(FramelessRules.mayHide(with { $0.condition = .loading; $0.hasDrawn = false }), "however far its load is")
        #expect(FramelessRules.mayHide(with { $0.isInPageField = true }), "a push says more than a focus nobody types in")
        #expect(FramelessRules.mayReturn(reading) && FramelessRules.mayReturn(with { $0.condition = .loading }))
        #expect(!FramelessRules.mayReturn(with { $0.isInPageField = true }))
        #expect(!FramelessRules.mayReturn(with { $0.condition = .loading; $0.hasDrawn = false }))
        for condition in [PageCondition.failed, .crashed, .awaitingResubmit] {
            #expect(!FramelessRules.mayHide(with { $0.condition = condition }))
        }
    }

    /// What ends it also keeps it from beginning.
    @Test func endsAndDoesNotBegin() throws {
        let origin = try #require(FramelessOrigin(reading.url))
        typealias Change = (inout FramelessState) -> Void
        let ends: [(FramelessEnd, Change)] = [
            (.accessibility, { $0.usesAssistiveTech = true }),
            (.origin, { $0.url = URL(string: "https://other.example/") }),
            (.origin, { $0.url = nil }),
            (.page, { $0.condition = .failed }),
            (.page, { $0.condition = .crashed }),
            (.page, { $0.condition = .awaitingResubmit }),
            (.screen, { $0.isCovered = true }),
            (.panes, { $0.hasOtherPane = true }),
        ]
        let pauses: [(FramelessPause, Change)] = [
            (.question, { $0.hasOpenQuestion = true }), (.field, { $0.isKeyboardUp = true }), (.reader, { $0.isReaderOpen = true }),
        ]
        for (reason, change) in ends {
            let state = with(change)
            #expect(FramelessRules.outcome(state, origin: origin) == .end(reason))
            if reason != .origin || state.url == nil { #expect(!FramelessRules.mayHide(state)) }
            // Whatever else needs the bars, an end is one.
            for (_, pause) in pauses {
                #expect(FramelessRules.outcome(with { change(&$0); pause(&$0) }, origin: origin) == .end(reason))
            }
        }
        for (cause, change) in pauses {
            #expect(FramelessRules.outcome(with(change), origin: origin) == .pause(cause))
            #expect(!FramelessRules.mayHide(with(change)))
        }
        // Find has its own bar: it stays, but nothing begins under it.
        #expect(FramelessRules.outcome(with { $0.isFindOpen = true }, origin: origin) == .stay)
        #expect(!FramelessRules.mayHide(with { $0.isFindOpen = true }))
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

    /// Loading on the same site is no reason.
    @Test func staysOnTheSite() throws {
        let origin = try #require(FramelessOrigin(reading.url))
        let state = with {
            $0.condition = .loading
            $0.url = url("https://www.site.example/b?c#d")
        }
        #expect(FramelessRules.outcome(state, origin: origin) == .stay)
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

    @Test func itComesBackOnceThePageIsQuiet() {
        var quiet = FramelessQuiet()
        func looks(_ offsets: [Double?]) -> [Bool] { offsets.map { quiet.look($0) } }
        #expect(looks([nil, nil, 10, nil, 10, 12, 12]) == [false, false, false, false, false, false, true])
    }

    @Test func aPageThatTakesTheKeysOverAndOverKeepsTheBars() {
        var pauses = FramelessPauses()
        let start = ContinuousClock.now
        func comesBack(after seconds: Double) -> Bool { pauses.comesBack(at: start + .seconds(seconds)) }
        #expect(comesBack(after: 0) && comesBack(after: 5))
        #expect(!comesBack(after: 10), "the third within the time")
        #expect(comesBack(after: 10 + FixedChoices.framelessPauseWindow))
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
