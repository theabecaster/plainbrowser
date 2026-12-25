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
        #expect(!FramelessRules.mayOffer(with { $0.isInFront = false }), "nobody sees it")
        #expect(!FramelessRules.mayOffer(with { $0.url = nil }))
        #expect(!FramelessRules.mayOffer(with { $0.url = url("about:blank") }))
        #expect(!FramelessRules.mayOffer(with { $0.url = url("file:///a.html") }))
        #expect(FramelessRules.mayOffer(with { $0.condition = .loading }), "the last of its ads may take a minute more")
        #expect(!FramelessRules.mayOffer(with { $0.condition = .loading; $0.isReadable = false }))
        for condition in [PageCondition.failed, .crashed, .awaitingResubmit] {
            #expect(!FramelessRules.mayOffer(with { $0.condition = condition }))
        }
    }

    /// What ends it also keeps it from being offered.
    @Test func endsAndIsNotOffered() throws {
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
            (.question, { $0.hasOpenQuestion = true }), (.field, { $0.isPageFieldFocused = true }), (.reader, { $0.isReaderOpen = true }),
        ]
        for (reason, change) in ends {
            let state = with(change)
            #expect(FramelessRules.outcome(state, origin: origin) == .end(reason))
            if reason != .origin || state.url == nil { #expect(!FramelessRules.mayOffer(state)) }
            // Whatever else needs the bars, an end is one.
            for (_, pause) in pauses {
                #expect(FramelessRules.outcome(with { change(&$0); pause(&$0) }, origin: origin) == .end(reason))
            }
        }
        for (cause, change) in pauses {
            #expect(FramelessRules.outcome(with(change), origin: origin) == .pause(cause))
            #expect(!FramelessRules.mayOffer(with(change)))
        }
        // Find has its own bar: it stays, but is no moment for the icon.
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

    /// Loading on the same site, and a bar that is not away, are no reasons.
    @Test func staysOnTheSite() throws {
        let origin = try #require(FramelessOrigin(reading.url))
        let state = with {
            $0.condition = .loading
            $0.isBarAway = false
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

    /// The icon comes back over the bars once the page is ready, not while it loads or is typed in.
    @Test func offeredAgainOnceThePageIsReady() {
        #expect(FramelessRules.mayHide(with { $0.isBarAway = false }))
        #expect(!FramelessRules.mayHide(with { $0.condition = .loading; $0.isReadable = false }))
        #expect(!FramelessRules.mayHide(with { $0.isPageFieldFocused = true }))
        #expect(!FramelessRules.mayHide(with { $0.url = nil }))
    }

    /// Under a top bar: read as far past the band as hides the bottom bar.
    @Test func topBarAsksForReading() {
        let far = FixedChoices.chromeHideDistance
        #expect(FramelessRules.hasReadEnough(pastBand: far))
        #expect(!FramelessRules.hasReadEnough(pastBand: far - 1))
    }

    @Test func notOverTheEndOfAPage() {
        #expect(FramelessRules.isClearOfTheEnd(offset: 799, pageHeight: 2400, screenHeight: 800))
        #expect(!FramelessRules.isClearOfTheEnd(offset: 800, pageHeight: 2400, screenHeight: 800))
        #expect(!FramelessRules.isClearOfTheEnd(offset: 1600, pageHeight: 2400, screenHeight: 800))
        #expect(FramelessRules.isClearOfTheEnd(offset: 1500, pageHeight: 2399, screenHeight: 800), "one scroll of a short page lands there")
    }

    /// Once it was passed over a few times: a site is the same with `www.` or without, over http or https.
    @Test func iconComesOncePerSite() {
        var offers = FramelessOffers(), page = FramelessOffers.Page()
        func may(_ address: String, isPrivate: Bool = false) -> Bool {
            offers.mayOffer(on: FramelessOffers.Page(), at: url(address), isPrivate: isPrivate, habit: .eachSite)
        }
        #expect(may("http://www.site.example/a"))
        offers.seen(on: &page, at: url("http://www.site.example/a"), isPrivate: false, wholeTime: false)
        for same in ["https://site.example/b", "http://site.example:80/", "https://SITE.example:443/a#c"] { #expect(!may(same), "\(same)") }
        for other in ["https://shop.site.example/", "http://site.example:8080/", "https://site.example:80/"] { #expect(may(other), "\(other)") }
        #expect(!may("about:blank"))
        // Private tabs have their own memory, gone with the session.
        #expect(may("https://site.example/", isPrivate: true))
        offers.seen(on: &page, at: url("https://site.example/"), isPrivate: true, wholeTime: true)
        #expect(!may("https://site.example/", isPrivate: true))
        offers.privateSessionEnded()
        #expect(may("https://site.example/", isPrivate: true))
        #expect(!may("https://site.example/"))
    }

    /// A reload is a new page unless the icon stood its whole time there. Each tab's page is apart.
    @Test func iconComesOnEachNewPage() {
        var offers = FramelessOffers(), page = FramelessOffers.Page()
        let other = FramelessOffers.Page()
        func may(_ address: String, on page: FramelessOffers.Page) -> Bool { offers.mayOffer(on: page, at: url(address), isPrivate: false, habit: .eachPage) }
        #expect(may("https://site.example/a", on: page))
        offers.seen(on: &page, at: url("https://site.example/a"), isPrivate: false, wholeTime: false)
        #expect(!may("https://site.example/a", on: page))
        #expect(!may("https://site.example/feed/2", on: page), "the same document")
        #expect(may("https://site.example/b", on: other))
        page = FramelessOffers.Page()
        #expect(may("https://site.example/a", on: page), "searched again")
        offers.seen(on: &page, at: url("https://site.example/a"), isPrivate: false, wholeTime: true)
        page = FramelessOffers.Page()
        #expect(!may("https://site.example/a", on: page), "it stood there already")
        #expect(!offers.mayOffer(on: other, at: url("https://new.example/"), isPrivate: false, habit: .never))
    }

    /// A page that moves it away over and over gets it once more for each pause of the reader's, and uses nothing up.
    @Test func aPageThatKeepsMovingDoesNotMakeItBlink() {
        let address = url("https://site.example/a")
        var offers = FramelessOffers(), page = FramelessOffers.Page()
        func comesAgain() -> Bool { page.disturbed() }
        for _ in 0...FixedChoices.framelessButtonShowings {
            page.read()
            page.shown()
            #expect(comesAgain(), "it comes again by itself")
            page.shown()
            #expect(!comesAgain(), "once: then the reader scrolls first")
            #expect(offers.mayOffer(on: page, at: address, isPrivate: false, habit: .eachPage), "and nothing is used up")
        }
        offers.seen(on: &page, at: address, isPrivate: false, wholeTime: false)
        page.read()
        #expect(!comesAgain(), "it was seen")
    }

    /// Too short to be read, it has the page's next pauses.
    @Test(arguments: [FramelessIconHabit.eachSite, .eachPage]) func iconComesAgainUntilItWasSeen(habit: FramelessIconHabit) {
        let address = url("https://site.example/a"), offers = FramelessOffers()
        var page = FramelessOffers.Page()
        for _ in 1...FixedChoices.framelessButtonShowings {
            #expect(offers.mayOffer(on: page, at: address, isPrivate: false, habit: habit))
            page.shown()
        }
        #expect(!offers.mayOffer(on: page, at: address, isPrivate: false, habit: habit))
        #expect(offers.mayOffer(on: FramelessOffers.Page(), at: address, isPrivate: false, habit: habit), "loaded again")
    }

    @Test @MainActor func iconGivesUpOncePassedOver() throws {
        let suite = "FramelessIconRecordTests"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let record = FramelessIconRecord(defaults: defaults)
        func passOver(_ times: Int) { for _ in 0..<times { record.ignored(record.shown()) } }
        let few = FixedChoices.framelessIgnoredLimit, many = FixedChoices.framelessIgnoredLimitForGood
        passOver(few - 1)
        #expect(record.habit == .eachPage && !record.wasTaken)
        // Taken: from the start again, and what another window still showed is void.
        let elsewhere = record.shown()
        record.taken()
        record.ignored(elsewhere)
        passOver(few - 1)
        #expect(record.habit == .eachPage && record.wasTaken)
        passOver(1)
        #expect(record.habit == .eachSite)
        passOver(many - few - 1)
        #expect(record.habit == .eachSite)
        passOver(1)
        #expect(record.habit == .never)
        #expect(FramelessIconRecord(defaults: defaults).habit == .never, "kept on this device")
        record.taken()
        #expect(record.habit == .eachPage, "a take starts the row again")
        defaults.removePersistentDomain(forName: suite)
        passOver(few)
        #expect(record.habit == .eachSite, "the same for someone who never took it")
    }

    @Test func theIconComesBackOnceWhereItIsOwed() {
        var owed = FramelessReturn()
        #expect(!owed.isDue(reading), "nothing is owed")
        for end in FramelessEnd.allCases where ![.origin, .page].contains(end) {
            owed.ended(end, on: FramelessOrigin(reading.url))
            #expect(owed == FramelessReturn(), "the person's own end, or a pause, \(end)")
        }
        owed.documentArrived()
        #expect(!owed.isDue(reading), "nor on just any page")
        // On another site: once its page is there and seen, wherever the bar is.
        let other = with { $0.url = url("https://other.example/"); $0.isBarAway = false }
        owed.ended(.origin, on: FramelessOrigin(reading.url))
        #expect(!owed.isDue(reading) && !owed.isDue(other), "not on the page that is left, however ready it looks")
        owed.documentArrived()
        #expect(!owed.isDue(with { $0.condition = .loading; $0.isReadable = false }))
        #expect(!owed.isDue(with { $0.isInFront = false }), "it waits for a window that is seen")
        #expect(owed.isDue(other))
        owed.documentArrived()
        #expect(owed == FramelessReturn(), "one more page ends it")
        // That page never came: the next one, whichever it is, owes nothing.
        owed.ended(.origin, on: FramelessOrigin(reading.url))
        owed.documentIsNotComing()
        owed.documentArrived()
        #expect(!owed.isDue(other) && owed == FramelessReturn())
        // A page that died still says that it is loaded: the return waits for its reload, on the same site.
        owed.ended(.page, on: FramelessOrigin(reading.url))
        #expect(!owed.isDue(reading))
        owed.documentIsNotComing()
        owed.documentArrived()
        #expect(!owed.isDue(with { $0.condition = .failed }) && !owed.isDue(other))
        #expect(owed.isDue(reading))
        owed.drop()
        #expect(owed == FramelessReturn(), "where it was is forgotten with it")
    }

    @Test func theIconGoesOnceThePageHasMovedUnderIt() {
        let place = FramelessPlace(offset: CGPoint(x: 0, y: 500), zoom: 1)
        #expect(!place.isLeft(at: FramelessPlace(offset: CGPoint(x: -9, y: 509), zoom: 1)), "a slipping tap")
        #expect(place.isLeft(at: FramelessPlace(offset: CGPoint(x: 0, y: 489), zoom: 1)))
        #expect(place.isLeft(at: FramelessPlace(offset: CGPoint(x: 11, y: 500), zoom: 1)), "sideways too")
        #expect(place.isLeft(at: FramelessPlace(offset: place.offset, zoom: 1.1)))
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
        #expect(FramelessRules.pushGoesOn(with { $0.isBarAway = false }, from: origin))
        #expect(!FramelessRules.pushGoesOn(with { $0.url = url("https://other.example/") }, from: origin))
        #expect(!FramelessRules.pushGoesOn(with { $0.condition = .loading; $0.isReadable = false }, from: origin))
        #expect(!FramelessRules.pushGoesOn(with { $0.isPageFieldFocused = true }, from: origin))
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
