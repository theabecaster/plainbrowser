import BrowserCore
import Foundation
import Testing

/// The taught swipe up's budget: a few times in all, once a launch, never after a swipe.
struct SwitcherHintRecordTests {
    @Test func showsAFewTimesThenRetires() {
        var record = SwitcherHintRecord()
        for _ in 0..<FixedChoices.switcherHintMaxShows {
            #expect(record.mayShow(shownThisLaunch: false))
            record.didShow()
        }
        #expect(record.isRetired)
        #expect(!record.mayShow(shownThisLaunch: false))
    }

    @Test func showsOnceALaunch() {
        let record = SwitcherHintRecord()
        #expect(record.mayShow(shownThisLaunch: false))
        #expect(!record.mayShow(shownThisLaunch: true))
    }

    @Test func neverAgainOnceASwipeOpenedTheSwitcher() {
        var record = SwitcherHintRecord()
        record.swipeOpenedSwitcher()
        #expect(record.isRetired && record.shows == 0)
        #expect(!record.mayShow(shownThisLaunch: false))
    }

    @Test func keepsItsCountAcrossLaunches() throws {
        let suite = "plain.tests.switcherHint.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var record = SwitcherHintRecord.load(from: defaults)
        #expect(record == SwitcherHintRecord())
        record.didShow()
        record.save(to: defaults)
        #expect(SwitcherHintRecord.load(from: defaults).shows == 1)
        record.swipeOpenedSwitcher()
        record.save(to: defaults)
        #expect(SwitcherHintRecord.load(from: defaults).isRetired)
    }
}

/// The taught swipe up's moment: it starts only on a quiet screen, and anything else skips it.
struct SwitcherHintMomentTests {
    @Test func startsOnAQuietScreen() {
        #expect(SwitcherHintMoment().skip == nil)
    }

    @Test func eachRuleSkipsIt() {
        #expect(SwitcherHintMoment(quietSettings: true).skip == .settings)
        #expect(SwitcherHintMoment(samePage: false).skip == .navigated)
        #expect(SwitcherHintMoment(fingerDown: true).skip == .finger)
        #expect(SwitcherHintMoment(scrolling: true).skip == .scrolling)
        #expect(SwitcherHintMoment(covered: true).skip == .covered)
        #expect(SwitcherHintMoment(barAtRest: false).skip == .bar)
        #expect(SwitcherHintMoment(pageLoaded: false).skip == .loading)
    }

    @Test func theFirstRuleThatAppliesIsTheReason() {
        #expect(SwitcherHintMoment(fingerDown: true, scrolling: true, covered: true).skip == .finger)
        #expect(SwitcherHintMoment(quietSettings: true, samePage: false).skip == .settings)
    }
}
