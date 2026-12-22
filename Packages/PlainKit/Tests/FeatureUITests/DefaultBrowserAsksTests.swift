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

    // MARK: Stops for good

    @Test func neverAgainOnceTheDefaultHoweverItIsLearned() async {
        let web = URL(string: "https://example.com")!
        let linked = phone()
        #expect(DefaultBrowserStatus.recordLinkFromAnotherApp(
            [web], now: date(3, 2, 9), arguments: [], defaults: linked, entitled: true, onMac: false))
        let answered = phone()
        DefaultBrowserStatus.markAskOnReturn(now: date(3, 2, 9), defaults: answered)
        let back = date(3, 2, 10)
        #expect(await DefaultBrowserStatus.refreshIfDue(asking: true, now: { back }, defaults: answered) { .isDefault })
        for phone in [linked, answered] {
            // Another browser is picked later.
            DefaultBrowserStatus.record(.notDefault, now: date(4, 1, 9), defaults: phone)
            #expect(ask(phone, date(4, 2, 9)) == nil)
            #expect(ask(phone, date(9, 2, 9)) == nil)
        }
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

    @Test func aCardRetiredByTheDefaultStaysRetired() {
        let phone = phone(status: .isDefault)
        phone.set(true, forKey: DefaultBrowserAsks.overKey)
        #expect(ask(phone, date(3, 9, 9)) == nil)
        DefaultBrowserStatus.record(.notDefault, now: date(3, 10, 9), defaults: phone)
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
}
}
