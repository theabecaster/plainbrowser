#if os(iOS)
import BrowserCore
import Foundation
import Testing
@testable import FeatureUI

/// The intro's setup pages (docs/decisions.md, "The intro ends in setup"): where Skip and Not
/// Now lead, what the default page may claim, and where an intro cut short goes on.
@Suite @MainActor struct IntroSetupPagesTests {
    private func freshDefaults() -> UserDefaults {
        let name = "IntroSetupPagesTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func intro(
        defaultPage: Bool = true, account: Bool = true, resume: IntroModel.Step? = nil, rehearses: Bool = false,
        defaults: UserDefaults? = nil
    ) -> IntroModel {
        let model = IntroModel(
            defaultBrowserStep: defaultPage, iconStep: true, icon: .dawn, messagesStep: account, resumeStep: resume,
            rehearsesDefault: rehearses, defaults: defaults ?? freshDefaults()
        )
        model.openDefaultApps = { $0(true) }
        return model
    }

    /// On the default page, with the calls to Settings counted.
    private final class Settings { var opened = 0 }
    private func onDefaultPage(_ model: IntroModel) -> Settings {
        let settings = Settings()
        model.openDefaultApps = { settings.opened += 1; $0(true) }
        model.start()
        model.skip()
        #expect(model.step == .defaultBrowser)
        return settings
    }

    @Test func theTourComesFirstThenTheDefaultThenTheAccount() {
        #expect(intro().steps == [.promise, .inside, .icon, .blocking, .defaultBrowser, .messages])
        let model = intro()
        #expect(model.rings(for: .icon) == [.promise, .inside, .icon, .blocking])
        #expect(model.rings(for: .messages) == [.defaultBrowser, .messages])
    }

    /// Skip leaves the tour from any of its pages, for the first setup page there is.
    @Test func skipLeavesTheTourForTheSetup() {
        for taps in 0..<4 {
            let model = intro()
            model.start()
            for _ in 0..<taps { model.next() }
            #expect(model.showsSkip)
            model.skip()
            #expect(model.step == .defaultBrowser)
            #expect(!model.showsSkip, "no Skip once the tour is over")
        }
        let account = intro(defaultPage: false)
        account.start()
        account.skip()
        #expect(account.step == .messages)
        let none = intro(defaultPage: false, account: false)
        var ended: Bool?
        none.onFinish = { ended = $0 }
        none.start()
        none.skip()
        #expect(ended == false, "nothing to set up: the intro ends")
    }

    /// Killed on a setup page with none left to show at the next launch: the intro ends as it starts.
    @Test func resumingWithNothingLeftEnds() {
        let model = intro(defaultPage: false, account: false, resume: .defaultBrowser)
        var ended: Bool?
        model.onFinish = { ended = $0 }
        model.start()
        #expect(ended == false)
        #expect(model.step == nil, "no page is drawn on the way")
    }

    /// Not Now is "not this one, go on", on each page; an account is never needed.
    @Test func notNowGoesOnAndNeverStops() {
        let model = intro()
        var ended: Bool?
        model.onFinish = { ended = $0 }
        _ = onDefaultPage(model)
        model.defaultNotNow()
        #expect(model.step == .messages)
        #expect(ended == nil)
        model.messagesNotNow()
        #expect(ended == false)
    }

    /// Only the system's yes makes the page say Plain is the default.
    @Test func onlyTheSystemsYesIsDone() throws {
        for (answer, page) in [
            (DefaultBrowserStatus.TripAnswer.isDefault, IntroModel.DefaultPage.done), (.notDefault, .asking), (.unknown, .unknown),
        ] {
            let model = intro()
            let settings = onDefaultPage(model)
            model.defaultMainTapped()
            #expect(settings.opened == 1)
            #expect(model.defaultPage == .away)
            model.returnedFromSettings(answer, trip: try #require(model.defaultTrip))
            #expect(model.defaultPage == page)
            #expect(model.step == .defaultBrowser, "the page never leaves by itself")
            model.defaultMainTapped()
            // Not the default: the button asks again. Else it goes on.
            #expect(settings.opened == (answer == .notDefault ? 2 : 1))
            #expect(model.step == (answer == .notDefault ? .defaultBrowser : .messages))
        }
    }

    /// Plain Dev's rehearsal shows the answered page and touches neither Settings nor a stored value.
    @Test func theRehearsalNeedsNoSettings() {
        let defaults = freshDefaults()
        let model = intro(rehearses: true, defaults: defaults)
        let settings = onDefaultPage(model)
        model.defaultMainTapped()
        #expect(model.defaultPage == .done)
        #expect(settings.opened == 0)
        #expect(defaults.object(forKey: DefaultBrowserStatus.askOnReturnKey) == nil)
        #expect(DefaultBrowserStatus.cached(defaults: defaults) == nil)
    }

    /// Only Plain Dev's own id rehearses: an App Store, TestFlight or wrongly signed build never does.
    @Test func onlyPlainDevRehearses() {
        #expect(WebBrowserEntitlement.isRehearsal(bundleID: "dev.abrahamgonzalez.plainbrowser.dev"))
        for id in ["dev.abrahamgonzalez.plainbrowser", "dev.abrahamgonzalez.plainbrowser.beta", "com.example.dev", "", nil] {
            #expect(!WebBrowserEntitlement.isRehearsal(bundleID: id))
        }
        #expect(DefaultBrowserPrompts.offersIntroStep(arguments: [], defaults: freshDefaults(), entitled: false, rehearsal: true))
        #expect(!DefaultBrowserPrompts.offersIntroStep(
            arguments: ["-PlainInMemoryStore"], defaults: freshDefaults(), entitled: false, rehearsal: true))
        #expect(!DefaultBrowserPrompts.offersIntroStep(arguments: [], defaults: freshDefaults(), entitled: false, rehearsal: false))
        #expect(!DefaultBrowserPrompts.showsSettingsRow(arguments: [], defaults: freshDefaults(), entitled: false))
    }

    /// A late answer changes nothing: the page was left, or it belongs to an earlier trip.
    @Test func aLateAnswerDrawsNothing() throws {
        let defaults = freshDefaults()
        let model = intro(defaults: defaults)
        _ = onDefaultPage(model)
        model.defaultMainTapped()
        let first = try #require(model.defaultTrip)
        // The first trip's answer was kept, and not drawn yet, as the button was tapped again.
        defaults.removeObject(forKey: DefaultBrowserStatus.askOnReturnKey)
        model.defaultMainTapped()
        model.returnedFromSettings(.isDefault, trip: first)
        #expect(model.defaultPage == .away, "the second trip is the one awaited")
        let second = try #require(model.defaultTrip)
        model.defaultNotNow()
        model.returnedFromSettings(.isDefault, trip: second)
        #expect(model.step == .messages)
        #expect(model.defaultPage != .done)
    }

    /// During a trip only its own answer counts: an older read's yes proves nothing about it.
    @Test func anotherReadNeverAnswersATrip() throws {
        let model = intro()
        _ = onDefaultPage(model)
        model.defaultMainTapped()
        model.defaultFoundProven()
        #expect(model.defaultPage == .away)
        model.returnedFromSettings(.notDefault, trip: try #require(model.defaultTrip))
        #expect(model.defaultPage == .asking)
    }

    /// Killed in Settings: the trip is spent, not given back, and the next launch gets its answer.
    @Test func aTripPlainWasKilledInIsSpentAndAnsweredAtTheNextLaunch() throws {
        let defaults = freshDefaults()
        let trip = DefaultBrowserStatus.beginIntroTrip(defaults: defaults)
        let model = intro(resume: .defaultBrowser, defaults: defaults)
        model.start()
        #expect(model.defaultPage == .away)
        #expect(model.defaultTrip?.asked == trip.asked)
        #expect(defaults.integer(forKey: DefaultBrowserStatus.introTripsKey) == 1)
        model.returnedFromSettings(.unknown, trip: try #require(model.defaultTrip))
        #expect(model.defaultPage == .unknown)
    }

    /// Two taps before Settings fails to open: the page still asks, and the trip cost nothing.
    @Test func aDoubleTapWhenSettingsDoesNotOpen() {
        let defaults = freshDefaults()
        let model = intro(defaults: defaults)
        _ = onDefaultPage(model)
        var answers: [@MainActor (Bool) -> Void] = []
        model.openDefaultApps = { answers.append($0) }
        model.defaultMainTapped()
        model.defaultMainTapped()
        for answer in answers { answer(false) }
        #expect(model.defaultPage == .asking)
        #expect(model.defaultTrip == nil)
        #expect(defaults.integer(forKey: DefaultBrowserStatus.introTripsKey) == 0)
    }

    /// Another window's read, asked for after this page's trip began, proves it here too.
    @Test func anotherWindowsYesAfterTheTripIsShown() {
        for unknownFirst in [false, true] {
            let defaults = freshDefaults()
            let model = intro(defaults: defaults)
            _ = onDefaultPage(model)
            model.defaultMainTapped()
            if unknownFirst, let trip = model.defaultTrip { model.returnedFromSettings(.unknown, trip: trip) }
            // A read from before the trip: not its answer.
            DefaultBrowserStatus.record(.isDefault, askedAt: .distantPast, defaults: defaults)
            model.defaultFoundProven()
            #expect(model.defaultPage != .done)
            DefaultBrowserStatus.record(.isDefault, defaults: defaults)
            model.defaultFoundProven()
            #expect(model.defaultPage == .done)
        }
    }

    /// Not Now during a trip: the system is not asked about it later.
    @Test func notNowDuringATripForgetsTheAsk() {
        let defaults = freshDefaults()
        let model = intro(defaults: defaults)
        _ = onDefaultPage(model)
        model.defaultMainTapped()
        model.defaultNotNow()
        #expect(model.step == .messages)
        #expect(defaults.object(forKey: DefaultBrowserStatus.askOnReturnKey) == nil)
    }

    /// While the form hides its own Not Now, the account page's top row has one.
    @Test func theAccountPageAlwaysHasAWayOn() {
        let model = intro(defaultPage: false)
        model.start()
        model.formHidesNotNow = true
        #expect(!model.showsTopNotNow, "the tour has Skip")
        model.skip()
        #expect(model.step == .messages && !model.showsTopNotNow)
        model.formHidesNotNow = true
        #expect(model.showsTopNotNow)
    }

    /// An update intro whose only page leaves before it shows ends; its window never stays, empty.
    @Test func anUpdateIntroWithNoPageLeftEnds() async {
        let controller = IntroViewController(update: .setup, slides: [.defaultBrowser])
        var exits = 0
        let (ended, end) = AsyncStream<Void>.makeStream()
        controller.onUpdateExit = { _ in
            exits += 1
            end.yield()
        }
        controller.loadViewIfNeeded()
        controller.model.dropDefaultBrowserStep()
        controller.viewDidAppear(false)
        for await _ in ended { break }
        #expect(exits == 1)
    }

    /// Settings did not open: the page still asks, and the trip cost nothing.
    @Test func settingsThatDidNotOpenLeaveThePageAsking() {
        let defaults = freshDefaults()
        let model = intro(defaults: defaults)
        _ = onDefaultPage(model)
        model.openDefaultApps = { $0(false) }
        model.defaultMainTapped()
        #expect(model.defaultPage == .asking)
        #expect(defaults.object(forKey: DefaultBrowserStatus.askOnReturnKey) == nil)
        #expect(defaults.integer(forKey: DefaultBrowserStatus.introTripsKey) == 0)
    }

    /// The read after the splash says yes: the page leaves the intro, or says so if it is up.
    @Test func alreadyTheDefault() {
        let early = intro()
        early.start()
        early.dropDefaultBrowserStep()
        early.defaultFoundProven()
        #expect(!early.steps.contains(.defaultBrowser))
        #expect(early.defaultPage == .asking)
        let up = intro()
        _ = onDefaultPage(up)
        up.dropDefaultBrowserStep()
        up.defaultFoundProven()
        #expect(up.step == .defaultBrowser)
        #expect(up.defaultPage == .done)
        // Behind the account page it stays: the rings there keep their count.
        up.defaultMainTapped()
        up.dropDefaultBrowserStep()
        #expect(up.rings(for: .messages).count == 2)
    }

    /// VoiceOver's escape does what Not Now does, and Next once done.
    @Test func escapeIsThePagesOwnWayOn() {
        let model = intro()
        _ = onDefaultPage(model)
        model.escape()
        #expect(model.step == .messages)
    }

    @Test func anIntroCutShortGoesOnAtItsSetupPage() {
        let there = intro(resume: .messages)
        there.start()
        #expect(there.step == .messages)
        let gone = intro(defaultPage: false, resume: .defaultBrowser)
        gone.start()
        #expect(gone.step == .messages, "that page no longer applies: the next one")
        let none = intro(account: false, resume: .messages)
        var ended = false
        none.onFinish = { _ in ended = true }
        none.start()
        #expect(ended, "nothing is left")
    }

    @Test func finishingKeepsItsDateAndForgetsTheStep() {
        let defaults = freshDefaults()
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        defaults.set(IntroModel.Step.messages.rawValue, forKey: IntroGate.resumeStepKey)
        IntroGate.markSeen(now: now, defaults: defaults)
        #expect(defaults.object(forKey: IntroGate.finishedAtKey) as? Date == now)
        #expect(defaults.string(forKey: IntroGate.resumeStepKey) == nil)
    }

    /// The Duo's inner screen on its side: the safe area keeps 84 pt clear at the right for the
    /// clock. The words' column runs to the page's margin all the same, as the art's does at the
    /// left, and only the row with Skip keeps the clock's room.
    @Test func besideTheFoldOnlySkipKeepsClearOfTheClock() {
        let duo = CGRect(x: 0, y: 0, width: 951, height: 669)
        let words = IntroLayout.words(507.5...843, bounds: duo, hasFold: true)
        #expect(words.span == 507.5...927)
        #expect(words.rowInset == 84)
        // Nothing kept clear at the right: nothing changes.
        let even = IntroLayout.words(507.5...927, bounds: duo, hasFold: true)
        #expect(even.span == 507.5...927 && even.rowInset == 0)
    }

    /// iPads have no fold: their column and Skip stay where they are, whatever the safe area.
    @Test func withoutAFoldTheWordsStayWhereTheyAre() {
        for width in [1133.0, 1376] {
            let pad = CGRect(x: 0, y: 0, width: width, height: 1032)
            let words = IntroLayout.words(590.5...1042.5, bounds: pad, hasFold: false)
            #expect(words.span == 590.5...1042.5 && words.rowInset == 0)
        }
    }

    @Test func theBandsSunNeverStandsOnTheTopRowsWords() {
        let se = CGRect(x: 0, y: 20, width: 320, height: 548)
        func scene(_ controls: CGFloat) -> DawnView.Scene {
            IntroLayout.scene(.messages, safe: se, trailingControls: controls, typing: true)
        }
        #expect(scene(52).rise > 0, "the glyph alone")
        #expect(scene(130).rise > 0, "with Not Now, at the default size")
        #expect(scene(200).rise < 0, "large controls: it stays under the horizon")
    }
}
#endif
