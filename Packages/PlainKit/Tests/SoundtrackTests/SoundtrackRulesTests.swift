@testable import Soundtrack
import Testing

/// The soundtrack's decisions: when the transport runs, with or without sound, and how a run ends.
@Suite struct SoundtrackRulesTests {
    private typealias Command = SoundtrackRules.Command

    private func live(_ cue: SoundtrackCue = .splash) -> (SoundtrackRules, [Command]) {
        var rules = SoundtrackRules()
        _ = rules.handle(.volume(silent: false))
        let commands = rules.handle(.begin(run: 1, cue: cue))
        return (rules, commands)
    }

    private func look(otherAudio: Bool = false, pageSound: Bool = false, due: Bool = false) -> SoundtrackRules.Event {
        .look(otherAudio: otherAudio, pageSound: pageSound, due: due)
    }

    @Test func beginStartsWithSound() {
        let (rules, commands) = live()
        #expect(commands == [.start(generation: 1, cue: .splash, ducked: false)])
        #expect(rules.answer.sound == .playing)
    }

    @Test func movesAndAccentsOnlyForTheLiveRun() {
        var (rules, _) = live()
        #expect(rules.handle(.move(run: 1, cue: .promise)) == [.scene(.promise)])
        // The same cue again (a fold, a rotation) is not a change.
        #expect(rules.handle(.move(run: 1, cue: .promise)) == [])
        #expect(rules.handle(.accent(run: 1, .stamp)) == [.accent(.stamp)])
        // Another run's calls do nothing.
        #expect(rules.handle(.move(run: 7, cue: .inside)) == [])
        #expect(rules.handle(.accent(run: 7, .stamp)) == [])
        #expect(rules.handle(.end(run: 7, .cut)) == [])
        #expect(rules.phase == .live(run: 1, cue: .promise))
    }

    @Test func notActiveDucksAndKeepsItsPlace() {
        var (rules, _) = live()
        #expect(rules.handle(.active(false)) == [.duck(true)])
        #expect(rules.answer.reason == .inactive)
        #expect(rules.handle(.active(false)) == [])
        #expect(rules.handle(.active(true)) == [.duck(false)])
        #expect(rules.answer.sound == .playing)
        #expect(rules.generation == 1)
    }

    @Test func beginWhileNotActiveStartsDucked() {
        var rules = SoundtrackRules()
        _ = rules.handle(.active(false))
        #expect(rules.handle(.begin(run: 1, cue: .splash))
            == [.start(generation: 1, cue: .splash, ducked: true)])
        #expect(rules.handle(.active(true)) == [.duck(false)])
    }

    @Test func theBackgroundStopsAndAReturnStartsFromBarOne() {
        var (rules, _) = live()
        _ = rules.handle(.active(false))
        #expect(rules.handle(.foreground(false)) == [.stop(.inactive, .cut)])
        #expect(rules.handle(.foreground(true)) == [.start(generation: 2, cue: .splash, ducked: true)])
        #expect(rules.handle(.active(true)) == [.duck(false)])
    }

    @Test func anInterruptionStopsAndResumesOnlyWhenEverythingAllows() {
        var (rules, _) = live()
        #expect(rules.handle(.interrupted(true)) == [.stop(.interrupted, .cut)])
        #expect(rules.answer.reason == .interrupted)
        // The button turned the music off meanwhile: the resumption starts nothing.
        _ = rules.handle(.music(.off))
        #expect(rules.handle(.interrupted(false)) == [])
    }

    @Test func anInterruptionWithNoResumptionEndsOnTheReturnToTheFront() {
        var (rules, _) = live()
        _ = rules.handle(.interrupted(true))
        _ = rules.handle(.foreground(false))
        #expect(rules.handle(.foreground(true)) == [.start(generation: 2, cue: .splash, ducked: false)])
    }

    @Test func aNewRouteRebuildsFromBarOne() {
        var (rules, _) = live()
        _ = rules.handle(.move(run: 1, cue: .icon))
        #expect(rules.handle(.configurationChanged(generation: 1)) == [.stop(.routeChanged, .cut), .start(generation: 2, cue: .icon, ducked: false)])
        // A stale engine's notice is ignored.
        #expect(rules.handle(.configurationChanged(generation: 1)) == [])
    }

    @Test func resolveRingsOutUnderTheSoundtracksOwnership() {
        var (rules, _) = live()
        #expect(rules.handle(.end(run: 1, .resolve)) == [.finish(.resolve)])
        #expect(rules.phase == .ending(run: 1))
        // The screen goes away: nothing is cut.
        #expect(rules.handle(.released(run: 1)) == [])
        // A second resolve or fade does nothing; moves and accents are over.
        #expect(rules.handle(.end(run: 1, .fade)) == [])
        #expect(rules.handle(.move(run: 1, cue: .promise)) == [])
        #expect(rules.handle(.accent(run: 1, .stamp)) == [])
        // A stale finish is ignored; the real one stops the transport.
        #expect(rules.handle(.endingFinished(generation: 0)) == [])
        #expect(rules.handle(.endingFinished(generation: 1)) == [.stop(.ended, .cut)])
        #expect(rules.phase == .idle)
        #expect(rules.answer.button == .hidden)
        // Nothing sounds again: not on a return to the front, not on a late finish.
        #expect(rules.handle(.foreground(true)) == [])
        #expect(rules.handle(.endingFinished(generation: 1)) == [])
    }

    @Test func aCutEscalatesAnEnding() {
        var (rules, _) = live()
        _ = rules.handle(.end(run: 1, .fade))
        #expect(rules.handle(.end(run: 1, .cut)) == [.stop(.ended, .takeover)])
        #expect(rules.phase == .idle)
        #expect(rules.handle(.endingFinished(generation: 1)) == [])
    }

    @Test func aCommandCutsWhateverSounds() {
        var (rules, _) = live()
        #expect(rules.handle(.cutAll) == [.stop(.ended, .takeover)])
        #expect(rules.phase == .idle)
        #expect(rules.handle(.cutAll) == [])
        // A ringing end too.
        _ = rules.handle(.begin(run: 2, cue: .splash))
        _ = rules.handle(.end(run: 2, .resolve))
        #expect(rules.handle(.cutAll) == [.stop(.ended, .takeover)])
    }

    @Test func aRunReleasedWithoutAnEndIsCut() {
        var (rules, _) = live()
        #expect(rules.handle(.released(run: 1)) == [.stop(.ended, .cut)])
        #expect(rules.phase == .idle)
    }

    @Test func anEndingDucksButNeverRestarts() {
        var (rules, _) = live()
        _ = rules.handle(.end(run: 1, .resolve))
        #expect(rules.handle(.active(false)) == [.duck(true)])
        // The background during an ending ends it; coming back starts nothing.
        #expect(rules.handle(.foreground(false)) == [.stop(.inactive, .cut)])
        #expect(rules.handle(.foreground(true)) == [])
        #expect(rules.phase == .idle)
    }

    @Test func aNewRunCutsARingingOne() {
        var (rules, _) = live()
        _ = rules.handle(.end(run: 1, .resolve))
        #expect(rules.handle(.begin(run: 2, cue: .messages))
            == [.stop(.replaced, .cut), .start(generation: 2, cue: .messages, ducked: false)])
        // The old run's late finish and its owner's release do nothing to the new one.
        #expect(rules.handle(.endingFinished(generation: 1)) == [])
        #expect(rules.handle(.released(run: 1)) == [])
        #expect(rules.handle(.end(run: 1, .cut)) == [])
        #expect(rules.phase == .live(run: 2, cue: .messages))
    }

    // MARK: Who else is heard

    @Test func anotherAppBeginningMidRunFadesTheMusicUntilItEnds() {
        var (rules, _) = live()
        #expect(rules.handle(look(otherAudio: true)) == [.stop(.otherAudio, .quick)])
        // Nothing sounds, so nothing is scheduled.
        #expect(rules.handle(.move(run: 1, cue: .inside)) == [])
        #expect(rules.handle(.accent(run: 1, .stamp)) == [])
        // Its end brings the music back from bar 1, on the scene the run is on now.
        #expect(rules.handle(look()) == [.start(generation: 2, cue: .inside, ducked: false)])
        // Again, and this time it ends while Plain is away.
        _ = rules.handle(look(otherAudio: true))
        _ = rules.handle(.foreground(false))
        #expect(rules.handle(look()) == [])
        #expect(rules.handle(.foreground(true)) == [.start(generation: 3, cue: .inside, ducked: false)])
        // Ending a silent run is just over.
        _ = rules.handle(look(otherAudio: true))
        #expect(rules.handle(.end(run: 1, .resolve)) == [])
        #expect(rules.phase == .idle)
    }

    /// The button says Off only for a report that is still there at the due look.
    @Test func onlyTheDueLookConfirmsAReport() {
        var (rules, _) = live()
        for _ in 0..<3 {
            _ = rules.handle(look(otherAudio: true))
            #expect(rules.answer.button == .on && rules.answer.sound == .none)
        }
        _ = rules.handle(look(otherAudio: true, due: true))
        #expect(rules.answer.button == .off)
        // A tap plays over it, and nothing reported later stops it again.
        #expect(rules.handle(.music(.on)) == [.start(generation: 2, cue: .splash, ducked: false)])
        #expect(rules.handle(look(otherAudio: true, due: true)) == [])
        _ = rules.handle(.end(run: 1, .cut))
        #expect(rules.handle(.begin(run: 2, cue: .messages)) == [.start(generation: 3, cue: .messages, ducked: false)])
    }

    /// Siri went away and iOS never said so.
    @Test func anInterruptionWithNoEndIsTriedAgainAtTheDueLook() {
        var (rules, _) = live()
        _ = rules.handle(.interrupted(true))
        #expect(rules.handle(look()) == [])
        #expect(rules.handle(look(otherAudio: true, due: true)) == [])
        #expect(rules.answer.reason == .interrupted)
        #expect(rules.handle(look(due: true)) == [.start(generation: 2, cue: .splash, ducked: false)])
        _ = rules.handle(.interrupted(true))
        _ = rules.handle(.call(true))
        #expect(rules.handle(look(due: true)) == [])
    }

    /// The next intro waits its own look before the button turns Off.
    @Test func aReportIsNotCarriedToTheNextIntro() {
        var (rules, _) = live()
        _ = rules.handle(look(otherAudio: true))
        _ = rules.handle(look(otherAudio: true, due: true))
        #expect(rules.answer.button == .off)
        _ = rules.handle(.end(run: 1, .cut))
        _ = rules.handle(look(otherAudio: true))
        _ = rules.handle(.begin(run: 2, cue: .messages))
        #expect(rules.answer.button == .on && rules.answer.reason == .otherAudio)
    }

    @Test func aPagesSoundIsSilentWhileItIsHeard() {
        var (rules, _) = live()
        _ = rules.handle(.music(.on))
        #expect(rules.handle(look(pageSound: true)) == [.stop(.pageAudio, .cut)])
        #expect(rules.answer.button == .hidden)
        #expect(rules.handle(look(pageSound: true, due: true)) == [])
        #expect(rules.handle(look(due: true)) == [.start(generation: 2, cue: .splash, ducked: false)])
    }

    @Test func aFailedEngineIsTriedAgainAtTheDueLook() {
        var (rules, _) = live()
        #expect(rules.handle(.failed(generation: 1)) == [.stop(.failed, .cut)])
        #expect(rules.answer.reason == .failed)
        #expect(rules.handle(.failed(generation: 1)) == [])
        #expect(rules.handle(look()) == [])
        #expect(rules.handle(look(due: true)) == [.start(generation: 2, cue: .splash, ducked: false)])
        // Its own late failure is not the new one's.
        #expect(rules.handle(.failed(generation: 1)) == [])
        // The next run tries at once.
        _ = rules.handle(.failed(generation: 2))
        #expect(rules.handle(.begin(run: 2, cue: .splash)) == [.start(generation: 3, cue: .splash, ducked: false)])
    }

    /// At once, never on the speaker; a tap brings it back.
    @Test func headphonesPulledIsOff() {
        var (rules, _) = live()
        #expect(rules.handle(.routeLost) == [.stop(.routeLost, .cut)])
        #expect(rules.answer.button == .off && rules.answer.reason == .muted)
        _ = rules.handle(.foreground(false))
        #expect(rules.handle(.foreground(true)) == [])
        #expect(rules.handle(.music(.on)) == [.start(generation: 2, cue: .splash, ducked: false)])
    }

    @Test func nothingHappensWithNoRun() {
        var rules = SoundtrackRules()
        for event: SoundtrackRules.Event in [.foreground(false), .foreground(true), .active(false), .active(true), .interrupted(true), .interrupted(false),
                                             look(otherAudio: true), look(), .routeLost, .failed(generation: 0), .cutAll,
                                             .configurationChanged(generation: 0), .endingFinished(generation: 0), .released(run: 1)] {
            #expect(rules.handle(event) == [])
        }
        #expect(rules.answer.button == .hidden)
        #expect(rules.handle(.begin(run: 1, cue: .splash)) == [.start(generation: 1, cue: .splash, ducked: false)])
    }

    // MARK: The music button

    @Test func offAtTheStartStartsNothingUntilItIsOn() {
        var rules = SoundtrackRules()
        _ = rules.handle(.music(.off))
        #expect(rules.handle(.begin(run: 1, cue: .splash)) == [])
        #expect(rules.answer.button == .off)
        _ = rules.handle(.active(false))
        _ = rules.handle(.foreground(false))
        _ = rules.handle(.foreground(true))
        #expect(rules.handle(.active(true)) == [])
        #expect(rules.handle(.music(.on)) == [.start(generation: 1, cue: .splash, ducked: false)])
    }

    @Test func offMidRunKeepsTheClock() {
        var (rules, _) = live()
        #expect(rules.handle(.music(.off)) == [.mute(true)])
        #expect(rules.running && rules.answer.sound == .faded)
        #expect(rules.handle(.music(.on)) == [.mute(false)])
        #expect(rules.handle(.music(.on)) == [])
        #expect(rules.generation == 1)
        // A new route while off: nothing to rebuild.
        _ = rules.handle(.music(.off))
        #expect(rules.handle(.configurationChanged(generation: 1)) == [.stop(.routeChanged, .cut)])
    }

    @Test func anEndingRingsOnWhateverTheButtonSays() {
        var (rules, _) = live()
        _ = rules.handle(.end(run: 1, .resolve))
        #expect(rules.handle(.music(.off)) == [.mute(true)])
        #expect(rules.phase == .ending(run: 1))
        // A call ends it, and nothing starts it again.
        #expect(rules.handle(.call(true)) == [.stop(.interrupted, .cut)])
        #expect(rules.handle(.call(false)) == [])
        #expect(rules.phase == .idle)
    }

    // MARK: Always recoverable (owner's Duo, 2026-12-05)

    /// A lock mid-step: the session goes inactive, Plain resigns and goes to the background.
    /// The unlock brings the run back, with or without the system's resumption notice.
    @Test func aLockAndUnlockBringsTheRunBack() {
        for resumes in [true, false] {
            var (rules, _) = live()
            _ = rules.handle(.move(run: 1, cue: .inside))
            _ = rules.handle(.active(false))
            _ = rules.handle(.interrupted(true))
            _ = rules.handle(.foreground(false))
            #expect(!rules.running)
            // The notice can come late, after the return to the front.
            _ = rules.handle(.foreground(true))
            if resumes { _ = rules.handle(.interrupted(false)) } else { _ = rules.handle(.interrupted(true)) }
            let back = rules.handle(.active(true))
            #expect(rules.running, "resumes: \(resumes) \(back)")
            #expect(rules.answer.sound == .playing)
            #expect(rules.phase == .live(run: 1, cue: .inside))
        }
    }

    /// No foreground change at all (a lock that only resigned): becoming active ends a stuck
    /// interruption.
    @Test func becomingActiveEndsAnInterruptionWithNoNotice() {
        var (rules, _) = live()
        _ = rules.handle(.active(false))
        #expect(rules.handle(.interrupted(true)) == [.stop(.interrupted, .cut)])
        #expect(rules.handle(.active(true)) == [.start(generation: 2, cue: .splash, ducked: false)])
    }

    /// Back in Plain with the call still going: the music waits for the call's end, whatever Plain
    /// or the interruption's notices say meanwhile.
    @Test func aCallStillGoingKeepsTheMusicSilentInFront() {
        var (rules, _) = live()
        #expect(rules.handle(.interrupted(true)) == [.stop(.interrupted, .cut)])
        #expect(rules.handle(.call(true)) == [])
        _ = rules.handle(.active(false))
        _ = rules.handle(.foreground(false))
        #expect(rules.handle(.foreground(true)) == [])
        #expect(rules.handle(.active(true)) == [])
        #expect(rules.handle(.interrupted(false)) == [])
        #expect(!rules.running)
        #expect(rules.answer.reason == .interrupted)
        #expect(rules.handle(.call(false)) == [.start(generation: 2, cue: .splash, ducked: false)])
        #expect(rules.answer.sound == .playing)
    }

    /// A call that ends with Plain in front all along (declined on its banner): its end is the
    /// interruption's too, also when iOS never says so.
    @Test func aCallsEndEndsItsInterruption() {
        var (rules, _) = live()
        _ = rules.handle(.call(true))
        #expect(!rules.running)
        _ = rules.handle(.interrupted(true))
        #expect(rules.handle(.call(false)) == [.start(generation: 2, cue: .splash, ducked: false)])
    }

    /// A run that begins during a call waits for its end; the call's end in the background starts
    /// nothing there.
    @Test func aRunThatBeginsDuringACallWaitsForItsEnd() {
        var rules = SoundtrackRules()
        #expect(rules.handle(.call(true)) == [])
        #expect(rules.handle(.begin(run: 1, cue: .splash)) == [])
        #expect(rules.answer.reason == .interrupted)
        _ = rules.handle(.foreground(false))
        #expect(rules.handle(.call(false)) == [])
        #expect(rules.handle(.foreground(true)) == [.start(generation: 1, cue: .splash, ducked: false)])
    }
}
