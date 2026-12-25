import BrowserCore
import Foundation
import Testing
@testable import FeatureUI

/// Inside the status suite: both ask the system, one at a time per process.
extension DefaultBrowserStatusTests {
/// The two later default-browser asks: when each starts, its three endings (its close button, its
/// trip to Settings, its days on screen), and what stops them for good.
@Suite struct DefaultBrowserAsksTests {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }()

    private func date(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2027, month: month, day: day, hour: hour, minute: minute))!
    }

    /// A phone whose intro ended on March 1 at 22:00, and whose system said "not the default".
    private func phone(introEnded: Date? = nil, status: DefaultBrowserStatus.Reading? = .notDefault) -> UserDefaults {
        let name = "DefaultBrowserAsksTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        UpdateIntroGate.markSeen(.setup, defaults: defaults)
        defaults.set(introEnded ?? date(3, 1, 22), forKey: IntroGate.finishedAtKey)
        if let status { DefaultBrowserStatus.record(status, now: date(3, 1, 21), defaults: defaults) }
        return defaults
    }

    private func ask(_ defaults: UserDefaults, _ now: Date, introSeen: Bool = false) -> DefaultBrowserAsk? {
        DefaultBrowserPrompts.laterAsk(
            now: now, arguments: [], defaults: defaults, calendar: calendar, introSeenThisLaunch: introSeen, entitled: true
        )
    }

    private func see(_ ask: DefaultBrowserAsk, _ defaults: UserDefaults, _ now: Date) {
        DefaultBrowserAsks.update(now: now, defaults: defaults, calendar: calendar) { $0.noteSeen(ask, now: now, calendar: calendar) }
    }

    // MARK: Starts

    @Test func theFirstAskStartsAtMidnightAfterTheIntro() {
        let phone = phone()
        #expect(ask(phone, date(3, 1, 23, 59)) == nil)
        #expect(ask(phone, date(3, 2, 0)) == .first)
        #expect(ask(phone, date(3, 2, 9), introSeen: true) == nil, "never in the launch that showed an intro")
    }

    @Test func theLastAskStartsOnThe14thDayAcrossAClockChange() {
        let phone = phone()
        DefaultBrowserPrompts.endAsk(.first, now: date(3, 3, 18), defaults: phone)
        #expect(ask(phone, date(3, 3, 19)) == nil)
        #expect(ask(phone, date(3, 16, 23, 59)) == nil)
        // Summer time began on March 14: 14 calendar days, not 336 hours.
        #expect(ask(phone, date(3, 17, 0)) == .last)
    }

    @Test func noAnswerMeansNoAsk() {
        #expect(ask(phone(status: nil), date(3, 9, 9)) == nil)
        #expect(ask(phone(status: .unavailable), date(3, 9, 9)) == nil)
        #expect(ask(phone(status: .rateLimited(retry: nil)), date(3, 9, 9)) == nil)
    }

    @Test func plainDevAndTestRunsNeverAsk() {
        let phone = phone()
        #expect(DefaultBrowserPrompts.laterAsk(
            now: date(3, 9, 9), arguments: [], defaults: phone, introSeenThisLaunch: false, entitled: false) == nil)
        #expect(DefaultBrowserPrompts.laterAsk(
            now: date(3, 9, 9), arguments: ["-PlainInMemoryStore"], defaults: phone, introSeenThisLaunch: false, entitled: true) == nil)
    }

    // MARK: The three endings

    @Test func endingByTheCloseButtonOnceForTwoWindows() {
        let phone = phone()
        DefaultBrowserPrompts.endAsk(.first, now: date(3, 2, 9), defaults: phone)
        DefaultBrowserPrompts.endAsk(.first, now: date(3, 2, 10), defaults: phone)
        #expect(ask(phone, date(3, 2, 11)) == nil)
        #expect(ask(phone, date(3, 16, 9)) == .last, "the second window's tap ended nothing more")
        DefaultBrowserPrompts.endAsk(.last, now: date(3, 16, 9), defaults: phone)
        #expect(ask(phone, date(12, 1, 9)) == nil, "two asks, then never")
        #expect(!DefaultBrowserPrompts.asksSystem(now: date(12, 1, 9), arguments: [], defaults: phone, entitled: true), "nor is the system asked")
    }

    @Test func endingByATripCostsOneAnswerAndNoneOfTheIntros() async {
        let phone = phone()
        let left = date(3, 2, 9), back = date(3, 2, 9, 2)
        let trip = DefaultBrowserStatus.beginAskTrip(now: left, defaults: phone)
        #expect(DefaultBrowserStatus.beginAskTrip(now: left.addingTimeInterval(5), defaults: phone).isRepeat,
                "a second tap is the same trip")
        DefaultBrowserPrompts.endAsk(.first, now: left, defaults: phone)
        #expect(await DefaultBrowserStatus.answer(to: trip, asking: true, now: { back }, defaults: phone) { .notDefault } == .notDefault)
        #expect(phone.integer(forKey: DefaultBrowserStatus.introTripsKey) == 0)
        #expect(ask(phone, date(3, 2, 10)) == nil)
        #expect(ask(phone, date(3, 16, 9)) == .last)
    }

    @Test func endingByATripPastTheYearsFourAnswersAsksTheSystemNothing() {
        let phone = phone()
        for month in 4...6 { DefaultBrowserStatus.noteSystemAnswer(now: date(month, 1, 9), defaults: phone) }
        #expect(DefaultBrowserStatus.answers(since: date(1, 1, 0), defaults: phone).count == 4)
        #expect(DefaultBrowserStatus.beginAskTrip(now: date(6, 2, 9), defaults: phone).asked == nil)
        #expect(phone.object(forKey: DefaultBrowserStatus.askOnReturnKey) == nil)
    }

    @Test func aTripThatNeverOpenedSettingsEndsNothing() throws {
        let phone = phone()
        let trip = DefaultBrowserStatus.beginAskTrip(now: date(3, 2, 9), defaults: phone)
        DefaultBrowserStatus.cancelAskOnReturn(try #require(trip.asked), defaults: phone)
        #expect(phone.object(forKey: DefaultBrowserStatus.askOnReturnKey) == nil, "the system is asked nothing")
        #expect(ask(phone, date(3, 2, 10)) == .first)
    }

    @Test func endingByThreeDaysOnScreen() {
        let phone = phone()
        for hour in [8, 9, 20] { see(.first, phone, date(3, 2, hour)) }
        see(.first, phone, date(3, 5, 9))
        #expect(ask(phone, date(3, 8, 9)) == .first, "days, not showings, and only days it was seen")
        see(.first, phone, date(3, 8, 9))
        #expect(ask(phone, date(3, 8, 23, 59)) == .first, "the third day is a whole day")
        #expect(ask(phone, date(3, 9, 0)) == nil)
        #expect(ask(phone, date(3, 21, 23)) == nil)
        #expect(ask(phone, date(3, 22, 0)) == .last, "14 days from the last day it was seen")
        for day in [22, 23, 25] { see(.last, phone, date(3, day, 9)) }
        #expect(ask(phone, date(3, 26, 0)) == nil)
        #expect(ask(phone, date(12, 1, 9)) == nil)
    }

    // MARK: While Plain is the default

    @Test func noAskWhilePlainIsTheDefaultHoweverItIsLearned() async {
        let web = URL(string: "https://example.com")!
        let linked = phone()
        #expect(DefaultBrowserStatus.recordLinkFromAnotherApp(
            [web], now: date(3, 2, 9), arguments: [], defaults: linked, entitled: true, onMac: false))
        let answered = phone()
        DefaultBrowserStatus.markAskOnReturn(now: date(3, 2, 9), defaults: answered)
        let back = date(3, 2, 10)
        #expect(await DefaultBrowserStatus.refreshIfDue(asking: true, now: { back }, defaults: answered) { .isDefault })
        for phone in [linked, answered] {
            #expect(ask(phone, date(4, 2, 9)) == nil)
            #expect(ask(phone, date(9, 2, 9)) == nil)
        }
    }

    // MARK: Another browser is picked

    /// A return to Plain at `now`, with what the system would answer. Returns whether it was asked.
    @discardableResult
    private func open(_ phone: UserDefaults, _ now: Date, system: DefaultBrowserStatus.Reading) async -> Bool {
        let asking = DefaultBrowserPrompts.asksSystem(now: now, arguments: [], defaults: phone, entitled: true)
        return await DefaultBrowserStatus.refreshIfDue(asking: asking, now: { now }, defaults: phone) { system }
    }

    private func link(_ phone: UserDefaults, _ now: Date) {
        DefaultBrowserStatus.recordLinkFromAnotherApp(
            [URL(string: "https://example.com")!], now: now, arguments: [], defaults: phone, entitled: true, onMac: false)
    }

    private func settingsRow(_ phone: UserDefaults) -> Bool {
        DefaultBrowserPrompts.showsSettingsRow(arguments: [], defaults: phone, entitled: true)
    }

    /// Set up in the intro (the system asked twice: after the splash and on the return from Settings).
    private func phoneWithPlainAsDefault() async -> UserDefaults {
        let phone = phone(status: nil)
        #expect(await open(phone, date(3, 1, 21), system: .notDefault))
        let trip = DefaultBrowserStatus.beginIntroTrip(now: date(3, 1, 21, 30), defaults: phone)
        let back = date(3, 1, 21, 31)
        #expect(await DefaultBrowserStatus.answer(to: trip, asking: true, now: { back }, defaults: phone) { .isDefault } == .isDefault)
        return phone
    }

    @Test func pickingAnotherBrowserIsNoticedAndAskedAboutFromTheNextDay() async {
        let phone = await phoneWithPlainAsDefault()
        link(phone, date(3, 4, 12))
        #expect(!(await open(phone, date(3, 9, 11), system: .notDefault)), "a link proved it less than 5 days ago")
        #expect(!settingsRow(phone))
        #expect(await open(phone, date(3, 9, 12), system: .notDefault))
        #expect(settingsRow(phone), "Settings has its row at once")
        #expect(ask(phone, date(3, 9, 23, 59)) == nil, "not on the day it was noticed")
        #expect(ask(phone, date(3, 10, 0)) == .first)
        DefaultBrowserPrompts.endAsk(.first, now: date(3, 10, 9), defaults: phone)
        #expect(ask(phone, date(3, 23, 23)) == nil)
        #expect(ask(phone, date(3, 24, 0)) == .last)
        DefaultBrowserPrompts.endAsk(.last, now: date(3, 24, 9), defaults: phone)
        #expect(ask(phone, date(12, 1, 9)) == nil, "closed twice: left alone")
        #expect(!(await open(phone, date(12, 1, 9), system: .notDefault)), "nor is the system asked")
        #expect(settingsRow(phone))
    }

    @Test func aRefusedCheckShowsNothing() async {
        for refusal in [DefaultBrowserStatus.Reading.unavailable, .rateLimited(retry: date(5, 1, 9))] {
            let phone = await phoneWithPlainAsDefault()
            #expect(await open(phone, date(3, 7, 9), system: refusal))
            #expect(ask(phone, date(3, 9, 9)) == nil)
            #expect(!settingsRow(phone))
            #expect(DefaultBrowserStatus.answers(since: date(1, 1, 0), defaults: phone).count == 2, "a refusal is no answer")
        }
    }

    /// A link proves the default, but the system's own "not before" date stands.
    @Test func aLinkKeepsTheSystemsRetryDate() async {
        let phone = await phoneWithPlainAsDefault()
        await open(phone, date(3, 7, 9), system: .rateLimited(retry: date(5, 1, 9)))
        link(phone, date(3, 8, 9))
        #expect(!(await open(phone, date(4, 30, 9), system: .notDefault)))
        #expect(await open(phone, date(5, 1, 9), system: .notDefault))
        #expect(ask(phone, date(5, 2, 9)) == .first)
    }

    /// Links that keep coming cost nothing; a silence the system calls normal makes the next one longer.
    @Test func linksRenewTheProofAndAQuietPersonIsAskedAboutLess() async {
        let phone = await phoneWithPlainAsDefault()
        for day in stride(from: 4, through: 28, by: 4) {
            #expect(!(await open(phone, date(3, day, 9), system: .notDefault)))
            link(phone, date(3, day, 10))
        }
        #expect(DefaultBrowserStatus.answers(since: date(1, 1, 0), defaults: phone).count == 2)
        #expect(await open(phone, date(4, 2, 10), system: .isDefault))
        link(phone, date(4, 3, 9))
        // Three answers this year: one stays for a return from Settings.
        #expect(!(await open(phone, date(6, 1, 9), system: .isDefault)))

        // Known by a link alone, with the year's answers left: 5 days, then 30.
        let quiet = self.phone(status: nil)
        link(quiet, date(3, 2, 9))
        #expect(DefaultBrowserStatus.answers(since: date(1, 1, 0), defaults: quiet).isEmpty, "a link is no answer of the system's")
        #expect(await open(quiet, date(3, 7, 9), system: .isDefault))
        link(quiet, date(3, 8, 9))
        #expect(!(await open(quiet, date(4, 7, 8), system: .isDefault)))
        #expect(await open(quiet, date(4, 7, 10), system: .notDefault))
        #expect(ask(quiet, date(4, 8, 9)) == .first)
    }

    /// Opened every day for a year, switching back and forth: never more than four answers, and
    /// never more than two rounds of asks.
    @Test func switchingBackAndForthEndsTheRoundsAndKeepsTheBudget() async {
        let phone = await phoneWithPlainAsDefault()
        var now = date(3, 2, 9)
        for day in 0..<360 {
            if day % 20 == 0 { link(phone, now) }
            await open(phone, now, system: .notDefault)
            now = calendar.date(byAdding: .day, value: 1, to: now)!
        }
        #expect(DefaultBrowserStatus.answers(since: date(3, 1, 0), defaults: phone).count == 4)
        #expect(DefaultBrowserAsks.load(now: now, defaults: phone, calendar: calendar).switchRounds == 2)
        // The next years: noticed for Settings' row, and no third round.
        for _ in 0..<2 {
            now = calendar.date(byAdding: .day, value: 400, to: now)!
            link(phone, now)
            now = calendar.date(byAdding: .day, value: 6, to: now)!
            #expect(await open(phone, now, system: .notDefault))
            #expect(settingsRow(phone))
            #expect(ask(phone, now.addingTimeInterval(3 * 86_400)) == nil)
        }
    }

    /// Settings opened with no answer left to spend: Plain may be the default now, so no last ask.
    @Test func aTripNobodyCanAnswerEndsTheAsks() {
        let phone = phone()
        DefaultBrowserPrompts.endAsk(.first, unanswerable: true, now: date(3, 2, 9), defaults: phone)
        #expect(ask(phone, date(3, 30, 9)) == nil)
    }

    @Test func aTripTheSystemRefusedToAnswerHoldsTheLastAsk() async {
        let phone = phone()
        let trip = DefaultBrowserStatus.beginAskTrip(now: date(3, 2, 9), defaults: phone)
        DefaultBrowserPrompts.endAsk(.first, now: date(3, 2, 9), defaults: phone)
        let back = date(3, 2, 10), retry = date(4, 1, 9)
        #expect(await DefaultBrowserStatus.answer(to: trip, asking: true, now: { back }, defaults: phone) { .rateLimited(retry: retry) } == .unknown)
        #expect(ask(phone, date(3, 20, 9)) == nil)
        #expect(await open(phone, retry, system: .notDefault))
        #expect(ask(phone, date(4, 1, 10)) == .last)
    }

    /// Settings' row opens Settings whatever is left: the system is never asked a fifth time, and no
    /// ask offers what may be done already.
    @Test func settingsRowPastTheYearsAnswersAsksNothing() async {
        let phone = phone()
        for month in 4...6 { DefaultBrowserStatus.noteSystemAnswer(now: date(month, 1, 9), defaults: phone) }
        #expect(ask(phone, date(6, 2, 9)) == .first)
        DefaultBrowserStatus.markAskOnReturn(now: date(6, 2, 9), defaults: phone)
        #expect(!(await open(phone, date(6, 2, 10), system: .notDefault)))
        #expect(ask(phone, date(6, 3, 9)) == nil)
        link(phone, date(6, 4, 9))
        #expect(!settingsRow(phone), "a link still proves it")
    }

    @Test func aRefusalDuringWhichALinkCameKeepsItsRetryDate() async {
        nonisolated(unsafe) let phone = await phoneWithPlainAsDefault()
        let now = date(3, 7, 9), linked = date(3, 7, 9, 1), retry = date(9, 1, 9)
        let read: @Sendable () -> DefaultBrowserStatus.Reading = {
            DefaultBrowserStatus.recordLinkFromAnotherApp(
                [URL(string: "https://example.com")!], now: linked, arguments: [], defaults: phone, entitled: true, onMac: false)
            return .rateLimited(retry: retry)
        }
        #expect(await DefaultBrowserStatus.refreshIfDue(asking: true, now: { now }, defaults: phone, read: read))
        #expect(!(await open(phone, date(8, 1, 9), system: .notDefault)))
        #expect(await open(phone, retry, system: .notDefault))
    }

    /// The clock set back during a trip: one answer, not one at every return.
    @Test func aClockSetBackDuringATripSpendsOneAnswer() async {
        let phone = phone()
        DefaultBrowserStatus.markAskOnReturn(now: date(3, 9, 9), defaults: phone)
        #expect(await open(phone, date(3, 5, 9), system: .notDefault))
        #expect(!(await open(phone, date(3, 5, 10), system: .notDefault)))
    }

    /// What builds up to 1.0 left behind: "is the default", the asks over, and no date since.
    @Test(arguments: [0, 1, 2]) func aPhoneStuckOnAnOlderBuildRecovers(ended: Int) async {
        let phone = phone(status: .isDefault)
        phone.set(true, forKey: DefaultBrowserAsks.overKey)
        phone.set(ended, forKey: DefaultBrowserAsks.endedKey)
        #expect(await open(phone, date(3, 12, 9), system: .notDefault), "asked at the first opening after the update")
        #expect(settingsRow(phone))
        #expect(ask(phone, date(3, 12, 10)) == nil)
        #expect(ask(phone, date(3, 13, 9)) == .first)
    }

    /// The same, on a phone from before the asks were counted.
    @Test func aPhoneStuckBeforeTheAsksRecovers() async {
        let phone = phone(status: .isDefault)
        phone.set(true, forKey: DefaultBrowserAsks.overKey)
        #expect(await open(phone, date(3, 12, 9), system: .notDefault))
        #expect(ask(phone, date(3, 13, 9)) == .first)
    }

    @Test func asksThatEndedOnAnOlderBuildStayEnded() async {
        let phone = phone(status: .notDefault)
        phone.set(true, forKey: DefaultBrowserAsks.overKey)
        phone.set(2, forKey: DefaultBrowserAsks.endedKey)
        #expect(!(await open(phone, date(9, 1, 9), system: .notDefault)))
        #expect(ask(phone, date(9, 2, 9)) == nil)
    }

    // MARK: Phones from before the asks

    @Test func aCardClosedBeforeTheAsksCountsAsTheFirstEndedToday() {
        let phone = phone()
        phone.set(true, forKey: DefaultBrowserAsks.overKey)
        #expect(ask(phone, date(3, 9, 9)) == nil)
        #expect(ask(phone, date(3, 22, 23)) == nil)
        #expect(ask(phone, date(3, 23, 0)) == .last)
        // The setup update intro came only then: not on its day.
        IntroGate.noteDefaultPageShown(now: date(3, 23, 9), defaults: phone)
        #expect(ask(phone, date(3, 23, 20)) == nil)
        #expect(ask(phone, date(3, 24, 0)) == .last)
    }

    @Test func aCardRetiredByTheDefaultStaysRetiredWhileItIs() async {
        let phone = phone(status: .isDefault)
        phone.set(true, forKey: DefaultBrowserAsks.overKey)
        #expect(ask(phone, date(3, 9, 9)) == nil)
        #expect(await open(phone, date(3, 10, 9), system: .isDefault))
        #expect(ask(phone, date(5, 9, 9)) == nil)
    }

    @Test func anIntroWithNoDateEndedLongAgoAndTheSetupIntroComesFirst() {
        let phone = phone()
        phone.removeObject(forKey: IntroGate.finishedAtKey)
        #expect(ask(phone, date(3, 9, 9)) == .first)
        phone.removeObject(forKey: UpdateIntroGate.seenKey)
        phone.removeObject(forKey: UpdateIntroGate.newestKey)
        #expect(ask(phone, date(3, 9, 9)) == nil, "the setup update intro is still owed")
        UpdateIntroGate.markSeen(.setup, defaults: phone)
        IntroGate.noteDefaultPageShown(now: date(3, 9, 9), defaults: phone)
        #expect(ask(phone, date(3, 9, 20)) == nil, "not on the day it showed")
        #expect(ask(phone, date(3, 10, 7)) == .first)
    }

    // MARK: The clock

    @Test func aClockSetBackStartsTheWaitOver() {
        let ahead = phone(introEnded: date(11, 1, 9))
        #expect(ask(ahead, date(3, 5, 9)) == nil)
        #expect(ask(ahead, date(3, 6, 9)) == .first)

        let ended = phone()
        DefaultBrowserPrompts.endAsk(.first, now: date(11, 1, 9), defaults: ended)
        #expect(ask(ended, date(3, 5, 9)) == nil)
        #expect(ask(ended, date(3, 18, 9)) == nil)
        #expect(ask(ended, date(3, 19, 9)) == .last)
    }

    @Test func aClockSetBackDoesNotHideASwitch() async {
        let phone = phone(status: nil)
        link(phone, date(11, 1, 9))
        #expect(await open(phone, date(3, 5, 9), system: .notDefault), "a proof from the future proves nothing")
        #expect(ask(phone, date(3, 6, 9)) == .first)
    }
}
}
