import BrowserCore
@testable import Soundtrack
import Testing

/// The soundtrack's decisions: when the transport runs, with or without sound, and how a run ends.
@Suite struct SoundtrackRulesTests {
    private typealias Command = SoundtrackRules.Command

    private func live(_ cue: SoundtrackCue = .splash, otherAudio: Bool = false, pageAudio: Bool = false) -> (SoundtrackRules, [Command]) {
        var rules = SoundtrackRules()
        let commands = rules.handle(.begin(run: 1, cue: cue, otherAudio: otherAudio, pageAudio: pageAudio))
        return (rules, commands)
    }

    @Test func beginStartsWithSound() {
        let (rules, commands) = live()
        #expect(commands == [.start(generation: 1, audio: true, cue: .splash, ducked: false, music: .on)])
        #expect(rules.audibility == .playing)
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

    @Test func theUsersOwnAudioKeepsTheRunSilent() {
        var (rules, commands) = live(otherAudio: true)
        #expect(commands == [])
        #expect(rules.audibility == .silent(.otherAudio))
        // Nothing sounds, so nothing is scheduled.
        #expect(rules.handle(.move(run: 1, cue: .promise)) == [])
        #expect(rules.handle(.accent(run: 1, .stamp)) == [])
        // Ending a silent run is just over.
        #expect(rules.handle(.end(run: 1, .resolve)) == [])
        #expect(rules.phase == .idle)
    }

    @Test func otherAudioBeginningMidRunFadesOutUntilItEnds() {
        var (rules, _) = live()
        #expect(rules.handle(.otherAudio(true)) == [.stop(.otherAudio, .quick)])
        #expect(rules.handle(.active(true)) == [])
        // Its end brings the music back, from bar 1 with the fade-in (the player asks while the
        // run is silent, and at the hint's end).
        #expect(rules.handle(.otherAudio(false)) == [.start(generation: 2, audio: true, cue: .splash, ducked: false, music: .on)])
        #expect(rules.audibility == .playing)
        // Again, and this time it ends while Plain is away: a return looks again, on the scene
        // the run is on now.
        _ = rules.handle(.otherAudio(true))
        _ = rules.handle(.move(run: 1, cue: .inside))
        _ = rules.handle(.foreground(false))
        #expect(rules.handle(.otherAudio(false)) == [])
        #expect(rules.handle(.foreground(true)) == [.start(generation: 3, audio: true, cue: .inside, ducked: false, music: .on)])
    }

    @Test func otherAudioEndingNeverRestartsARunningTransportsDecision() {
        var (rules, _) = live()
        // "Not playing" while the music runs changes nothing.
        #expect(rules.handle(.otherAudio(false)) == [])
        #expect(rules.audibility == .playing)
    }

    @Test func aFailureGoesOnWithTheClock() {
        var (rules, _) = live()
        #expect(rules.handle(.failed(generation: 1)) == [.stop(.failed, .cut), .start(generation: 2, audio: false, cue: .splash, ducked: false, music: .on)])
        #expect(rules.audibility == .silent(.failed))
        // The clock's own generation cannot fail again; a stale one is ignored.
        #expect(rules.handle(.failed(generation: 1)) == [])
        #expect(rules.handle(.failed(generation: 2)) == [])
        // The next run tries sound again.
        _ = rules.handle(.end(run: 1, .cut))
        #expect(rules.handle(.begin(run: 2, cue: .splash, otherAudio: false, pageAudio: false))
            == [.start(generation: 3, audio: true, cue: .splash, ducked: false, music: .on)])
    }

    @Test func headphonesPulledIsSilentAlsoAfterAReturn() {
        var (rules, _) = live()
        #expect(rules.handle(.routeLost) == [.stop(.routeLost, .cut), .start(generation: 2, audio: false, cue: .splash, ducked: false, music: .on)])
        #expect(rules.audibility == .silent(.routeLost))
        _ = rules.handle(.foreground(false))
        #expect(rules.handle(.foreground(true)) == [.start(generation: 3, audio: false, cue: .splash, ducked: false, music: .on)])
    }

    @Test func notActiveDucksAndKeepsItsPlace() {
        var (rules, _) = live()
        #expect(rules.handle(.active(false)) == [.duck(true)])
        #expect(rules.audibility == .silent(.inactive))
        #expect(rules.handle(.active(false)) == [])
        #expect(rules.handle(.active(true)) == [.duck(false)])
        #expect(rules.audibility == .playing)
        #expect(rules.generation == 1)
    }

    @Test func beginWhileNotActiveStartsDucked() {
        var rules = SoundtrackRules()
        _ = rules.handle(.active(false))
        #expect(rules.handle(.begin(run: 1, cue: .splash, otherAudio: false, pageAudio: false))
            == [.start(generation: 1, audio: true, cue: .splash, ducked: true, music: .on)])
        #expect(rules.handle(.active(true)) == [.duck(false)])
    }

    @Test func theBackgroundStopsAndAReturnStartsFromBarOne() {
        var (rules, _) = live()
        _ = rules.handle(.active(false))
        #expect(rules.handle(.foreground(false)) == [.stop(.inactive, .cut)])
        #expect(rules.handle(.foreground(true)) == [.start(generation: 2, audio: true, cue: .splash, ducked: true, music: .on)])
        #expect(rules.handle(.active(true)) == [.duck(false)])
    }

    @Test func anInterruptionStopsAndResumesOnlyWhenEverythingAllows() {
        var (rules, _) = live()
        #expect(rules.handle(.interrupted(true)) == [.stop(.interrupted, .cut)])
        #expect(rules.audibility == .silent(.interrupted))
        // The glyph turned the music off meanwhile: the resumption starts the clock alone.
        _ = rules.handle(.music(.off))
        #expect(rules.handle(.interrupted(false)) == [.start(generation: 2, audio: false, cue: .splash, ducked: false, music: .off)])
    }

    @Test func anInterruptionWithNoResumptionEndsOnTheReturnToTheFront() {
        var (rules, _) = live()
        _ = rules.handle(.interrupted(true))
        _ = rules.handle(.foreground(false))
        #expect(rules.handle(.foreground(true)) == [.start(generation: 2, audio: true, cue: .splash, ducked: false, music: .on)])
    }

    @Test func aPagesAudioHoldsTheRunUntilNoPageSounds() {
        var (rules, _) = live()
        #expect(rules.handle(.pageAudioBegan) == [.stop(.pageAudio, .cut)])
        #expect(rules.audibility == .silent(.pageAudio))
        // Nothing but its end lets the music back.
        _ = rules.handle(.foreground(false))
        #expect(rules.handle(.foreground(true)) == [])
        #expect(rules.handle(.otherAudio(false)) == [])
        #expect(rules.handle(.pageAudioEnded) == [.start(generation: 2, audio: true, cue: .splash, ducked: false, music: .on)])
        #expect(rules.audibility == .playing)
        #expect(rules.handle(.pageAudioEnded) == [])
        // Over with the user's own audio playing meanwhile: still silent.
        _ = rules.handle(.pageAudioBegan)
        _ = rules.handle(.otherAudio(true))
        #expect(rules.handle(.pageAudioEnded) == [])
        #expect(rules.audibility == .silent(.otherAudio))
        // A run that begins over a playing page starts when the page is done.
        var (silent, commands) = live(pageAudio: true)
        #expect(commands == [])
        #expect(silent.audibility == .silent(.pageAudio))
        #expect(silent.handle(.pageAudioEnded) == [.start(generation: 1, audio: true, cue: .splash, ducked: false, music: .on)])
    }

    @Test func aFailureIsTriedAgainAFewTimes() {
        var (rules, _) = live()
        // Each stop is no end of the run, so the haptic music comes back with the sound.
        for round in 1 ... FixedChoices.soundtrackFailureRetries {
            _ = rules.handle(.failed(generation: rules.generation))
            #expect(rules.awaitsRetry, "round \(round)")
            #expect(rules.handle(.retry) == [
                .stop(.routeChanged, .cut), .start(generation: 2 * round + 1, audio: true, cue: .splash, ducked: false, music: .on),
            ])
            #expect(rules.audibility == .playing)
        }
        // Files that fail every time stay silent.
        _ = rules.handle(.failed(generation: rules.generation))
        #expect(!rules.awaitsRetry)
        #expect(rules.handle(.retry) == [])
        #expect(rules.audibility == .silent(.failed))
        // A new run counts from nothing.
        _ = rules.handle(.begin(run: 2, cue: .splash, otherAudio: false, pageAudio: false))
        _ = rules.handle(.failed(generation: rules.generation))
        #expect(rules.awaitsRetry)
    }

    @Test func headphonesBackBringTheMusicBack() {
        var (rules, _) = live()
        #expect(rules.handle(.routeBack) == [])
        _ = rules.handle(.routeLost)
        #expect(rules.handle(.routeBack) == [.stop(.routeChanged, .cut), .start(generation: 3, audio: true, cue: .splash, ducked: false, music: .on)])
        #expect(rules.audibility == .playing)
    }

    @Test func aNewRouteRebuildsFromBarOne() {
        var (rules, _) = live()
        _ = rules.handle(.move(run: 1, cue: .icon))
        #expect(rules.handle(.configurationChanged(generation: 1)) == [.stop(.routeChanged, .cut), .start(generation: 2, audio: true, cue: .icon, ducked: false, music: .on)])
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
        #expect(rules.audibility == .off)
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
        _ = rules.handle(.begin(run: 2, cue: .splash, otherAudio: false, pageAudio: false))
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
        #expect(rules.handle(.begin(run: 2, cue: .messages, otherAudio: false, pageAudio: false))
            == [.stop(.replaced, .cut), .start(generation: 2, audio: true, cue: .messages, ducked: false, music: .on)])
        // The old run's late finish and its owner's release do nothing to the new one.
        #expect(rules.handle(.endingFinished(generation: 1)) == [])
        #expect(rules.handle(.released(run: 1)) == [])
        #expect(rules.handle(.end(run: 1, .cut)) == [])
        #expect(rules.phase == .live(run: 2, cue: .messages))
    }

    @Test func conditionsCombine() {
        var (rules, _) = live()
        _ = rules.handle(.interrupted(true))
        // In the background nothing runs, whatever else holds.
        _ = rules.handle(.foreground(false))
        #expect(rules.mode == .none)
        _ = rules.handle(.routeLost)
        #expect(rules.mode == .none)
        // Back (the interruption is over with it): the route is still lost, so the clock alone.
        #expect(rules.handle(.foreground(true)) == [.start(generation: 2, audio: false, cue: .splash, ducked: false, music: .on)])
        // The user's audio wins over everything that only silences.
        #expect(rules.handle(.otherAudio(true)) == [.stop(.otherAudio, .quick)])
        #expect(rules.audibility == .silent(.otherAudio))
    }

    @Test func nothingHappensWithNoRun() {
        var rules = SoundtrackRules()
        for event: SoundtrackRules.Event in [.foreground(false), .foreground(true), .active(false), .interrupted(true),
                                             .otherAudio(true), .routeLost, .pageAudioBegan, .failed(generation: 0),
                                             .configurationChanged(generation: 0), .endingFinished(generation: 0), .released(run: 1)] {
            #expect(rules.handle(event) == [])
        }
        #expect(rules.audibility == .off)
        // Sticky conditions from before a run do not leak into it; the standing ones do.
        _ = rules.handle(.interrupted(false))
        _ = rules.handle(.active(true))
        #expect(rules.handle(.begin(run: 1, cue: .splash, otherAudio: false, pageAudio: false))
            == [.start(generation: 1, audio: true, cue: .splash, ducked: false, music: .on)])
    }

    // MARK: The music glyph

    @Test func theGlyphToggles() {
        #expect(SoundtrackMusic.allCases == [.on, .off])
        #expect(SoundtrackMusic.on.toggled == .off)
        #expect(SoundtrackMusic.off.toggled == .on)
        #expect(SoundtrackRules().conditions.music == .on)
    }

    @Test func offAtTheStartRunsTheClockAlone() {
        var rules = SoundtrackRules()
        #expect(rules.handle(.music(.off)) == [])
        #expect(rules.handle(.begin(run: 1, cue: .splash, otherAudio: false, pageAudio: false))
            == [.start(generation: 1, audio: false, cue: .splash, ducked: false, music: .off)])
        #expect(rules.audibility == .silent(.muted))
        // Turned on: the sound starts from bar 1 with a new transport. Not an end: the haptic
        // music follows the new clock.
        #expect(rules.handle(.music(.on)) == [.stop(.music, .cut), .start(generation: 2, audio: true, cue: .splash, ducked: false, music: .on)])
        #expect(rules.audibility == .playing)
    }

    @Test func mutingMidRunKeepsTheClock() {
        var (rules, _) = live()
        // Off: the sound fades out, the transport runs on.
        #expect(rules.handle(.music(.off)) == [.music(.off)])
        #expect(rules.mode == .audio && rules.generation == 1)
        #expect(rules.audibility == .silent(.muted))
        // Back on: fades in on the same clock.
        #expect(rules.handle(.music(.on)) == [.music(.on)])
        #expect(rules.generation == 1)
        #expect(rules.audibility == .playing)
        #expect(rules.handle(.music(.on)) == [])
        // A new route while off rebuilds the clock with no sound.
        _ = rules.handle(.music(.off))
        #expect(rules.handle(.configurationChanged(generation: 1)) == [.stop(.routeChanged, .cut), .start(generation: 2, audio: false, cue: .splash, ducked: false, music: .off)])
    }

    @Test func theUsersAudioStillWinsOverOn() {
        var rules = SoundtrackRules()
        _ = rules.handle(.music(.on))
        #expect(rules.handle(.begin(run: 1, cue: .splash, otherAudio: true, pageAudio: false)) == [])
        #expect(rules.audibility == .silent(.otherAudio))
    }

    @Test func anEndingRingsOnWhateverTheGlyphSays() {
        var (rules, _) = live()
        _ = rules.handle(.end(run: 1, .resolve))
        #expect(rules.handle(.music(.off)) == [.music(.off)])
        #expect(rules.phase == .ending(run: 1))
        // A clock-only ending with the glyph turned on rings out as it is, also past the next
        // change of conditions.
        var clock = SoundtrackRules()
        _ = clock.handle(.music(.off))
        _ = clock.handle(.begin(run: 1, cue: .splash, otherAudio: false, pageAudio: false))
        _ = clock.handle(.end(run: 1, .resolve))
        #expect(clock.handle(.music(.on)) == [])
        _ = clock.handle(.active(false))
        #expect(!clock.handle(.active(true)).contains { if case .stop = $0 { true } else { false } })
        #expect(clock.phase == .ending(run: 1))
    }

    @Test func soundGoneForTheRunIsNotMaskedByOff() {
        var (rules, _) = live()
        _ = rules.handle(.music(.off))
        _ = rules.handle(.routeLost)
        #expect(rules.audibility == .silent(.routeLost))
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
            #expect(rules.mode == .none)
            // The notice can come late, after the return to the front.
            _ = rules.handle(.foreground(true))
            if resumes { _ = rules.handle(.interrupted(false)) } else { _ = rules.handle(.interrupted(true)) }
            let back = rules.handle(.active(true))
            #expect(rules.mode == .audio, "resumes: \(resumes) \(back)")
            #expect(rules.audibility == .playing)
            #expect(rules.phase == .live(run: 1, cue: .inside))
        }
    }

    /// No foreground change at all (a lock that only resigned): becoming active ends a stuck
    /// interruption.
    @Test func becomingActiveEndsAnInterruptionWithNoNotice() {
        var (rules, _) = live()
        _ = rules.handle(.active(false))
        #expect(rules.handle(.interrupted(true)) == [.stop(.interrupted, .cut)])
        #expect(rules.handle(.active(true)) == [.start(generation: 2, audio: true, cue: .splash, ducked: false, music: .on)])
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
        #expect(rules.mode == .none)
        #expect(rules.audibility == .silent(.interrupted))
        #expect(rules.handle(.call(false)) == [.start(generation: 2, audio: true, cue: .splash, ducked: false, music: .on)])
        #expect(rules.audibility == .playing)
    }

    /// A call that ends with Plain in front all along (declined on its banner): its end is the
    /// interruption's too, also when iOS never says so.
    @Test func aCallsEndEndsItsInterruption() {
        var (rules, _) = live()
        _ = rules.handle(.call(true))
        #expect(rules.mode == .none)
        _ = rules.handle(.interrupted(true))
        #expect(rules.handle(.call(false)) == [.start(generation: 2, audio: true, cue: .splash, ducked: false, music: .on)])
    }

    /// The user's own audio began during the call (the player asks before it passes the end on).
    @Test func aCallsEndNeverStartsOverTheUsersAudio() {
        var (rules, _) = live()
        _ = rules.handle(.call(true))
        #expect(rules.handle(.otherAudio(true)) == [])
        #expect(rules.handle(.call(false)) == [])
        #expect(rules.audibility == .silent(.otherAudio))
        #expect(rules.handle(.otherAudio(false)) == [.start(generation: 2, audio: true, cue: .splash, ducked: false, music: .on)])
    }

    /// A run that begins during a call waits for its end; the call's end in the background starts
    /// nothing there.
    @Test func aRunThatBeginsDuringACallWaitsForItsEnd() {
        var rules = SoundtrackRules()
        #expect(rules.handle(.call(true)) == [])
        #expect(rules.handle(.begin(run: 1, cue: .splash, otherAudio: false, pageAudio: false)) == [])
        #expect(rules.audibility == .silent(.interrupted))
        _ = rules.handle(.foreground(false))
        #expect(rules.handle(.call(false)) == [])
        #expect(rules.handle(.foreground(true)) == [.start(generation: 1, audio: true, cue: .splash, ducked: false, music: .on)])
    }

    /// A run that begins with the music Off keeps the clock (so the haptic music), and its
    /// audibility lets the music glyph show.
    @Test func offAtTheStartIsALiveClockRun() {
        var rules = SoundtrackRules()
        _ = rules.handle(.music(.off))
        _ = rules.handle(.begin(run: 1, cue: .splash, otherAudio: false, pageAudio: false))
        #expect(rules.mode == .clock && rules.phase == .live(run: 1, cue: .splash))
        #expect(rules.audibility == .silent(.muted))
        // Through a lock and back.
        _ = rules.handle(.active(false))
        _ = rules.handle(.foreground(false))
        _ = rules.handle(.foreground(true))
        _ = rules.handle(.active(true))
        #expect(rules.mode == .clock && rules.audibility == .silent(.muted))
    }

    @Test func aHintSoonAfterPlainsOwnChangeIsOnlyAReasonToLookAgain() {
        #expect(OtherAudioHint.decide(begin: true, sinceOwnChange: nil, quiet: 1) == .began)
        #expect(OtherAudioHint.decide(begin: true, sinceOwnChange: 5, quiet: 1) == .began)
        #expect(OtherAudioHint.decide(begin: true, sinceOwnChange: 0.25, quiet: 1) == .recheck(after: 0.75))
        #expect(OtherAudioHint.decide(begin: false, sinceOwnChange: 0.1, quiet: 1) == .ended)
    }
}
