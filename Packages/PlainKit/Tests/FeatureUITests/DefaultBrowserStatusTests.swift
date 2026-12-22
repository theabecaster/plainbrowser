import BrowserCore
import Foundation
import os
import Testing
@testable import FeatureUI

/// When Plain asks the system whether it is the default browser, and what the answer does to the
/// offers. The system call is injected; `.serialized` because the ask is one at a time per process.
@Suite(.serialized) struct DefaultBrowserStatusTests {
    private func freshDefaults() -> UserDefaults {
        let name = "DefaultBrowserStatusTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        // The later asks wait for the setup update intro.
        UpdateIntroGate.markSeen(.setup, defaults: defaults)
        return defaults
    }

    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    /// Counts the system calls and gives the answers in order.
    private nonisolated final class FakeSystem: Sendable {
        private let state: OSAllocatedUnfairLock<(answers: [DefaultBrowserStatus.Reading], calls: Int)>
        init(_ answers: [DefaultBrowserStatus.Reading]) { state = OSAllocatedUnfairLock(initialState: (answers, 0)) }
        var calls: Int { state.withLock { $0.calls } }
        func read() -> DefaultBrowserStatus.Reading {
            state.withLock { state in
                state.calls += 1
                return state.answers.isEmpty ? .unavailable : state.answers.removeFirst()
            }
        }
    }

    @Test func asksOnceThenKeepsTheAnswerUntilItIsOld() async {
        let defaults = freshDefaults()
        let system = FakeSystem([.notDefault, .notDefault])
        let start = start
        #expect(DefaultBrowserStatus.cached(defaults: defaults) == nil)
        #expect(await DefaultBrowserStatus.refreshIfDue(asking: true, now: { start }, defaults: defaults, read: system.read))
        #expect(DefaultBrowserStatus.cached(defaults: defaults) == false)
        // A day later: the answer stands, no call.
        let dayLater = start.addingTimeInterval(24 * 60 * 60)
        #expect(!(await DefaultBrowserStatus.refreshIfDue(asking: true, now: { dayLater }, defaults: defaults, read: system.read)))
        // Past the recheck interval: asked again.
        let old = start.addingTimeInterval(FixedChoices.defaultBrowserRecheckInterval)
        #expect(await DefaultBrowserStatus.refreshIfDue(asking: true, now: { old }, defaults: defaults, read: system.read))
        #expect(system.calls == 2)
    }

    @Test func neverAsksWhenTheOffersCannotShow() async {
        let defaults = freshDefaults()
        let system = FakeSystem([.isDefault])
        #expect(!(await DefaultBrowserStatus.refreshIfDue(asking: false, defaults: defaults, read: system.read)))
        #expect(system.calls == 0)
        // The asks are over, or Plain Dev: nothing to ask for.
        DefaultBrowserPrompts.retireAsks(defaults: defaults)
        #expect(!DefaultBrowserPrompts.asksSystem(arguments: [], defaults: defaults, entitled: true))
        #expect(!DefaultBrowserPrompts.asksSystem(arguments: [], defaults: freshDefaults(), entitled: false))
    }

    /// "Is the default" retires the later asks for good, and drops the intro's offer;
    /// a later "not the default" (switched away) never brings it back, because Plain stops asking.
    @Test func beingTheDefaultRetiresTheCardForGood() async {
        let defaults = freshDefaults()
        let system = FakeSystem([.isDefault])
        #expect(await DefaultBrowserStatus.refreshIfDue(asking: true, defaults: defaults, read: system.read))
        #expect(defaults.bool(forKey: DefaultBrowserAsks.overKey))
        #expect(DefaultBrowserPrompts.laterAsk(arguments: [], defaults: defaults, introSeenThisLaunch: false, entitled: true) == nil)
        #expect(!DefaultBrowserPrompts.offersIntroStep(arguments: [], defaults: defaults, entitled: true))
        #expect(!DefaultBrowserPrompts.asksSystem(arguments: [], defaults: defaults, entitled: true))
    }

    /// Back from Settings after Set as Default Browser: asked at once, even with a fresh answer.
    @Test func asksOnTheReturnFromSettings() async {
        let defaults = freshDefaults()
        let start = start
        DefaultBrowserStatus.record(.notDefault, now: start, defaults: defaults)
        #expect(!DefaultBrowserStatus.isDue(now: start.addingTimeInterval(60), defaults: defaults))
        DefaultBrowserStatus.markAskOnReturn(now: start.addingTimeInterval(30), defaults: defaults)
        #expect(DefaultBrowserStatus.isDue(now: start.addingTimeInterval(60), defaults: defaults))
        // An answer read before Settings opened doesn't count as the one on the return.
        DefaultBrowserStatus.record(.notDefault, now: start.addingTimeInterval(40), askedAt: start.addingTimeInterval(20), defaults: defaults)
        #expect(DefaultBrowserStatus.isDue(now: start.addingTimeInterval(60), defaults: defaults))
        let system = FakeSystem([.isDefault])
        let later = start.addingTimeInterval(60)
        #expect(await DefaultBrowserStatus.refreshIfDue(asking: true, now: { later }, defaults: defaults, read: system.read))
        #expect(defaults.bool(forKey: DefaultBrowserAsks.overKey))
        #expect(defaults.object(forKey: DefaultBrowserStatus.askOnReturnKey) == nil)
    }

    /// Rate-limited: the last answer stands (with none, no card: Plain may well be the default),
    /// and Plain waits for the system's retry date, even for the return from Settings.
    @Test func rateLimitKeepsTheLastAnswerAndWaits() async {
        let defaults = freshDefaults()
        let start = start
        let retry = start.addingTimeInterval(30 * 24 * 60 * 60)
        let system = FakeSystem([.rateLimited(retry: retry), .notDefault])
        #expect(await DefaultBrowserStatus.refreshIfDue(asking: true, now: { start }, defaults: defaults, read: system.read))
        #expect(DefaultBrowserStatus.cached(defaults: defaults) == nil)
        #expect(DefaultBrowserPrompts.laterAsk(arguments: [], defaults: defaults, introSeenThisLaunch: false, entitled: true) == nil)
        DefaultBrowserStatus.markAskOnReturn(now: start, defaults: defaults)
        #expect(!DefaultBrowserStatus.isDue(now: retry.addingTimeInterval(-1), defaults: defaults))
        #expect(DefaultBrowserStatus.isDue(now: retry, defaults: defaults))
        #expect(await DefaultBrowserStatus.refreshIfDue(asking: true, now: { retry }, defaults: defaults, read: system.read))
        #expect(DefaultBrowserStatus.cached(defaults: defaults) == false)
        #expect(defaults.object(forKey: DefaultBrowserStatus.retryAtKey) == nil)
    }

    /// No retry date, or another failure: a fixed wait, and the cached answer is kept.
    @Test func otherFailuresWaitTheFallback() {
        let defaults = freshDefaults()
        DefaultBrowserStatus.record(.notDefault, now: start, defaults: defaults)
        let later = start.addingTimeInterval(FixedChoices.defaultBrowserRecheckInterval)
        DefaultBrowserStatus.record(.unavailable, now: later, defaults: defaults)
        #expect(DefaultBrowserStatus.cached(defaults: defaults) == false)
        #expect(!DefaultBrowserStatus.isDue(now: later.addingTimeInterval(60), defaults: defaults))
        #expect(DefaultBrowserStatus.isDue(now: later.addingTimeInterval(FixedChoices.defaultBrowserRetryFallback), defaults: defaults))
        DefaultBrowserStatus.record(.rateLimited(retry: nil), now: later, defaults: defaults)
        #expect(!DefaultBrowserStatus.isDue(now: later.addingTimeInterval(60), defaults: defaults))
    }

    /// TestFlight, 2026-12-07: the card showed on a phone where Plain already was the default.
    /// A read that failed with no answer before it shows no card; only "not the default" does.
    @Test func aFailedReadWithNoAnswerShowsNoCard() async {
        let defaults = freshDefaults()
        let start = start
        let system = FakeSystem([.unavailable, .notDefault])
        #expect(await DefaultBrowserStatus.refreshIfDue(asking: true, now: { start }, defaults: defaults, read: system.read))
        #expect(DefaultBrowserPrompts.laterAsk(arguments: [], defaults: defaults, introSeenThisLaunch: false, entitled: true) == nil)
        let later = start.addingTimeInterval(FixedChoices.defaultBrowserRetryFallback)
        #expect(await DefaultBrowserStatus.refreshIfDue(asking: true, now: { later }, defaults: defaults, read: system.read))
        #expect(DefaultBrowserPrompts.laterAsk(arguments: [], defaults: defaults, introSeenThisLaunch: false, entitled: true) == .first)
    }

    /// A stale "not the default" (Plain picked in Settings without the card) is asked again after
    /// the recheck interval, but the scheduled asks stop at `defaultBrowserScheduledAnswers` a
    /// year, so the return from Settings always has the system's remaining answers.
    @Test func aStaleAnswerIsAskedAgainWithinTheYearsBudget() async {
        let defaults = freshDefaults()
        let start = start
        let system = FakeSystem([.notDefault, .notDefault, .notDefault, .notDefault])
        #expect(await DefaultBrowserStatus.refreshIfDue(asking: true, now: { start }, defaults: defaults, read: system.read))
        let month = start.addingTimeInterval(30 * 24 * 60 * 60)
        #expect(DefaultBrowserStatus.isDue(now: month, defaults: defaults), "a 30-day-old answer is asked again")
        #expect(await DefaultBrowserStatus.refreshIfDue(asking: true, now: { month }, defaults: defaults, read: system.read))
        // Two answers this year: the next month's recheck waits, the return from Settings doesn't.
        let twoMonths = month.addingTimeInterval(FixedChoices.defaultBrowserRecheckInterval)
        #expect(!DefaultBrowserStatus.isDue(now: twoMonths, defaults: defaults))
        DefaultBrowserStatus.markAskOnReturn(now: twoMonths, defaults: defaults)
        #expect(DefaultBrowserStatus.isDue(now: twoMonths, defaults: defaults))
        let back = twoMonths.addingTimeInterval(60)
        #expect(await DefaultBrowserStatus.refreshIfDue(asking: true, now: { back }, defaults: defaults, read: system.read))
        // Answers count for a year: just under a year on, three still do; once the first two
        // leave, one is left and the recheck asks again.
        let day = TimeInterval(24 * 60 * 60)
        #expect(!DefaultBrowserStatus.isDue(now: start.addingTimeInterval(DefaultBrowserStatus.budgetSpan - day), defaults: defaults))
        #expect(DefaultBrowserStatus.isDue(now: month.addingTimeInterval(DefaultBrowserStatus.budgetSpan + day), defaults: defaults))
        #expect(system.calls == 3)
    }

    /// iOS sends another app's web links only to the default browser: one arriving retires the
    /// card and records "is the default" without a system call. Plain's own links, a Mac, a
    /// build without the entitlement and an isolated test run don't count.
    @Test func aWebLinkFromAnotherAppRetiresTheCard() {
        let defaults = freshDefaults()
        let web = URL(string: "https://example.com/a")!
        DefaultBrowserStatus.record(.notDefault, now: start, defaults: defaults)
        #expect(DefaultBrowserPrompts.laterAsk(arguments: [], defaults: defaults, introSeenThisLaunch: false, entitled: true) == .first)
        let own = [URL(string: "plainbrowser://open?url=https%3A%2F%2Fexample.com")!, URL(string: "plainbrowser.dev://tabs")!]
        #expect(!DefaultBrowserStatus.recordLinkFromAnotherApp(own, arguments: [], defaults: defaults, entitled: true, onMac: false))
        #expect(!DefaultBrowserStatus.recordLinkFromAnotherApp([web], arguments: [], defaults: defaults, entitled: true, onMac: true))
        #expect(!DefaultBrowserStatus.recordLinkFromAnotherApp([web], arguments: [], defaults: defaults, entitled: false, onMac: false))
        #expect(!DefaultBrowserStatus.recordLinkFromAnotherApp(
            [web], arguments: ["-PlainInMemoryStore"], defaults: defaults, entitled: true, onMac: false))
        #expect(DefaultBrowserPrompts.laterAsk(arguments: [], defaults: defaults, introSeenThisLaunch: false, entitled: true) == .first)
        #expect(DefaultBrowserStatus.recordLinkFromAnotherApp(
            [URL(string: "HTTP://example.com")!], arguments: [], defaults: defaults, entitled: true, onMac: false))
        #expect(DefaultBrowserStatus.cached(defaults: defaults) == true)
        #expect(DefaultBrowserPrompts.laterAsk(arguments: [], defaults: defaults, introSeenThisLaunch: false, entitled: true) == nil)
        #expect(!DefaultBrowserPrompts.asksSystem(arguments: [], defaults: defaults, entitled: true))
        // Already known: nothing more to write.
        #expect(!DefaultBrowserStatus.recordLinkFromAnotherApp([web], arguments: [], defaults: defaults, entitled: true, onMac: false))
    }

    /// An answer kept by a build from before the count (only its date) counts against the budget,
    /// so an upgrade never spends the answers the return from Settings needs.
    @Test func anAnswerFromBeforeTheCountCounts() {
        let defaults = freshDefaults()
        DefaultBrowserStatus.record(.notDefault, now: start, defaults: defaults)
        #expect(defaults.object(forKey: DefaultBrowserStatus.answerDatesKey) == nil)
        #expect(DefaultBrowserStatus.answers(since: start.addingTimeInterval(-60), defaults: defaults) == [start])
        DefaultBrowserStatus.noteSystemAnswer(now: start.addingTimeInterval(60), defaults: defaults)
        #expect(!DefaultBrowserStatus.isDue(now: start.addingTimeInterval(60 + FixedChoices.defaultBrowserRecheckInterval), defaults: defaults))
    }

    /// A web link that proves "is the default" while the system is being asked wins over the
    /// system's older "not the default".
    @Test func aLinkDuringTheAskWins() async {
        nonisolated(unsafe) let defaults = freshDefaults()
        let start = start
        let read: @Sendable () -> DefaultBrowserStatus.Reading = {
            DefaultBrowserStatus.recordLinkFromAnotherApp(
                [URL(string: "https://example.com")!], now: start.addingTimeInterval(1), arguments: [],
                defaults: defaults, entitled: true, onMac: false)
            return .notDefault
        }
        #expect(await DefaultBrowserStatus.refreshIfDue(asking: true, now: { start }, defaults: defaults, read: read))
        #expect(DefaultBrowserStatus.cached(defaults: defaults) == true)
        #expect(DefaultBrowserPrompts.offersIntroStep(arguments: [], defaults: defaults, entitled: true) == false)
    }

    /// The link retires the card even in the forced test run, which is how the UI test proves it.
    @Test func aWebLinkRetiresTheForcedCard() {
        let defaults = freshDefaults()
        let forced = ["-PlainInMemoryStore", "-PlainForceDefaultBrowserPrompts"]
        #expect(DefaultBrowserPrompts.laterAsk(arguments: forced, defaults: defaults, introSeenThisLaunch: false, entitled: false) == .first)
        #expect(DefaultBrowserStatus.recordLinkFromAnotherApp(
            [URL(string: "http://example.com")!], arguments: forced, defaults: defaults, entitled: false, onMac: false))
        #expect(DefaultBrowserPrompts.laterAsk(arguments: forced, defaults: defaults, introSeenThisLaunch: false, entitled: false) == nil)
    }

    // MARK: The intro's trips to Settings

    /// Two trips are asked about, for good; the third has no ask to spend. Trying again before the
    /// answer to a trip is in is the same trip.
    @Test func theIntroAsksAboutTwoTrips() async {
        let defaults = freshDefaults()
        let start = start
        let system = FakeSystem([.notDefault, .notDefault, .notDefault])
        for trip in 0..<2 {
            let at = start.addingTimeInterval(Double(trip) * 100)
            _ = DefaultBrowserStatus.beginIntroTrip(now: at, defaults: defaults)
            let again = DefaultBrowserStatus.beginIntroTrip(now: at.addingTimeInterval(10), defaults: defaults)
            let back = at.addingTimeInterval(20)
            #expect(await DefaultBrowserStatus.answer(to: again, asking: true, now: { back }, defaults: defaults, read: system.read) == .notDefault)
        }
        #expect(system.calls == 2)
        let third = DefaultBrowserStatus.beginIntroTrip(now: start.addingTimeInterval(300), defaults: defaults)
        #expect(defaults.object(forKey: DefaultBrowserStatus.askOnReturnKey) == nil)
        #expect(await DefaultBrowserStatus.answer(to: third, asking: true, defaults: defaults, read: system.read) == .unknown)
        #expect(system.calls == 2)
    }

    /// Someone who used Plain before the page existed may have spent answers: one of the four stays.
    @Test func theIntroKeepsOneOfTheYearsAnswers() {
        let start = start
        for (spent, asks) in [(2, true), (3, false)] {
            let defaults = freshDefaults()
            for day in 0..<spent { DefaultBrowserStatus.noteSystemAnswer(now: start.addingTimeInterval(Double(day) * 86_400), defaults: defaults) }
            let trip = DefaultBrowserStatus.beginIntroTrip(now: start.addingTimeInterval(30 * 86_400), defaults: defaults)
            #expect((trip.asked != nil) == asks)
        }
    }

    /// Trying again while the system answers the first trip is a second one: the limit holds.
    @Test func aRetryDuringTheAskCounts() async {
        nonisolated(unsafe) let defaults = freshDefaults()
        let start = start
        let first = DefaultBrowserStatus.beginIntroTrip(now: start, defaults: defaults)
        let read: @Sendable () -> DefaultBrowserStatus.Reading = {
            _ = DefaultBrowserStatus.beginIntroTrip(now: start.addingTimeInterval(60), defaults: defaults)
            return .notDefault
        }
        _ = await DefaultBrowserStatus.answer(
            to: first, asking: true, now: { start.addingTimeInterval(30) }, defaults: defaults, read: read)
        #expect(defaults.integer(forKey: DefaultBrowserStatus.introTripsKey) == 2)
        // The first trip's late failure takes nothing from the second.
        DefaultBrowserStatus.cancelIntroTrip(first, defaults: defaults)
        #expect(defaults.integer(forKey: DefaultBrowserStatus.introTripsKey) == 2)
        #expect(defaults.object(forKey: DefaultBrowserStatus.askOnReturnKey) != nil)
    }

    /// Trying again while a trip is awaited, and Settings not opening that time, loses nothing.
    @Test func aFailedRetryKeepsTheTrip() async {
        let defaults = freshDefaults()
        let start = start
        let first = DefaultBrowserStatus.beginIntroTrip(now: start, defaults: defaults)
        let again = DefaultBrowserStatus.beginIntroTrip(now: start.addingTimeInterval(5), defaults: defaults)
        DefaultBrowserStatus.cancelIntroTrip(again, defaults: defaults)
        #expect(again.isRepeat && !first.isRepeat)
        #expect(defaults.integer(forKey: DefaultBrowserStatus.introTripsKey) == 1)
        let system = FakeSystem([.isDefault])
        #expect(await DefaultBrowserStatus.answer(
            to: again, asking: true, now: { start.addingTimeInterval(20) }, defaults: defaults, read: system.read) == .isDefault)
    }

    /// Another window goes to Settings while this trip is awaited: an older yes is not its answer.
    @Test func anotherWindowsTripIsNoAnswer() async {
        let defaults = freshDefaults()
        let start = start
        let trip = DefaultBrowserStatus.beginIntroTrip(now: start, defaults: defaults)
        DefaultBrowserStatus.record(.isDefault, now: start.addingTimeInterval(5), askedAt: start.addingTimeInterval(-5), defaults: defaults)
        DefaultBrowserStatus.markAskOnReturn(now: start.addingTimeInterval(10), defaults: defaults)
        let system = FakeSystem([.notDefault])
        #expect(await DefaultBrowserStatus.answer(
            to: trip, asking: true, now: { start.addingTimeInterval(20) }, defaults: defaults, read: system.read) == .unknown)
        #expect(system.calls == 0)
    }

    /// No answer is not a no: the page claims nothing.
    @Test func aRefusedAskIsUnknown() async {
        for reading in [DefaultBrowserStatus.Reading.rateLimited(retry: nil), .unavailable] {
            let defaults = freshDefaults()
            let system = FakeSystem([reading])
            let trip = DefaultBrowserStatus.beginIntroTrip(defaults: defaults)
            #expect(await DefaultBrowserStatus.answer(to: trip, asking: true, defaults: defaults, read: system.read) == .unknown)
            #expect(system.calls == 1)
        }
    }

    /// The browser under an update intro asks on the same return: one system call, and the page
    /// still gets its answer.
    @Test func theAnswerIsSharedWithWhoeverAsksFirst() async {
        nonisolated(unsafe) let defaults = freshDefaults()
        let system = FakeSystem([.isDefault])
        let trip = DefaultBrowserStatus.beginIntroTrip(defaults: defaults)
        let (reading, started) = AsyncStream<Void>.makeStream()
        let goOn = DispatchSemaphore(value: 0)
        let slow: @Sendable () -> DefaultBrowserStatus.Reading = {
            started.yield()
            goOn.wait()
            return system.read()
        }
        async let browser = DefaultBrowserStatus.refreshIfDue(asking: true, defaults: defaults, read: slow)
        for await _ in reading { break }
        // The page asks while the browser's read is still going. Two signals: a second read would
        // fail the count below, not hang the test.
        async let page = DefaultBrowserStatus.answer(to: trip, asking: true, defaults: defaults, read: slow)
        Task {
            goOn.signal()
            goOn.signal()
        }
        #expect(await page == .isDefault)
        _ = await browser
        #expect(system.calls == 1)
    }

    /// A closed card doesn't stop the ask about a trip from Settings' row or the intro.
    @Test func aTripIsAskedAboutWithTheCardClosed() {
        let defaults = freshDefaults()
        DefaultBrowserPrompts.retireAsks(defaults: defaults)
        #expect(DefaultBrowserPrompts.showsSettingsRow(arguments: [], defaults: defaults, entitled: true))
        let trip = DefaultBrowserStatus.beginIntroTrip(defaults: defaults)
        #expect(DefaultBrowserPrompts.asksSystem(arguments: [], defaults: defaults, entitled: true))
        DefaultBrowserStatus.cancelIntroTrip(trip, defaults: defaults)
        #expect(!DefaultBrowserPrompts.asksSystem(arguments: [], defaults: defaults, entitled: true))
        DefaultBrowserStatus.record(.isDefault, defaults: defaults)
        #expect(!DefaultBrowserPrompts.showsSettingsRow(arguments: [], defaults: defaults, entitled: true))
    }

    #if os(iOS)
    @Test @MainActor func introDropsItsOfferWhenPlainIsTheDefault() {
        let model = IntroModel(defaultBrowserStep: true, iconStep: false, icon: .dawn)
        #expect(model.steps.contains(.defaultBrowser))
        model.dropDefaultBrowserStep()
        #expect(!model.steps.contains(.defaultBrowser))
    }
    #endif
}
