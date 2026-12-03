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
        #expect(DefaultBrowserStatus.isAwaitingFirstAnswer(defaults: defaults))
        #expect(await DefaultBrowserStatus.refreshIfDue(asking: true, now: { start }, defaults: defaults, read: system.read))
        #expect(DefaultBrowserStatus.cached(defaults: defaults) == false)
        #expect(!DefaultBrowserStatus.isAwaitingFirstAnswer(defaults: defaults))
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
        // Closed card: Plain Dev-like or dismissed, nothing to ask for.
        defaults.set(true, forKey: DefaultBrowserPrompts.cardDismissedKey)
        #expect(!DefaultBrowserPrompts.asksSystem(arguments: [], defaults: defaults, entitled: true))
        #expect(!DefaultBrowserPrompts.asksSystem(arguments: [], defaults: freshDefaults(), entitled: false))
    }

    /// "Is the default" retires the card for good, as closing it does, and drops the intro's offer;
    /// a later "not the default" (switched away) never brings it back, because Plain stops asking.
    @Test func beingTheDefaultRetiresTheCardForGood() async {
        let defaults = freshDefaults()
        let system = FakeSystem([.isDefault])
        #expect(await DefaultBrowserStatus.refreshIfDue(asking: true, defaults: defaults, read: system.read))
        #expect(defaults.bool(forKey: DefaultBrowserPrompts.cardDismissedKey))
        #expect(!DefaultBrowserPrompts.showsEmptyTabCard(arguments: [], defaults: defaults, introSeenThisLaunch: false, entitled: true))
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
        #expect(defaults.bool(forKey: DefaultBrowserPrompts.cardDismissedKey))
        #expect(defaults.object(forKey: DefaultBrowserStatus.askOnReturnKey) == nil)
    }

    /// Rate-limited: the last answer stands (or, with none, the card shows), and Plain waits for
    /// the system's retry date, even for the return from Settings.
    @Test func rateLimitKeepsTheLastAnswerAndWaits() async {
        let defaults = freshDefaults()
        let start = start
        let retry = start.addingTimeInterval(30 * 24 * 60 * 60)
        let system = FakeSystem([.rateLimited(retry: retry), .notDefault])
        #expect(await DefaultBrowserStatus.refreshIfDue(asking: true, now: { start }, defaults: defaults, read: system.read))
        #expect(DefaultBrowserStatus.cached(defaults: defaults) == nil)
        #expect(!DefaultBrowserStatus.isAwaitingFirstAnswer(defaults: defaults))
        #expect(DefaultBrowserPrompts.showsEmptyTabCard(arguments: [], defaults: defaults, introSeenThisLaunch: false, entitled: true))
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

    #if os(iOS)
    @Test @MainActor func introDropsItsOfferWhenPlainIsTheDefault() {
        let model = IntroModel(defaultBrowserStep: true, iconStep: false, icon: .dawn)
        #expect(model.steps.last == .defaultBrowser)
        model.dropDefaultBrowserStep()
        #expect(!model.steps.contains(.defaultBrowser))
    }
    #endif
}
