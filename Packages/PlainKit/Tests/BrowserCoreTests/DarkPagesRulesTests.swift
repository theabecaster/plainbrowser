import BrowserCore
import Foundation
import Testing

@Suite struct DarkPagesRulesTests {
    // MARK: Page appearance

    @Test func startsUnchosenAndShowsSitesAsMade() {
        #expect(PageAppearanceChoices().appearance(for: "example.com") == .off)
        #expect(BrowserSettings.defaults.pageAppearance == nil)
    }

    @Test func theFirstPickStaysOnItsSite() {
        for picked in [PageAppearance.dark, .light] {
            var choices = PageAppearanceChoices()
            choices.choose(picked, for: "a.example")
            #expect(choices.defaultAppearance == nil, "a pick on a page never sets the default")
            #expect(choices.appearance(for: "a.example") == picked)
            #expect(choices.hasOwnChoice("a.example"))
            #expect(choices.appearance(for: "b.example") == .off, "another site is unaffected")
        }
    }

    @Test func offWithNoDefaultClearsTheSitesOwnChoice() {
        var choices = PageAppearanceChoices(sites: ["a.example": .dark, "b.example": .light])
        choices.choose(.off, for: "a.example")
        #expect(!choices.hasOwnChoice("a.example"))
        #expect(choices.defaultAppearance == nil)
        #expect(choices.appearance(for: "b.example") == .light)
    }

    @Test func useForAllSitesSetsTheFirstDefault() {
        var choices = PageAppearanceChoices()
        choices.choose(.dark, for: "a.example")
        choices.useForAllSites(from: "a.example")
        #expect(choices.defaultAppearance == .dark)
        #expect(!choices.hasOwnChoice("a.example"))
        #expect(choices.appearance(for: "new.example") == .dark)
    }

    @Test func aPickWithADefaultIsForThatSiteOnly() {
        var choices = PageAppearanceChoices(defaultAppearance: .dark)
        choices.choose(.off, for: "broken.example")
        #expect(choices.appearance(for: "broken.example") == .off)
        #expect(choices.hasOwnChoice("broken.example"))
        #expect(choices.defaultAppearance == .dark, "a site's fix never changes the default")
        #expect(choices.appearance(for: "other.example") == .dark)
        // Picking what the default already is: the site follows the default again.
        choices.choose(.dark, for: "broken.example")
        #expect(!choices.hasOwnChoice("broken.example"))
    }

    @Test func aSiteExceptionSurvivesADefaultChange() {
        var choices = PageAppearanceChoices(defaultAppearance: .dark)
        choices.choose(.off, for: "broken.example")
        choices.choose(.light, for: "news.example")
        choices.useForAllSites(from: "news.example")
        #expect(choices.defaultAppearance == .light)
        #expect(!choices.hasOwnChoice("news.example"))
        #expect(choices.appearance(for: "broken.example") == .off, "another site's own choice stays")
        #expect(choices.appearance(for: "new.example") == .light)
    }

    @Test func aSitesOwnChoiceWinsOverTheDefaultEitherWay() {
        let dark = PageAppearanceChoices(defaultAppearance: .dark, sites: ["l.example": .light, "o.example": .off])
        #expect(dark.appearance(for: "x.example") == .dark)
        #expect(dark.appearance(for: "l.example") == .light)
        #expect(dark.appearance(for: "o.example") == .off)
        let light = PageAppearanceChoices(defaultAppearance: .light, sites: ["d.example": .dark])
        #expect(light.appearance(for: "x.example") == .light, "Light is a default like Dark")
        #expect(light.appearance(for: "d.example") == .dark)
    }

    // MARK: The suggestion

    @Test func neverAskedShowsOnTheFirstEligiblePage() {
        #expect(DarkPagesSuggestion.neverAsked.mayShow(onSite: "a.example", session: 0))
    }

    @Test func ignoredShowsAgainOnAnotherSiteNextTime() {
        let ignored = DarkPagesSuggestion.neverAsked.shown(onSite: "a.example", session: 1)
        #expect(ignored == .ignored(site: "a.example", session: 1))
        #expect(!ignored.mayShow(onSite: "b.example", session: 1), "not again in the same session")
        #expect(!ignored.mayShow(onSite: "a.example", session: 2), "not on the site it was ignored on")
        #expect(ignored.mayShow(onSite: "b.example", session: 2), "another site, next time")
        let again = ignored.shown(onSite: "b.example", session: 2)
        #expect(again.mayShow(onSite: "a.example", session: 3))
        #expect(!again.mayShow(onSite: "b.example", session: 3))
    }

    @Test func declinedAndAcceptedAreFinal() {
        for answer in [DarkPagesSuggestion.declined, .accepted] {
            #expect(!answer.mayShow(onSite: "a.example", session: 99))
            #expect(answer.shown(onSite: "a.example", session: 99) == answer)
            #expect(answer.isAnswered)
        }
    }

    @Test func showsOnlyAtTheRightMoment() {
        let ready = DarkPagesSuggestion.Moment(page: .available, isPrivate: false, settingsLoaded: true, isBarShowing: true, isBusy: false)
        #expect(DarkPagesSuggestion.neverAsked.shouldShow(onSite: "a.example", session: 0, at: ready))
        var moment = ready
        for page in [DarkPagesPage.none, .converted, .off] {
            moment.page = page
            #expect(!DarkPagesSuggestion.neverAsked.shouldShow(onSite: "a.example", session: 0, at: moment),
                    "\(page): the site's own design, applied, or turned off here")
        }
        moment = ready
        moment.isPrivate = true
        #expect(!DarkPagesSuggestion.neverAsked.shouldShow(onSite: "a.example", session: 0, at: moment), "never private")
        moment = ready
        moment.settingsLoaded = false
        #expect(!DarkPagesSuggestion.neverAsked.shouldShow(onSite: "a.example", session: 0, at: moment))
        moment = ready
        moment.isBarShowing = false
        #expect(!DarkPagesSuggestion.neverAsked.shouldShow(onSite: "a.example", session: 0, at: moment))
        moment = ready
        moment.isBusy = true
        #expect(!DarkPagesSuggestion.neverAsked.shouldShow(onSite: "a.example", session: 0, at: moment), "keyboard, sheet, toast")
        #expect(!DarkPagesSuggestion.declined.shouldShow(onSite: "a.example", session: 0, at: ready))
        #expect(!DarkPagesSuggestion.accepted.shouldShow(onSite: "a.example", session: 0, at: ready))
        moment = ready
        moment.hasDefault = true
        #expect(!DarkPagesSuggestion.neverAsked.shouldShow(onSite: "a.example", session: 0, at: moment),
                "a default page appearance is already an answer")
    }

    @Test func storeRemembersAndAnswersOnce() throws {
        let suite = "plain.tests.darkPagesSuggestion.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = DarkPagesSuggestionStore(defaults: defaults)
        #expect(store.state == .neverAsked)
        store.state = store.state.shown(onSite: "a.example", session: 1)
        #expect(DarkPagesSuggestionStore(defaults: defaults).state == .ignored(site: "a.example", session: 1))
        let first = store.session
        store.beginSession()
        #expect(DarkPagesSuggestionStore(defaults: defaults).session == first + 1, "sessions count across launches")
        store.answer(false)
        #expect(store.state == .declined)
        store.answer(true)
        #expect(store.state == .declined, "an answer is final: turning it on later changes nothing here")
    }

    @Test func aClearDropsTheSiteAndKeepsTheSession() throws {
        let suite = "plain.tests.darkPagesSuggestion.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = DarkPagesSuggestionStore(defaults: defaults)
        store.forgetSite()
        #expect(store.state == .neverAsked)

        store.state = .ignored(site: "a.example", session: 3)
        store.forgetSite()
        #expect(store.state == .ignored(site: "", session: 3))
        #expect(!store.state.mayShow(onSite: "a.example", session: 3), "not again in the same session")
        #expect(store.state.mayShow(onSite: "a.example", session: 4), "any site, next time")

        for answer in [DarkPagesSuggestion.declined, .accepted] {
            store.state = answer
            store.forgetSite()
            #expect(store.state == answer)
        }
    }

    @Test func settingsSwitchCountsAsAccepted() throws {
        let suite = "plain.tests.darkPagesSuggestion.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = DarkPagesSuggestionStore(defaults: defaults)
        store.state = .ignored(site: "a.example", session: 1)
        store.answer(true)
        #expect(store.state == .accepted)
        #expect(!store.state.mayShow(onSite: "b.example", session: 5))
    }
}
