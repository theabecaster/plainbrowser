import BrowserCore
import Foundation
import Testing
@testable import FeatureUI

/// Inside the status suite: both ask the system, one at a time per process.
extension DefaultBrowserStatusTests {
/// The default-browser reminder: when an ask starts, its three endings (its close button, its trip to
/// Settings, its days on screen), when the next comes, and what holds it back.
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
        defaults.set(introEnded ?? date(3, 1, 22), forKey: IntroGate.finishedAtKey)
        if let status { DefaultBrowserStatus.record(status, now: date(3, 1, 21), defaults: defaults) }
        return defaults
    }

    private func ask(_ defaults: UserDefaults, _ now: Date) -> Bool { why(defaults, now) == .shows }

    private func why(_ defaults: UserDefaults, _ now: Date) -> DefaultBrowserPrompts.LaterAsk {
        DefaultBrowserPrompts.laterAsk(now: now, arguments: [], defaults: defaults, calendar: calendar, entitled: true)
    }

    private func see(_ defaults: UserDefaults, _ now: Date) {
        DefaultBrowserAsks.update(now: now, defaults: defaults, calendar: calendar) { $0.noteSeen(now: now, calendar: calendar) }
    }

    private func end(_ defaults: UserDefaults, _ now: Date) {
        DefaultBrowserAsks.update(now: now, defaults: defaults, calendar: calendar) { $0.end(at: now, calendar: calendar) }
    }

    // MARK: Starts

    @Test func theFirstAskStartsAtMidnightAfterTheIntro() {
        let phone = phone()
        #expect(why(phone, date(3, 1, 23, 59)) == .introDay)
        #expect(ask(phone, date(3, 2, 0)))
    }

    /// An update intro with the default-browser page made the same offer: not on its day.
    @Test func anUpdateIntroWithTheOfferHoldsTheAskForItsDay() {
        let phone = phone()
        #expect(ask(phone, date(3, 9, 9)))
        IntroGate.noteDefaultPageShown(now: date(3, 9, 9), defaults: phone)
        #expect(why(phone, date(3, 9, 9, 1)) == .introDay)
        #expect(why(phone, date(3, 9, 23, 59)) == .introDay)
        #expect(ask(phone, date(3, 10, 0)))
    }

    @Test func itComesBackAfter14DaysAndThenEvery30() {
        let phone = phone()
        end(phone, date(3, 3, 18))
        #expect(why(phone, date(3, 3, 19)) == .ended(until: date(3, 17, 0)))
        #expect(!ask(phone, date(3, 16, 23, 59)))
        // Summer time began on March 14: 14 calendar days, not 336 hours.
        #expect(ask(phone, date(3, 17, 0)))
        end(phone, date(3, 17, 9))
        #expect(!ask(phone, date(4, 15, 23, 59)))
        #expect(ask(phone, date(4, 16, 0)))
        end(phone, date(4, 16, 9))
        #expect(!ask(phone, date(5, 15, 23)))
        #expect(ask(phone, date(5, 16, 0)))
    }

    @Test func noAnswerYetMeansNoAsk() {
        #expect(why(phone(status: nil), date(3, 9, 9)) == .unanswered)
    }

    /// Never answered and refused: the ask waits for a link's proof, then shows.
    @Test func aPhoneTheSystemNeverAnsweredIsNotStuck() {
        let phone = phone(status: .rateLimited(retry: date(12, 1, 9)))
        #expect(why(phone, date(3, 6, 21)) == .unanswered)
        #expect(ask(phone, date(3, 6, 22)))
        link(phone, date(3, 7, 9))
        #expect(why(phone, date(3, 7, 10)) == .isDefault)
    }

    @Test func plainDevAndTestRunsNeverAsk() {
        let phone = phone(), now = date(3, 9, 9)
        #expect(DefaultBrowserPrompts.laterAsk(now: now, arguments: [], defaults: phone, entitled: false) == .off)
        #expect(DefaultBrowserPrompts.laterAsk(now: now, arguments: ["-PlainInMemoryStore"], defaults: phone, entitled: true) == .off)
    }

    // MARK: The three endings

    @Test func endingByTheCloseButtonOnceForTwoWindows() {
        let phone = phone()
        DefaultBrowserPrompts.endAsk(now: date(3, 2, 9), defaults: phone)
        DefaultBrowserPrompts.endAsk(now: date(3, 2, 10), defaults: phone)
        #expect(!ask(phone, date(3, 2, 11)))
        #expect(ask(phone, date(3, 16, 9)), "the second window's tap ended nothing more")
    }

    @Test func endingByATripCostsOneAnswerAndNoneOfTheIntros() async {
        let phone = phone()
        let left = date(3, 2, 9), back = date(3, 2, 9, 2)
        let trip = DefaultBrowserStatus.beginAskTrip(now: left, defaults: phone)
        #expect(DefaultBrowserStatus.beginAskTrip(now: left.addingTimeInterval(5), defaults: phone).isRepeat,
                "a second tap is the same trip")
        DefaultBrowserPrompts.endAsk(now: left, defaults: phone)
        #expect(await DefaultBrowserStatus.answer(to: trip, asking: true, now: { back }, defaults: phone) { .notDefault } == .notDefault)
        #expect(phone.integer(forKey: DefaultBrowserStatus.introTripsKey) == 0)
        #expect(!ask(phone, date(3, 2, 10)))
        #expect(ask(phone, date(3, 16, 9)))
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
        #expect(ask(phone, date(3, 2, 10)))
    }

    @Test func endingByThreeDaysOnScreen() {
        let phone = phone()
        for hour in [8, 9, 20] { see(phone, date(3, 2, hour)) }
        see(phone, date(3, 5, 9))
        #expect(ask(phone, date(3, 8, 9)), "days, not showings, and only days it was seen")
        see(phone, date(3, 8, 9))
        #expect(ask(phone, date(3, 8, 23, 59)), "the third day is a whole day")
        #expect(!ask(phone, date(3, 9, 0)))
        #expect(!ask(phone, date(3, 21, 23)))
        #expect(ask(phone, date(3, 22, 0)), "14 days from the last day it was seen")
        for day in [22, 23, 25] { see(phone, date(3, day, 9)) }
        #expect(!ask(phone, date(3, 26, 0)))
        #expect(ask(phone, date(4, 24, 0)))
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
            #expect(why(phone, date(3, 7, 8)) == .isDefault)
            // The system can still be asked: its answer decides, not the passing of time.
            #expect(why(phone, date(9, 2, 9)) == .isDefault)
        }
    }

    // MARK: Another browser is picked

    /// A return to Plain at `now`, with what the system would answer. Returns whether it was asked.
    @discardableResult
    private func open(_ phone: UserDefaults, _ now: Date, system: DefaultBrowserStatus.Reading) async -> Bool {
        await DefaultBrowserStatus.refreshIfDue(asking: true, now: { now }, defaults: phone) { system }
    }

    private func link(_ phone: UserDefaults, _ now: Date) {
        DefaultBrowserStatus.recordLinkFromAnotherApp(
            [URL(string: "https://example.com")!], now: now, arguments: [], defaults: phone, entitled: true, onMac: false)
    }

    private func settingsRow(_ phone: UserDefaults, _ now: Date) -> Bool {
        DefaultBrowserPrompts.showsSettingsRow(now: now, arguments: [], defaults: phone, entitled: true)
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

    @Test func pickingAnotherBrowserIsNoticedAndAskedAbout() async {
        let phone = await phoneWithPlainAsDefault()
        link(phone, date(3, 4, 12))
        #expect(!(await open(phone, date(3, 9, 11), system: .notDefault)), "a link proved it less than 5 days ago")
        #expect(!settingsRow(phone, date(3, 9, 11)))
        #expect(await open(phone, date(3, 9, 12), system: .notDefault))
        #expect(settingsRow(phone, date(3, 9, 12)))
        #expect(ask(phone, date(3, 9, 12)), "at once: the silence was the wait")
    }

    /// An ask closed long ago holds nothing back once Plain was the default in between.
    @Test func beingTheDefaultStartsTheWaitsOver() async {
        let phone = phone()
        end(phone, date(3, 2, 9))
        end(phone, date(3, 16, 9))
        link(phone, date(3, 18, 9))
        #expect(why(phone, date(3, 18, 10)) == .isDefault)
        #expect(await open(phone, date(3, 23, 9), system: .notDefault))
        #expect(ask(phone, date(3, 23, 9)))
        end(phone, date(3, 23, 10))
        #expect(ask(phone, date(4, 6, 0)), "14 days again")
    }

    /// The system refuses to say more: believed for 5 days after the last proof, no longer. A refusal
    /// can last a year.
    @Test func aRefusedCheckBringsTheOffersBack() async {
        for refusal in [DefaultBrowserStatus.Reading.unavailable, .rateLimited(retry: date(9, 1, 9))] {
            let phone = await phoneWithPlainAsDefault()
            #expect(!ask(phone, date(3, 6, 21)) && !settingsRow(phone, date(3, 6, 21)))
            #expect(await open(phone, date(3, 7, 9), system: refusal))
            #expect(ask(phone, date(3, 7, 10)) && settingsRow(phone, date(3, 7, 10)))
            #expect(DefaultBrowserStatus.answers(since: date(1, 1, 0), defaults: phone).count == 2, "a refusal is no answer")
            end(phone, date(3, 7, 11))
            #expect(!ask(phone, date(3, 7, 12)), "once per wait")
            #expect(settingsRow(phone, date(3, 7, 12)))
        }
    }

    /// The check fails at every visit, a little over a day apart: the ask is there as Plain opens, before
    /// the next failure comes in.
    @Test func aCheckThatFailsAtEveryVisitDoesNotHideTheAsk() async {
        let phone = await phoneWithPlainAsDefault()
        await open(phone, date(3, 7, 9), system: .unavailable)
        #expect(ask(phone, date(3, 8, 10)), "its retry date has passed, and nothing answered")
        #expect(await open(phone, date(3, 8, 10), system: .unavailable))
        #expect(ask(phone, date(3, 9, 11)))
        // A link ends it, and the old refusal says nothing about the next silence.
        #expect(DefaultBrowserStatus.recordLinkFromAnotherApp(
            [URL(string: "https://example.com")!], now: date(3, 9, 12), arguments: [], defaults: phone, entitled: true, onMac: false))
        #expect(why(phone, date(3, 14, 13)) == .isDefault, "the system is asked first")
    }

    /// Plain is the default after all, and links are rare: the ask that was closed keeps its waits.
    @Test func aRareLinkDoesNotBringAClosedAskBackSooner() async {
        let phone = await phoneWithPlainAsDefault()
        await open(phone, date(3, 7, 9), system: .rateLimited(retry: date(12, 1, 9)))
        end(phone, date(3, 7, 10))
        link(phone, date(3, 8, 9))
        #expect(why(phone, date(3, 8, 10)) == .isDefault && !settingsRow(phone, date(3, 8, 10)))
        #expect(why(phone, date(3, 14, 9)) == .ended(until: date(3, 21, 0)))
        #expect(ask(phone, date(3, 21, 0)))
    }

    /// A link proves the default, but the system's own "not before" date stands.
    @Test func aLinkKeepsTheSystemsRetryDate() async {
        let phone = await phoneWithPlainAsDefault()
        await open(phone, date(3, 7, 9), system: .rateLimited(retry: date(5, 1, 9)))
        link(phone, date(3, 8, 9))
        #expect(!(await open(phone, date(4, 30, 9), system: .notDefault)))
        #expect(await open(phone, date(5, 1, 9), system: .notDefault))
        #expect(ask(phone, date(5, 1, 9)))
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
        #expect(ask(quiet, date(4, 7, 11)))
    }

    /// Opened every day for a year, switching back and forth: never more than four answers.
    @Test func switchingBackAndForthKeepsTheBudget() async {
        let phone = await phoneWithPlainAsDefault()
        var now = date(3, 2, 9)
        for day in 0..<360 {
            if day % 20 == 0 { link(phone, now) }
            await open(phone, now, system: .notDefault)
            now = calendar.date(byAdding: .day, value: 1, to: now)!
        }
        #expect(DefaultBrowserStatus.answers(since: date(3, 1, 0), defaults: phone).count == 4)
        #expect(ask(phone, now), "19 days with no link, and no answer left")
    }

    /// Settings opened with no answer left to spend: the usual wait, and a link ends it.
    @Test func aTripNobodyCanAnswerWaitsLikeAnyOther() {
        let phone = phone()
        for month in 1...3 { DefaultBrowserStatus.noteSystemAnswer(now: date(month, 1, 9), defaults: phone) }
        #expect(DefaultBrowserStatus.beginAskTrip(now: date(3, 2, 9), defaults: phone).asked == nil)
        end(phone, date(3, 2, 9))
        #expect(!ask(phone, date(3, 15, 9)))
        #expect(ask(phone, date(3, 16, 9)))
        link(phone, date(3, 16, 10))
        #expect(why(phone, date(3, 16, 11)) == .isDefault)
    }

    /// Settings' own row, then a refusal: Plain may be the default by now, so the ask gives a link 5
    /// days to prove it. It does not wait for the system's retry date.
    @Test func aTripTheSystemRefusedToAnswerHoldsTheAskForFiveDays() async {
        let phone = phone()
        let trip = DefaultBrowserStatus.beginAskTrip(now: date(3, 2, 9), defaults: phone)
        let back = date(3, 2, 10), retry = date(11, 1, 9)
        #expect(await DefaultBrowserStatus.answer(to: trip, asking: true, now: { back }, defaults: phone) { .rateLimited(retry: retry) } == .unknown)
        #expect(why(phone, date(3, 7, 8)) == .unanswered)
        #expect(settingsRow(phone, date(3, 7, 8)))
        #expect(ask(phone, date(3, 7, 9)))
    }

    /// Settings' row opens Settings whatever is left: the system is never asked a fifth time.
    @Test func settingsRowPastTheYearsAnswersAsksNothing() async {
        let phone = phone()
        for month in 4...6 { DefaultBrowserStatus.noteSystemAnswer(now: date(month, 1, 9), defaults: phone) }
        #expect(ask(phone, date(6, 2, 9)))
        DefaultBrowserStatus.markAskOnReturn(now: date(6, 2, 9), defaults: phone)
        #expect(!(await open(phone, date(6, 2, 10), system: .notDefault)))
        #expect(!ask(phone, date(6, 3, 9)))
        link(phone, date(6, 4, 9))
        #expect(!settingsRow(phone, date(6, 4, 9)), "a link still proves it")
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

    // MARK: Phones from older builds

    #if DEBUG
    /// What the owner's phone may hold: the ask shows in the first field after the update, and
    /// Settings has its row.
    @Test(arguments: DefaultBrowserKept.allCases) func aStuckPhoneIsAskedAtOnce(kept: DefaultBrowserKept) {
        let phone = phone(status: nil), now = date(6, 1, 9)
        kept.put(in: phone, now: now)
        #expect(ask(phone, now))
        #expect(settingsRow(phone, now))
        #expect(DefaultBrowserAsks.olderKeys.allSatisfy { phone.object(forKey: $0) == nil })
        // Afresh once: closed, it waits as any other.
        end(phone, now)
        #expect(!ask(phone, date(6, 14, 23)))
        #expect(ask(phone, date(6, 15, 0)))
    }
    #endif

    /// The same with answers left: the system is asked at the first opening, and its no is enough.
    @Test(arguments: [0, 1, 2]) func aStuckPhoneWithAnswersLeftAsksTheSystem(ended: Int) async {
        let phone = phone(status: .isDefault), now = date(3, 12, 9)
        phone.set(true, forKey: "PlainDefaultBrowserCardDismissed")
        phone.set(ended, forKey: "PlainDefaultBrowserAsksEnded")
        // It had said "still the default" once: that silence would have to last 30 days.
        phone.set(1, forKey: DefaultBrowserStatus.quietChecksKey)
        #expect(!ask(phone, now))
        #expect(await open(phone, now, system: .notDefault))
        #expect(ask(phone, now) && settingsRow(phone, now))
    }

    /// A trip to Settings yesterday that the system refused to answer holds back nothing any more.
    @Test func aStuckPhoneWithARefusedTripIsAskedAtOnce() {
        let phone = phone()
        phone.set(true, forKey: "PlainDefaultBrowserCardDismissed")
        DefaultBrowserStatus.markAskOnReturn(now: date(3, 8, 9), defaults: phone)
        DefaultBrowserStatus.record(.rateLimited(retry: date(12, 1, 9)), now: date(3, 8, 10), defaults: phone)
        #expect(ask(phone, date(3, 9, 9)))
    }

    /// A link came yesterday: Plain is the default, whatever the older build kept.
    @Test func aFreshStartShowsNothingWherePlainIsProved() {
        let phone = phone(), now = date(6, 1, 9)
        phone.set(true, forKey: "PlainDefaultBrowserCardDismissed")
        phone.set(2, forKey: "PlainDefaultBrowserAsksEnded")
        link(phone, date(5, 31, 9))
        #expect(why(phone, now) == .isDefault)
        #expect(!settingsRow(phone, now))
    }

    @Test func anIntroWithNoDateEndedLongAgo() {
        let phone = phone()
        phone.removeObject(forKey: IntroGate.finishedAtKey)
        #expect(ask(phone, date(3, 9, 9)))
    }

    // MARK: The clock

    @Test func aClockSetBackStartsTheWaitOver() {
        let ahead = phone(introEnded: date(11, 1, 9))
        #expect(!ask(ahead, date(3, 5, 9)))
        #expect(ask(ahead, date(3, 6, 9)))

        let ended = phone()
        end(ended, date(11, 1, 9))
        #expect(!ask(ended, date(3, 5, 9)))
        #expect(!ask(ended, date(3, 18, 9)))
        #expect(ask(ended, date(3, 19, 9)))
    }

    @Test func aClockSetBackDoesNotHideASwitch() async {
        let phone = phone(status: nil)
        link(phone, date(11, 1, 9))
        #expect(await open(phone, date(3, 5, 9), system: .notDefault), "a proof from the future proves nothing")
        #expect(ask(phone, date(3, 5, 10)))
    }
}
}
