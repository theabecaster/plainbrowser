import BrowserCore
import Foundation
import os
import Storage
import Testing
@testable import FeatureUI

// The update intro mechanism (docs/research/update-intro.md §12.2) and its Messages instance
// (messages-update-intro.md §7): keys, arguments, rules, the attempt's state machine, eligibility.

private func freshDefaults() -> UserDefaults {
    let name = "UpdateIntroTests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
}

private func intro(_ id: String = "test-2026-12", sequence: Int = 1, ships: Bool = true) -> UpdateIntro {
    UpdateIntro(id: id, sequence: sequence, slides: [.messages], ships: ships, eligibility: AlwaysEligible())
}

@Suite struct UpdateIntroGateTests {
    @Test func markedOncePerID() {
        let defaults = freshDefaults()
        let first = intro("a-2026-12", sequence: 1)
        #expect(!UpdateIntroGate.isSeen(first, defaults: defaults))
        UpdateIntroGate.markSeen(first, defaults: defaults)
        #expect(UpdateIntroGate.isSeen(first, defaults: defaults))
        // A new intro is its own: someone who saw the old one sees the new one once.
        let second = intro("b-2027-01", sequence: 2)
        #expect(!UpdateIntroGate.isSeen(second, defaults: defaults))
    }

    /// A downgrade to a build whose intro is older than one current here before never shows it,
    /// whether the newer one was seen, deferred or off.
    @Test func newestRetiresOlderIntros() {
        let defaults = freshDefaults()
        UpdateIntroGate.raiseNewest(to: intro("b-2027-01", sequence: 2), defaults: defaults)
        #expect(UpdateIntroGate.isSeen(intro("a-2026-12", sequence: 1), defaults: defaults))
        // Raising never lowers.
        UpdateIntroGate.raiseNewest(to: intro("a-2026-12", sequence: 1), defaults: defaults)
        #expect(defaults.integer(forKey: UpdateIntroGate.newestKey) == 2)
        // The current one stays unseen: raising is not marking.
        #expect(!UpdateIntroGate.isSeen(intro("b-2027-01", sequence: 2), defaults: defaults))
    }

    /// Writers in any order leave the same keys.
    @Test func writesMerge() {
        let one = freshDefaults(), two = freshDefaults()
        let a = intro("a-2026-12", sequence: 1), b = intro("b-2027-01", sequence: 2)
        UpdateIntroGate.markSeen(a, defaults: one)
        UpdateIntroGate.markSeen(b, defaults: one)
        UpdateIntroGate.markSeen(b, defaults: two)
        UpdateIntroGate.markSeen(a, defaults: two)
        UpdateIntroGate.markSeen(a, defaults: two)
        #expect(one.dictionary(forKey: UpdateIntroGate.seenKey) as? [String: Int] == ["a-2026-12": 1, "b-2027-01": 2])
        #expect(two.dictionary(forKey: UpdateIntroGate.seenKey) as? [String: Int] == ["a-2026-12": 1, "b-2027-01": 2])
        #expect(one.integer(forKey: UpdateIntroGate.newestKey) == 2)
        #expect(two.integer(forKey: UpdateIntroGate.newestKey) == 2)
    }

    /// A new user's onboarding (finish or skip) spends every declared intro, whatever its ships
    /// flag: nothing is left to show.
    @Test func onboardingMarksEveryIntro() {
        let defaults = freshDefaults()
        UpdateIntroGate.onboardingFinished(defaults: defaults)
        #expect(UpdateIntros.declared.allSatisfy { UpdateIntroGate.isSeen($0, defaults: defaults) })
        #expect(UpdateIntros.current(defaults: defaults) == nil)
    }

    /// Each declared intro in turn: Messages' first, Packages' once Messages' is seen, then none.
    /// A newer intro never retires an older one this device hasn't met.
    @Test func introsShowInTurn() {
        let defaults = freshDefaults()
        #expect(UpdateIntros.current(defaults: defaults)?.id == UpdateIntro.messages.id)
        UpdateIntroGate.markSeen(.messages, defaults: defaults)
        #expect(UpdateIntros.current(defaults: defaults)?.id == UpdateIntro.packages.id)
        UpdateIntroGate.markSeen(.packages, defaults: defaults)
        #expect(UpdateIntros.current(defaults: defaults)?.id == UpdateIntro.setup.id)
        UpdateIntroGate.markSeen(.setup, defaults: defaults)
        #expect(UpdateIntros.current(defaults: defaults)?.id == UpdateIntro.frameless.id)
        UpdateIntroGate.markSeen(.frameless, defaults: defaults)
        #expect(UpdateIntros.current(defaults: defaults) == nil)
    }
}

@Suite struct UpdateIntrosHistoryTests {
    /// Ids and sequences are never reused: the committed list of every intro ever declared.
    @Test func idsAndSequencesAreUniqueAndIncreasing() throws {
        let history = UpdateIntros.history
        #expect(Set(history.map(\.id)).count == history.count)
        #expect(zip(history, history.dropFirst()).allSatisfy { $0.sequence < $1.sequence })
        let declared = UpdateIntros.declared
        #expect(declared.map(\.id) == Array(history.suffix(declared.count)).map(\.id))
        #expect(declared.map(\.sequence) == Array(history.suffix(declared.count)).map(\.sequence))
        #expect(declared.allSatisfy { !$0.slides.isEmpty })
    }

    @Test func messagesIsTheFirst() {
        #expect(UpdateIntro.messages.id == "messages-2026-12")
        #expect(UpdateIntro.messages.sequence == 1)
        #expect(UpdateIntro.messages.slides == [.messages])
    }

    @Test func packagesIsTheSecond() {
        #expect(UpdateIntro.packages.id == "packages-2026-12")
        #expect(UpdateIntro.packages.sequence == 2)
        #expect(UpdateIntro.packages.slides == [.packages])
    }

    @Test func setupIsTheThird() {
        #expect(UpdateIntro.setup.id == "setup-2026-12")
        #expect(UpdateIntro.setup.sequence == 3)
        #expect(UpdateIntro.setup.slides == [.defaultBrowser, .messages])
        #expect(UpdateIntro.setup.ships)
    }

    @Test func framelessIsTheFourth() {
        #expect(UpdateIntro.frameless.id == "frameless-2026-12")
        #expect(UpdateIntro.frameless.sequence == 4)
        #expect(UpdateIntro.frameless.slides == [.frameless])
        #expect(UpdateIntro.frameless.ships)
    }

    /// Its button never comes up with VoiceOver or Switch Control, so the intro waits.
    @MainActor @Test(arguments: [true, false])
    func framelessWaitsForAssistiveTech(runs: Bool) {
        let eligibility = FramelessUpdateEligibility(usesAssistiveTech: { runs })
        #expect(eligibility.mightShow() == !runs)
        #expect(eligibility.stillDue() == !runs)
    }

    /// No off switch (owner, 2026-12-11): every build ships it.
    @Test func packagesShipsInEveryBuild() {
        #expect(UpdateIntro.packages.ships)
    }

    /// The Messages release (owner, 2026-12-06): the TestFlight app (the bundle id without `.dev`,
    /// as under `swift test`) ships the update intro, so updaters meet Messages once.
    @Test func messagesShipsInEveryBuild() {
        #expect(UpdateIntro.messages.ships)
        #expect(FixedChoices.updateIntroMessagesShips)
    }

    #if os(iOS)
    /// Onboarding has the Messages step for a real user; an isolated test run only when asked.
    @MainActor @Test func onboardingOffersMessagesOutsideTestRuns() {
        #expect(IntroModel.offersMessagesStep(arguments: []))
        #expect(!IntroModel.offersMessagesStep(arguments: ["-PlainInMemoryStore"]))
        #if DEBUG
        #expect(IntroModel.offersMessagesStep(arguments: ["-PlainInMemoryStore", "-PlainIntroMessages"]))
        #endif
    }
    #endif
}

@Suite struct UpdateIntroOverrideTests {
    @Test func realLaunch() {
        #expect(UpdateIntroOverride.from([]) == .none)
        #expect(UpdateIntroOverride.from([UpdateIntroOverride.skipArgument]) == .off)
    }

    /// Isolation turns it off; the due argument works in any build, isolated only.
    @Test func isolatedRuns() {
        #expect(UpdateIntroOverride.from(["-PlainInMemoryStore"]) == .off)
        #expect(UpdateIntroOverride.from(["-PlainInMemoryStore", "-PlainUpdateIntroDue", "scripted"]) == .due(scriptedCheck: true))
        #expect(UpdateIntroOverride.from(["-PlainTestStore", "-PlainUpdateIntroDue", "real"]) == .due(scriptedCheck: false))
        // Outside an isolated run it never reaches a user.
        #expect(UpdateIntroOverride.from(["-PlainUpdateIntroDue", "scripted"]) == .none)
        // Skip wins over everything.
        #expect(UpdateIntroOverride.from(["-PlainInMemoryStore", "-PlainUpdateIntroDue", "scripted", "-PlainSkipUpdateIntro"]) == .off)
    }

    #if DEBUG
    @Test func debugArguments() {
        #expect(UpdateIntroOverride.from(["-PlainInMemoryStore", "-PlainShowUpdateIntro"]) == .show)
        #expect(UpdateIntroOverride.from(["-PlainInMemoryStore", "-PlainRespectUpdateIntroSeen"]) == .respectSeen)
        // Due comes before Show, Show before Respect.
        #expect(UpdateIntroOverride.from(["-PlainInMemoryStore", "-PlainShowUpdateIntro", "-PlainUpdateIntroDue", "real"]) == .due(scriptedCheck: false))
        #expect(UpdateIntroOverride.from(["-PlainInMemoryStore", "-PlainRespectUpdateIntroSeen", "-PlainShowUpdateIntro"]) == .show)
        // Not outside an isolated run.
        #expect(UpdateIntroOverride.from(["-PlainShowUpdateIntro"]) == .none)
    }

    @Test func fixtures() {
        let isolated = ["-PlainInMemoryStore", "-PlainUpdateIntroFixture"]
        #expect(UpdateIntros.presentedSlides([.messages], arguments: isolated + ["one"]) == [.inside])
        #expect(UpdateIntros.presentedSlides([.messages], arguments: isolated + ["two"]) == [.inside, .messages])
        #expect(UpdateIntros.presentedSlides([.messages], arguments: ["-PlainUpdateIntroFixture", "two"]) == [.messages])
        #expect(UpdateIntros.presentedSlides([.messages], arguments: isolated + ["packages"]) == [.packages])
        #expect(UpdateIntros.presentedSlides([.packages], arguments: isolated + ["messages"]) == [.messages])
    }
    #endif
}

@Suite struct UpdateIntroRulesTests {
    private func might(
        _ current: UpdateIntro? = intro(), override: UpdateIntroOverride = .none, introSeen: Bool = true, seen: Bool = false,
        onboarded: Bool = false, instance: Bool = true, command: Bool = false, splash: Bool = true
    ) -> Bool {
        UpdateIntroRules.mightShow(
            current: current, override: override, introSeen: introSeen, seen: seen, onboardedThisLaunch: onboarded,
            instanceMightShow: instance, launchedForCommand: command, hasSplash: splash)
    }

    /// update-intro.md §2.4 and §3.1, one row each. The opening screen is not an input (owner,
    /// 2026-12-07): `.search`, `.searchOverLastTab` and `.lastTab` all may show it.
    @Test func whoAndWhen() {
        #expect(might())
        #expect(!might(nil), "no current intro")
        #expect(!might(intro(ships: false)), "ships off")
        #expect(!might(introSeen: false), "never finished onboarding: still a new user")
        #expect(!might(seen: true), "seen")
        #expect(!might(onboarded: true), "never onboarding and an update intro in one launch")
        #expect(!might(instance: false))
        #expect(!might(command: true), "a link always wins")
        #expect(!might(splash: false), "no splash: a return, a new window, a link")
        #expect(!might(override: .off))
    }

    /// The forced arguments skip the keys and the ships flag, never the splash or the link.
    @Test func forcedArguments() {
        #expect(might(intro(ships: false), override: .show, introSeen: false, seen: true))
        #expect(might(intro(ships: false), override: .due(scriptedCheck: false), seen: true))
        #expect(!might(override: .show, command: true))
        #expect(!might(override: .due(scriptedCheck: true), splash: false))
        // Respect: the keys decide, in a build where it does not ship.
        #expect(might(intro(ships: false), override: .respectSeen))
        #expect(!might(intro(ships: false), override: .respectSeen, seen: true))
    }

    private func validate(
        ending: String = "metal", check: UpdateIntroCheck? = .show, override: UpdateIntroOverride = .none, seen: Bool = false,
        stillDue: Bool = true, blocker: String? = nil, slot: Bool = true
    ) -> String? {
        UpdateIntroRules.validate(ending: ending, check: check, override: override, seen: seen, stillDue: stillDue, blocker: blocker) { slot }
    }

    /// §3.4 validation, a step each.
    @Test func validation() {
        #expect(validate() == nil)
        #expect(validate(ending: "iris") == nil)
        #expect(validate(ending: "crossfade") == nil)
        // Owner, 2026-12-07: a touch, typing or a resize that cut the splash short, and a splash
        // whose pictures were late, still show it; only the app leaving defers it.
        #expect(validate(ending: "skipped") == nil)
        #expect(validate(ending: "missed") == nil)
        #expect(validate(ending: "left") == "splash:left")
        #expect(validate(check: nil) == "late")
        #expect(validate(seen: true) == "seen")
        #expect(validate(stillDue: false) == "stillDue")
        #expect(validate(blocker: "inactive") == "inactive")
        #expect(validate(blocker: "busy") == "busy")
        #expect(validate(slot: false) == "tipSlot")
        // Forced: steps 2 (scripted and Show only) and 3 pass by force; 1, 4, 5, 6 always run.
        #expect(validate(check: nil, override: .show, seen: true, stillDue: false) == nil)
        #expect(validate(check: nil, override: .due(scriptedCheck: false)) == "late")
        #expect(validate(override: .due(scriptedCheck: false), seen: true) == nil)
        #expect(validate(ending: "left", override: .show) == "splash:left")
        #expect(validate(blocker: "keys") == "keys")
        #expect(validate(override: .show, blocker: "busy") == "busy")
    }

    /// The tip slot is claimed only when everything else passed: a failed validation never
    /// spends the launch's one tip.
    @Test func tipSlotClaimedLast() {
        var claimed = false
        _ = UpdateIntroRules.validate(ending: "metal", check: .show, override: .none, seen: true, stillDue: true, blocker: nil) {
            claimed = true
            return true
        }
        #expect(!claimed)
    }

    /// A splash that ends before the check answered waits for it (a `missed` splash always
    /// does); the app leaving never waits.
    @Test func waitsForTheCheck() {
        #expect(UpdateIntroRules.waitsForCheck(ending: "missed", check: nil))
        #expect(UpdateIntroRules.waitsForCheck(ending: "skipped", check: nil))
        #expect(!UpdateIntroRules.waitsForCheck(ending: "metal", check: .show))
        #expect(!UpdateIntroRules.waitsForCheck(ending: "left", check: nil))
    }
}

/// A scene for the attempt, recording what it was asked to do.
@MainActor
private final class FakeHost: UpdateIntroHost {
    var blocker: String?
    var slot = true
    var searchUnchanged = true
    var releases: [Bool] = []
    var presented: [Int] = []
    var slides: [UpdateIntroSlide] = []
    var dismissed: [(UpdateIntroCloseReason, Bool)] = []

    func updateIntroBlocker() -> String? { blocker }
    func claimUpdateIntroTipSlot() -> Bool { slot }
    var updateIntroSearchUnchanged: Bool { searchUnchanged }
    func releaseUpdateIntroHold(reload: Bool) { releases.append(reload) }
    func presentUpdateIntro(_ intro: UpdateIntro, slides: [UpdateIntroSlide], generation: Int) {
        presented.append(generation)
        self.slides = slides
    }
    func dismissUpdateIntro(_ reason: UpdateIntroCloseReason, restoreFocus: Bool, generation: Int) {
        dismissed.append((reason, restoreFocus))
    }
}

@MainActor
@Suite struct UpdateIntroAttemptTests {
    private func pending(_ intro: UpdateIntro = intro(), override: UpdateIntroOverride = .none) -> (UpdateIntroAttempt, FakeHost, UserDefaults) {
        let defaults = freshDefaults()
        let attempt = UpdateIntroAttempt(defaults: defaults)
        let host = FakeHost()
        #expect(attempt.begin(intro, override: override, host: host))
        return (attempt, host, defaults)
    }

    @Test func showsOnANaturalEndAfterShow() {
        let (attempt, host, defaults) = pending()
        attempt.checkAnswered(.show, generation: attempt.generation)
        attempt.splashEnded("metal")
        #expect(attempt.phase == .shown)
        #expect(host.presented == [attempt.generation])
        // Counted the moment it is visible.
        #expect(UpdateIntroGate.isSeen(intro(), defaults: defaults))
        #expect(host.releases.isEmpty, "the hold stays while it is up")
    }

    @Test func onlyOncePerProcess() {
        let (attempt, host, _) = pending()
        #expect(!attempt.begin(intro(), override: .none, host: host))
    }

    @Test func checkAnswers() {
        let (notNeeded, notNeededHost, defaults) = pending()
        notNeeded.checkAnswered(.notNeeded("session"), generation: notNeeded.generation)
        #expect(notNeeded.phase == .abandoned)
        #expect(UpdateIntroGate.isSeen(intro(), defaults: defaults), "not needed marks it")
        #expect(notNeededHost.releases == [true])

        let (notNow, _, notNowDefaults) = pending()
        notNow.checkAnswered(.notNow("offline"), generation: notNow.generation)
        #expect(notNow.phase == .abandoned)
        #expect(!UpdateIntroGate.isSeen(intro(), defaults: notNowDefaults), "not now writes nothing")
        // A late splash end after an abandon does nothing.
        notNow.splashEnded("metal")
        #expect(notNow.phase == .abandoned)
    }

    /// The splash ended first: the intro waits for the check, then shows (a `missed` splash ends
    /// before the first frame, the check starts after it).
    @Test func waitsForALateCheck() {
        for ending in ["missed", "metal", "skipped"] {
            let (attempt, host, defaults) = pending()
            attempt.splashEnded(ending, checkWait: .seconds(60))
            #expect(attempt.phase == .pending, "\(ending)")
            #expect(host.presented.isEmpty)
            attempt.checkAnswered(.show, generation: attempt.generation)
            #expect(attempt.phase == .shown, "\(ending)")
            #expect(UpdateIntroGate.isSeen(intro(), defaults: defaults))
        }
        // A late "not needed" still marks it; a late "not now" defers it.
        let (needed, _, neededDefaults) = pending()
        needed.splashEnded("missed", checkWait: .seconds(60))
        needed.checkAnswered(.notNeeded("session"), generation: needed.generation)
        #expect(needed.phase == .abandoned)
        #expect(UpdateIntroGate.isSeen(intro(), defaults: neededDefaults))
    }

    /// A forced run's scripted check answers as the check starts, after the first frame: a
    /// `missed` splash (before the first frame) waits for it, as in a real launch.
    @Test func aMissedSplashWaitsForTheFirstFrame() {
        let (attempt, host, _) = pending(override: .show)
        attempt.splashEnded("missed", checkWait: .seconds(60))
        #expect(attempt.phase == .pending)
        #expect(host.presented.isEmpty)
        attempt.startCheck()
        #expect(attempt.phase == .shown)
    }

    /// The app leaves the foreground while the attempt waits (for the check, or before its
    /// splash ended): next cold launch. A shown intro stays.
    @Test func leavingEndsAPendingAttempt() {
        let (waiting, waitingHost, defaults) = pending()
        waiting.splashEnded("missed", checkWait: .seconds(60))
        waiting.sceneLeft(FakeHost())
        #expect(waiting.phase == .pending, "only the owner scene's leaving")
        waiting.sceneLeft(waitingHost)
        #expect(waiting.phase == .abandoned)
        waiting.checkAnswered(.show, generation: waiting.generation)
        #expect(waitingHost.presented.isEmpty)
        #expect(!UpdateIntroGate.isSeen(intro(), defaults: defaults))

        let (shown, shownHost, _) = pending(override: .show)
        shown.startCheck()
        shown.splashEnded("metal")
        shown.sceneLeft(shownHost)
        #expect(shown.phase == .shown)
    }

    /// A check that does not answer within the wait (the slow first launch after an update;
    /// owner bug, build 2612191358): the keyboard is given back and the attempt waits on. A late
    /// "show" still shows it in the same launch while the browser is as the launch left it.
    @Test func aLateCheckStillShowsAtTheUntouchedStart() async throws {
        let (attempt, host, defaults) = pending()
        #expect(attempt.holdsKeyboard)
        attempt.splashEnded("metal", checkWait: .milliseconds(20))
        await attempt.waitSettled()
        #expect(!attempt.holdsKeyboard)
        #expect(attempt.phase == .pending, "late is not the end")
        #expect(host.releases == [true], "the keyboard comes back at the wait's end")
        #expect(host.presented.isEmpty)
        attempt.checkAnswered(.show, generation: attempt.generation)
        #expect(attempt.phase == .shown)
        #expect(host.presented.count == 1)
        #expect(UpdateIntroGate.isSeen(intro(), defaults: defaults))
    }

    /// A late "show" after the person moved on (a page, a sheet, typing: `busy`): nothing shows,
    /// nothing is written, and the next return to Plain tries again.
    @Test func aLateCheckAfterThePersonMovedOnShowsNothing() async throws {
        let (attempt, host, defaults) = pending()
        attempt.splashEnded("metal", checkWait: .milliseconds(20))
        await attempt.waitSettled()
        host.blocker = "busy"
        attempt.checkAnswered(.show, generation: attempt.generation)
        #expect(attempt.phase == .abandoned)
        #expect(attempt.abandonReason == "busy")
        #expect(host.presented.isEmpty)
        #expect(!UpdateIntroGate.isSeen(intro(), defaults: defaults))
        #expect(UpdateIntroRules.retries(after: "busy"))
        // A late "not needed" still marks it.
        let (needed, _, neededDefaults) = pending()
        needed.splashEnded("metal", checkWait: .milliseconds(20))
        await needed.waitSettled()
        needed.checkAnswered(.notNeeded("session"), generation: needed.generation)
        #expect(needed.phase == .abandoned)
        #expect(UpdateIntroGate.isSeen(intro(), defaults: neededDefaults))
    }

    /// Every ending but the app leaving shows it (owner, 2026-12-07).
    @Test func everyEnding() {
        for ending in ["metal", "iris", "crossfade", "skipped", "missed"] {
            let (attempt, host, _) = pending(override: .show)
            attempt.startCheck()
            attempt.splashEnded(ending)
            #expect(attempt.phase == .shown, "\(ending) \(attempt.phase) \(host.presented)")
        }
        let (attempt, host, _) = pending(override: .show)
        attempt.startCheck()
        attempt.splashEnded("left")
        #expect(attempt.phase == .abandoned)
        #expect(host.releases == [true])
    }

    /// A key that reached the app, a finger still down, or a launch screen the person changed
    /// (typed, closed the search, opened the bar or another tab, tapped a link): the next cold
    /// launch.
    @Test func aKeyOrAChangeDefersIt() {
        for blocker in ["keys", "touching", "busy"] {
            let (attempt, host, defaults) = pending(override: .show)
            host.blocker = blocker
            attempt.startCheck()
            attempt.splashEnded("skipped")
            #expect(attempt.phase == .abandoned, "\(blocker)")
            #expect(!UpdateIntroGate.isSeen(intro(), defaults: defaults))
        }
    }

    /// An abandon gives a still-focused field its keyboard back, typed into or not; only a
    /// command or the scene leaving keeps it down.
    @Test func abandonReloadsUnlessAbrupt() {
        let (attempt, host, _) = pending(override: .show)
        host.searchUnchanged = false
        host.blocker = "busy"
        attempt.startCheck()
        attempt.splashEnded("skipped")
        #expect(host.releases == [true])
        let (gone, goneHost, _) = pending(override: .show)
        gone.sceneDisconnected(goneHost)
        #expect(goneHost.releases == [false])
    }

    @Test func commands() {
        // Before validation.
        let (before, beforeHost, _) = pending(override: .show)
        before.commandArrived()
        #expect(before.phase == .abandoned)
        #expect(beforeHost.releases == [false], "a command's page: no keyboard")
        before.splashEnded("metal")
        #expect(beforeHost.presented.isEmpty)

        // While it is up: removed at once, no focus.
        let (shown, shownHost, _) = pending(override: .show)
        shown.startCheck()
        shown.splashEnded("metal")
        shown.commandArrived()
        #expect(shown.phase == .closing(.command))
        #expect(shownHost.dismissed.map(\.0) == [.command])
        #expect(shownHost.dismissed.map(\.1) == [false])

        // During the dissolve: the close turns abrupt once; a second command does nothing more.
        let (closing, closingHost, _) = pending(override: .show)
        closing.startCheck()
        closing.splashEnded("metal")
        closing.close(.done)
        closing.commandArrived()
        closing.commandArrived()
        #expect(closing.phase == .closing(.command))
        #expect(closingHost.dismissed.map(\.0) == [.done, .command])
        #expect(closingHost.dismissed.map(\.1) == [true, false])
        closing.closed(generation: closing.generation)
        #expect(closing.phase == .closed)
        // After closed: nothing.
        closing.commandArrived()
        #expect(closingHost.dismissed.count == 2)
    }

    @Test func closeIsIdempotentAndGenerationChecked() {
        let (attempt, host, _) = pending(override: .show)
        attempt.startCheck()
        attempt.splashEnded("metal")
        attempt.close(.notNow, generation: attempt.generation + 1)
        #expect(attempt.phase == .shown, "a stale presentation's close does nothing")
        attempt.close(.notNow, generation: attempt.generation)
        attempt.close(.done)
        #expect(attempt.phase == .closing(.notNow))
        #expect(host.dismissed.count == 1)
        attempt.closed(generation: attempt.generation - 1)
        #expect(attempt.phase == .closing(.notNow))
    }

    @Test func focusComesBackOnlyToAnUnchangedSearch() {
        let (attempt, host, _) = pending(override: .show)
        attempt.startCheck()
        attempt.splashEnded("metal")
        host.searchUnchanged = false
        attempt.close(.done)
        #expect(host.dismissed.first?.1 == false)
    }

    @Test func onlyTheOwnerScenesDisconnection() {
        let (attempt, host, _) = pending(override: .show)
        attempt.sceneDisconnected(FakeHost())
        #expect(attempt.phase == .pending)
        attempt.sceneDisconnected(host)
        #expect(attempt.phase == .abandoned)
    }

    @Test func validationFailures() {
        let (busy, busyHost, defaults) = pending(override: .show)
        busyHost.blocker = "busy"
        busy.startCheck()
        busy.splashEnded("metal")
        #expect(busy.phase == .abandoned)
        #expect(!UpdateIntroGate.isSeen(intro(), defaults: defaults))

        let (slot, slotHost, _) = pending(override: .show)
        slotHost.slot = false
        slot.startCheck()
        slot.splashEnded("metal")
        #expect(slot.phase == .abandoned)
    }

    @Test func replayAfterTheLaunch() {
        let defaults = freshDefaults()
        let attempt = UpdateIntroAttempt(defaults: defaults)
        let host = FakeHost()
        #expect(attempt.replay(intro(), host: host))
        #expect(attempt.phase == .shown)
        #expect(!attempt.replay(intro(), host: host), "not while one is up")
        attempt.close(.done)
        attempt.closed(generation: attempt.generation)
        #expect(attempt.replay(intro(), host: host))
        #expect(host.presented.count == 2)
    }
}

@Suite struct MessagesUpdateEligibilityTests {
    private func eligibility(
        session: MessagesPresence = .absent, key: MessagesPresence = .absent, online: Bool = true, signedIn: Bool = false
    ) -> MessagesUpdateEligibility {
        MessagesUpdateEligibility(probe: MessagesUpdateProbe(
            session: { session }, accountKey: { key }, hasSession: { signedIn }, networkSatisfied: { online }))
    }

    /// messages-update-intro.md §1.2, every outcome.
    @Test func checks() async {
        #expect(await eligibility().check() == .show)
        #expect(await eligibility(session: .present).check() == .notNeeded("session"))
        #expect(await eligibility(key: .present).check() == .notNeeded("accountKey"))
        #expect(await eligibility(session: .present, key: .unavailable).check() == .notNeeded("session"))
        #expect(await eligibility(session: .unavailable, key: .present).check() == .notNeeded("accountKey"))
        #expect(await eligibility(session: .unavailable).check() == .notNow("keychain"))
        #expect(await eligibility(key: .unavailable).check() == .notNow("keychain"))
        #expect(await eligibility(online: false).check() == .notNow("offline"))
    }

    /// The live reads answer true, false or nil (unreadable).
    @Test func presenceFromAKeychainRead() {
        #expect(MessagesPresence(true) == .present)
        #expect(MessagesPresence(false) == .absent)
        #expect(MessagesPresence(nil) == .unavailable)
    }

    @MainActor @Test func stillDueUntilASignIn() {
        #expect(eligibility().stillDue())
        #expect(!eligibility(signedIn: true).stillDue())
        #expect(eligibility().mightShow())
    }
}

@Suite struct PackagesUpdateEligibilityTests {
    private func eligibility(saved: Bool?) -> PackagesUpdateEligibility {
        PackagesUpdateEligibility(probe: PackagesUpdateProbe(hasSavedPackage: { saved }))
    }

    /// packages-update-intro.md §1.2, every outcome.
    @Test func checks() async {
        #expect(await eligibility(saved: false).check() == .show)
        #expect(await eligibility(saved: true).check() == .notNeeded("saved"))
        #expect(await eligibility(saved: nil).check() == .notNow("store"))
    }

    /// Unwired (no database handed over yet), the store reads as unreadable: not now, never a
    /// showing to someone who may have saved packages.
    @Test func unwiredWaits() async {
        #expect(await PackagesUpdateEligibility(probe: PackagesUpdateProbe()).check() == .notNow("store"))
    }

    /// The live read against a real database: empty shows, one saved package is not needed.
    @Test func liveRead() async throws {
        let database = try AppDatabase.inMemory()
        let live = PackagesUpdateEligibility(probe: .live(database: { database }))
        #expect(await live.check() == .show)
        try await database.savePackage(key: "1Z999AA10123456784", code: "1Z999AA10123456784", carrier: .ups, name: "Shoes")
        #expect(await live.check() == .notNeeded("saved"))
        let closed = PackagesUpdateEligibility(probe: .live(database: { nil }))
        #expect(await closed.check() == .notNow("store"))
    }

    @MainActor @Test func mightShowAndStillDue() {
        #expect(eligibility(saved: false).mightShow())
        #expect(eligibility(saved: false).stillDue())
    }
}

/// An eligibility with one fixed answer.
private nonisolated struct Answers: UpdateIntroEligibility {
    let answer: UpdateIntroCheck
    func mightShow() -> Bool { true }
    nonisolated func check() async -> UpdateIntroCheck { answer }
    func stillDue() -> Bool { true }
}

/// Falling through (update-intro.md §3.3; owner bug, build 2612191241): an intro whose check
/// answers "not needed" (Messages for someone signed in) hands the same launch to the next
/// unseen declared intro (Packages), so the first intro that should show does show. At most one
/// shows per launch; "not now" keeps its turn; a new user never meets one.
@MainActor
@Suite struct UpdateIntroFallThroughTests {
    private func pair(_ first: UpdateIntroCheck, _ second: UpdateIntroCheck) -> (UpdateIntro, UpdateIntro) {
        (UpdateIntro(id: "first-2026-12", sequence: 1, slides: [.messages], ships: true, eligibility: Answers(answer: first)),
         UpdateIntro(id: "second-2026-12", sequence: 2, slides: [.packages], ships: true, eligibility: Answers(answer: second)))
    }

    /// One cold launch on `defaults`, as the scene runs it: the current intro and its followers,
    /// the check after the first frame, the splash's natural end. Returns the attempt once it has
    /// decided.
    private func launch(
        _ declared: [UpdateIntro], defaults: UserDefaults, host: FakeHost = FakeHost(), onboarded: Bool = false,
        introSeen: Bool = true
    ) async throws -> UpdateIntroAttempt? {
        guard let current = UpdateIntros.current(defaults: defaults, declared: declared) else { return nil }
        let might = UpdateIntroRules.mightShow(
            current: current, override: .none, introSeen: introSeen, seen: UpdateIntroGate.isSeen(current, defaults: defaults),
            onboardedThisLaunch: onboarded, instanceMightShow: true, launchedForCommand: false, hasSplash: true)
        guard might else { return nil }
        let followers = UpdateIntroRules.followers(
            of: current, declared: declared, override: .none,
            isSeen: { UpdateIntroGate.isSeen($0, defaults: defaults) }, instanceMightShow: { _ in true })
        let attempt = UpdateIntroAttempt(defaults: defaults)
        #expect(attempt.begin(current, followers: followers, override: .none, host: host))
        attempt.splashEnded("metal", checkWait: .seconds(60))
        attempt.startCheck()
        await attempt.checksSettled()
        #expect(attempt.phase != .pending)
        return attempt
    }

    @Test func notNeededFallsThroughToTheNextInTheSameLaunch() async throws {
        let defaults = freshDefaults()
        let (first, second) = pair(.notNeeded("session"), .show)
        let host = FakeHost()
        let attempt = try #require(try await launch([first, second], defaults: defaults, host: host))
        #expect(attempt.phase == .shown)
        #expect(attempt.intro?.id == second.id)
        #expect(host.presented.count == 1, "one intro per launch")
        #expect(UpdateIntroGate.isSeen(first, defaults: defaults))
        #expect(UpdateIntroGate.isSeen(second, defaults: defaults))
        // Never again: the next launch has nothing.
        #expect(try await launch([first, second], defaults: defaults) == nil)
    }

    @Test func firstAlreadySeenTheSecondShows() async throws {
        let defaults = freshDefaults()
        let (first, second) = pair(.notNeeded("session"), .show)
        UpdateIntroGate.markSeen(first, defaults: defaults)
        let host = FakeHost()
        let attempt = try #require(try await launch([first, second], defaults: defaults, host: host))
        #expect(attempt.phase == .shown)
        #expect(attempt.intro?.id == second.id)
        #expect(host.presented.count == 1)
    }

    @Test func notNowKeepsBothQueued() async throws {
        let defaults = freshDefaults()
        let (first, second) = pair(.notNow("offline"), .show)
        let host = FakeHost()
        let attempt = try #require(try await launch([first, second], defaults: defaults, host: host))
        #expect(attempt.phase == .abandoned)
        #expect(host.presented.isEmpty)
        #expect(!UpdateIntroGate.isSeen(first, defaults: defaults))
        #expect(!UpdateIntroGate.isSeen(second, defaults: defaults))
        #expect(UpdateIntros.current(defaults: defaults, declared: [first, second])?.id == first.id)
    }

    @Test func bothNotNeededShowNothingAndMarkBoth() async throws {
        let defaults = freshDefaults()
        let (first, second) = pair(.notNeeded("session"), .notNeeded("saved"))
        let host = FakeHost()
        let attempt = try #require(try await launch([first, second], defaults: defaults, host: host))
        #expect(attempt.phase == .abandoned)
        #expect(host.presented.isEmpty)
        #expect(host.releases == [true])
        #expect(UpdateIntroGate.isSeen(first, defaults: defaults))
        #expect(UpdateIntroGate.isSeen(second, defaults: defaults))
        #expect(UpdateIntros.current(defaults: defaults, declared: [first, second]) == nil)
    }

    /// The first not needed, the second not now: nothing this launch, the second next launch.
    @Test func notNowAfterAFallThroughWaitsForTheNextLaunch() async throws {
        let defaults = freshDefaults()
        let (first, second) = pair(.notNeeded("session"), .notNow("store"))
        let attempt = try #require(try await launch([first, second], defaults: defaults))
        #expect(attempt.phase == .abandoned)
        #expect(UpdateIntroGate.isSeen(first, defaults: defaults))
        #expect(!UpdateIntroGate.isSeen(second, defaults: defaults))
        #expect(UpdateIntros.current(defaults: defaults, declared: [first, second])?.id == second.id)
    }

    /// Both would show: only the first, this launch; the second on the next; then none. Each once.
    @Test func atMostOnePerLaunchEachOnce() async throws {
        let defaults = freshDefaults()
        let (first, second) = pair(.show, .show)
        let one = FakeHost(), two = FakeHost()
        let attempt = try #require(try await launch([first, second], defaults: defaults, host: one))
        #expect(attempt.intro?.id == first.id)
        #expect(one.presented.count == 1)
        #expect(!attempt.begin(second, override: .none, host: one), "one attempt per process")
        #expect(!UpdateIntroGate.isSeen(second, defaults: defaults))
        let next = try #require(try await launch([first, second], defaults: defaults, host: two))
        #expect(next.intro?.id == second.id)
        #expect(two.presented.count == 1)
        #expect(try await launch([first, second], defaults: defaults) == nil)
    }

    /// A new install: onboarding (finished, skipped or interrupted) and never an update intro,
    /// in that launch or later.
    @Test func aNewUserNeverMeetsOne() async throws {
        let (first, second) = pair(.show, .show)
        // Before onboarding finishes (first launch, or onboarding interrupted by a kill or a link):
        // the intro key is unset, so nothing is due, whatever the update intros' keys say.
        let interrupted = freshDefaults()
        #expect(try await launch([first, second], defaults: interrupted, introSeen: false) == nil)
        // The launch onboarding showed in: never.
        #expect(try await launch([first, second], defaults: freshDefaults(), onboarded: true) == nil)
        // Onboarding finished or skipped (one writer, `IntroViewController.finished`): every
        // declared intro is spent, so no later launch has one.
        let onboarded = freshDefaults()
        UpdateIntroGate.onboardingFinished(defaults: onboarded)
        #expect(UpdateIntros.declared.allSatisfy { UpdateIntroGate.isSeen($0, defaults: onboarded) })
        #expect(UpdateIntros.current(defaults: onboarded) == nil)
    }

    @Test func followers() {
        let defaults = freshDefaults()
        let a = intro("a-2026-12", sequence: 1), b = intro("b-2026-12", sequence: 2)
        let off = intro("c-2026-12", sequence: 3, ships: false), d = intro("d-2026-12", sequence: 4)
        let all = [a, b, off, d]
        let seen: (UpdateIntro) -> Bool = { UpdateIntroGate.isSeen($0, defaults: defaults) }
        let ids = { (o: UpdateIntroOverride) in
            UpdateIntroRules.followers(of: a, declared: all, override: o, isSeen: seen, instanceMightShow: { _ in true }).map(\.id)
        }
        #expect(ids(.none) == ["b-2026-12", "d-2026-12"], "after the current one, shipping only")
        #expect(ids(.respectSeen) == ["b-2026-12", "c-2026-12", "d-2026-12"])
        #expect(ids(.show).isEmpty, "a forced run is about the current intro alone")
        #expect(ids(.due(scriptedCheck: false)).isEmpty)
        #expect(ids(.off).isEmpty)
        UpdateIntroGate.markSeen(b, defaults: defaults)
        #expect(ids(.none) == ["d-2026-12"])
        #expect(UpdateIntroRules.followers(
            of: a, declared: all, override: .none, isSeen: seen, instanceMightShow: { $0.id != "d-2026-12" }).isEmpty)
    }
}

/// A cut-short launch tries again on the return to Plain (owner bug, builds 2612191241 and
/// 2612191358: the first launch after the update was cut short, every later open was a return
/// to a suspended Plain, and the intro waited for a cold launch that never came). The state is
/// the real keys build 2612190416 wrote for someone who finished onboarding and met Messages'
/// intro: `PlainIntroSeen`, `PlainUpdateIntrosSeen` = messages, `PlainUpdateIntroNewest` = 1.
@MainActor
@Suite struct UpdateIntroResumeTests {
    /// The keys build 2612190416 (git b9a56d042) left after Messages' intro showed: its
    /// `UpdateIntroGate.markSeen(.messages)` and `IntroGate.markSeen()`.
    private func updaterFrom2612190416() -> UserDefaults {
        let defaults = freshDefaults()
        defaults.set(true, forKey: IntroGate.seenKey)
        defaults.set(["messages-2026-12": 1], forKey: UpdateIntroGate.seenKey)
        defaults.set(1, forKey: UpdateIntroGate.newestKey)
        return defaults
    }

    private func packages(_ answer: UpdateIntroCheck = .show) -> UpdateIntro {
        UpdateIntro(id: UpdateIntro.packages.id, sequence: UpdateIntro.packages.sequence, slides: [.packages], ships: true,
                    eligibility: Answers(answer: answer))
    }

    /// What the scene asks before beginning (a launch) or resuming (a return): nil when nothing
    /// is due.
    private func due(_ defaults: UserDefaults, declared: [UpdateIntro], onboarded: Bool = false) -> UpdateIntro? {
        guard let current = UpdateIntros.current(defaults: defaults, declared: declared) else { return nil }
        let might = UpdateIntroRules.mightShow(
            current: current, override: .none, introSeen: defaults.bool(forKey: IntroGate.seenKey),
            seen: UpdateIntroGate.isSeen(current, defaults: defaults), onboardedThisLaunch: onboarded,
            instanceMightShow: true, launchedForCommand: false, hasSplash: true)
        return might ? current : nil
    }

    @Test func theOldBuildsKeysMakePackagesDue() {
        let defaults = updaterFrom2612190416()
        let declared = [UpdateIntro.messages, packages()]
        #expect(due(defaults, declared: declared)?.id == "packages-2026-12")
        // Newest raised to 2 by the update's first frame still leaves it due.
        UpdateIntroGate.raiseNewest(to: packages(), defaults: defaults)
        #expect(due(defaults, declared: declared)?.id == "packages-2026-12")
    }

    @Test func aCutShortLaunchShowsOnTheReturnOnce() async throws {
        let defaults = updaterFrom2612190416()
        let declared = [UpdateIntro.messages, packages()]
        let host = FakeHost()
        let attempt = UpdateIntroAttempt(defaults: defaults)
        let current = try #require(due(defaults, declared: declared))
        #expect(attempt.begin(current, override: .none, host: host))
        attempt.startCheck()
        await attempt.checksSettled()
        // The person left during the splash.
        attempt.splashEnded("left")
        #expect(attempt.phase == .abandoned)
        #expect(!UpdateIntroGate.isSeen(current, defaults: defaults))
        // The return: shown, and counted.
        let again = try #require(due(defaults, declared: declared))
        #expect(attempt.resume(again, override: .none, host: host, checkWait: .seconds(60)))
        await attempt.checksSettled()
        #expect(attempt.phase == .shown)
        #expect(host.presented.count == 1)
        #expect(UpdateIntroGate.isSeen(current, defaults: defaults))
        // Closed: no later return, cold launch or further update has one.
        attempt.close(.done)
        attempt.closed(generation: attempt.generation)
        #expect(!attempt.resume(again, override: .none, host: host))
        #expect(due(defaults, declared: declared) == nil)
        #expect(host.presented.count == 1)
    }

    @Test func everyCutShortReasonRetriesAndFinalOnesDoNot() {
        for reason in ["splash:left", "left", "late", "busy", "keys", "touching", "inactive", "tipSlot", "command",
                       "disconnected", "notNow:store", "notNow:offline"] {
            #expect(UpdateIntroRules.retries(after: reason), "\(reason)")
        }
        for reason in ["notNeeded:saved", "notNeeded:session", "seen", "stillDue", "onboarded"] {
            #expect(!UpdateIntroRules.retries(after: reason), "\(reason)")
        }
    }

    @Test func notNeededIsFinalForTheProcess() async throws {
        let defaults = updaterFrom2612190416()
        let host = FakeHost()
        let attempt = UpdateIntroAttempt(defaults: defaults)
        let saved = packages(.notNeeded("saved"))
        #expect(attempt.begin(saved, override: .none, host: host))
        attempt.startCheck()
        await attempt.checksSettled()
        #expect(attempt.phase == .abandoned)
        #expect(UpdateIntroGate.isSeen(saved, defaults: defaults))
        #expect(!attempt.resume(saved, override: .none, host: host))
    }

    @Test func aLaunchForALinkHasNoneUntilTheReturn() async throws {
        let defaults = updaterFrom2612190416()
        let host = FakeHost()
        let attempt = UpdateIntroAttempt(defaults: defaults)
        // No splash, so no attempt began: the return is the first chance.
        #expect(attempt.resume(packages(), override: .none, host: host, checkWait: .seconds(60)))
        await attempt.checksSettled()
        #expect(attempt.phase == .shown)
    }

    @Test func aBusyReturnWaitsForTheNextAndATipNeverHoldsItBack() async throws {
        let defaults = updaterFrom2612190416()
        let host = FakeHost()
        host.blocker = "busy"
        host.slot = false
        let attempt = UpdateIntroAttempt(defaults: defaults)
        #expect(attempt.resume(packages(), override: .none, host: host, checkWait: .seconds(60)))
        await attempt.checksSettled()
        #expect(attempt.phase == .abandoned)
        host.blocker = nil
        #expect(attempt.resume(packages(), override: .none, host: host, checkWait: .seconds(60)))
        await attempt.checksSettled()
        #expect(attempt.phase == .shown, "a tip this process showed does not hold back a return's intro")
    }

    /// A return that brings a link (or an import, a new window) opens it: no intro over its page.
    /// The next return without one tries again.
    @Test func aReturnWithACommandShowsNothing() async throws {
        let defaults = updaterFrom2612190416()
        let host = FakeHost()
        let attempt = UpdateIntroAttempt(defaults: defaults)
        attempt.sceneEnteredBackground()
        attempt.commandArrived()
        #expect(!attempt.resume(packages(), override: .none, host: host))
        attempt.sceneEnteredBackground()
        #expect(attempt.resume(packages(), override: .none, host: host, checkWait: .seconds(60)))
        await attempt.checksSettled()
        #expect(attempt.phase == .shown)
    }

    @Test func forcedRunsAndNewUsersNeverResume() {
        let host = FakeHost()
        for override in [UpdateIntroOverride.off, .show, .due(scriptedCheck: true)] {
            #expect(!UpdateIntroAttempt(defaults: freshDefaults()).resume(packages(), override: override, host: host))
        }
        // A new user: onboarding marked every declared intro, so nothing is due to resume.
        let onboarded = freshDefaults()
        onboarded.set(true, forKey: IntroGate.seenKey)
        UpdateIntroGate.onboardingFinished(defaults: onboarded)
        #expect(due(onboarded, declared: UpdateIntros.declared) == nil)
        // The launch onboarding showed in: not due.
        #expect(due(updaterFrom2612190416(), declared: UpdateIntros.declared, onboarded: true) == nil)
        // Someone who already saw Packages' intro: never again.
        let saw = updaterFrom2612190416()
        UpdateIntroGate.markSeen(.packages, defaults: saw)
        #expect(due(saw, declared: [.messages, .packages]) == nil)
    }
}

/// The setup intro (docs/research/update-intro.md, "Setup"): each person sees the pages they lack.
@MainActor
@Suite struct SetupUpdateIntroTests {
    private func setup(
        _ session: MessagesPresence = .absent, key: MessagesPresence = .absent, online: Bool = true, offersDefault: Bool,
        signsInDuringTheSplash: Bool = false
    ) -> UpdateIntro {
        let probe = MessagesUpdateProbe(
            session: { session }, accountKey: { key }, hasSession: { signsInDuringTheSplash }, networkSatisfied: { online })
        return UpdateIntro(
            id: UpdateIntro.setup.id, sequence: UpdateIntro.setup.sequence, slides: UpdateIntro.setup.slides, ships: true,
            eligibility: SetupUpdateEligibility(probe: probe, offersDefault: { offersDefault }))
    }

    private func launch(_ intro: UpdateIntro) async -> (slides: [UpdateIntroSlide], seen: Bool) {
        let defaults = freshDefaults()
        let host = FakeHost()
        let attempt = UpdateIntroAttempt(defaults: defaults)
        #expect(attempt.begin(intro, override: .none, host: host))
        attempt.startCheck()
        await attempt.checksSettled()
        attempt.splashEnded("metal", checkWait: .seconds(60))
        return (host.slides, UpdateIntroGate.isSeen(intro, defaults: defaults))
    }

    @Test func eachPersonSeesThePagesTheyLack() async {
        #expect(await launch(setup(offersDefault: true)) == ([.defaultBrowser, .messages], true))
        #expect(await launch(setup(offersDefault: false)) == ([.messages], true))
        #expect(await launch(setup(.present, offersDefault: true)) == ([.defaultBrowser], true))
        #expect(await launch(setup(key: .present, offersDefault: true)) == ([.defaultBrowser], true))
        #expect(await launch(setup(.present, online: false, offersDefault: true)) == ([.defaultBrowser], true))
        #expect(await launch(setup(.present, offersDefault: false)) == ([], true), "nothing lacks: spent, never shown")
    }

    /// Neither can be told now: nothing shows and nothing is spent.
    @Test func itWaitsWhenItCannotTell() async {
        #expect(await launch(setup(.unavailable, offersDefault: true)) == ([], false))
        #expect(await launch(setup(key: .unavailable, offersDefault: true)) == ([], false))
        #expect(await launch(setup(online: false, offersDefault: true)) == ([], false))
    }

    /// Plain becomes the default just as the page is chosen: never an intro with no page.
    @Test func itNeverShowsWithNoPage() async {
        let offers = OSAllocatedUnfairLock(initialState: [true, true])
        let probe = MessagesUpdateProbe(
            session: { .present }, accountKey: { .present }, hasSession: { true }, networkSatisfied: { true })
        let intro = UpdateIntro(
            id: UpdateIntro.setup.id, sequence: UpdateIntro.setup.sequence, slides: UpdateIntro.setup.slides, ships: true,
            eligibility: SetupUpdateEligibility(
                probe: probe, offersDefault: { offers.withLock { $0.isEmpty ? false : $0.removeFirst() } }))
        // One yes for the check, one for the choice, then no.
        let host = FakeHost()
        let attempt = UpdateIntroAttempt(defaults: freshDefaults())
        #expect(attempt.begin(intro, override: .none, host: host))
        attempt.startCheck()
        await attempt.checksSettled()
        attempt.splashEnded("metal", checkWait: .seconds(60))
        #expect(attempt.phase == .abandoned || !host.slides.isEmpty)
    }

    /// An abandoned attempt's slow check ends after the next one's: its word is not kept.
    @Test func aLateCheckChangesNothing() async {
        let sessions = OSAllocatedUnfairLock(initialState: [MessagesPresence.present, .absent])
        let (checking, started) = AsyncStream<Void>.makeStream()
        let goOn = DispatchSemaphore(value: 0)
        let probe = MessagesUpdateProbe(
            session: {
                let mine = sessions.withLock { $0.removeFirst() }
                if mine == .present {
                    started.yield()
                    goOn.wait()
                }
                return mine
            },
            accountKey: { .absent }, hasSession: { false }, networkSatisfied: { true })
        let eligibility = SetupUpdateEligibility(probe: probe, offersDefault: { true })
        async let old = Task.detached { await eligibility.check() }.value
        for await _ in checking { break }
        _ = await Task.detached { await eligibility.check() }.value
        goOn.signal()
        _ = await old
        #expect(eligibility.dueSlides(of: .setup) == [.defaultBrowser, .messages])
    }

    /// An account made in another window during the splash: its page goes, the other stays.
    @Test func anAccountMadeDuringTheSplashDropsItsPage() async {
        #expect(await launch(setup(offersDefault: true, signsInDuringTheSplash: true)) == ([.defaultBrowser], true))
        #expect(await launch(setup(offersDefault: false, signsInDuringTheSplash: true)) == ([], true))
    }

    #if os(iOS)
    /// It looks as the intro's setup does; Messages' own update intro stays news.
    @Test func itsPagesAreSetup() {
        let both = IntroModel(update: .setup, slides: [.defaultBrowser, .messages], icon: .dawn)
        both.start()
        #expect(both.isSetupPage(.defaultBrowser))
        #expect(!both.showsSkip)
        #expect(both.rings(for: .defaultBrowser).count == 2)
        let news = IntroModel(update: .messages, slides: [.messages], icon: .dawn)
        #expect(!news.isSetupPage(.messages))
    }
    #endif
}
