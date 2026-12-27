import BrowserCore
import Foundation
import os
@testable import Soundtrack
import Testing

/// The intro's one answer, every row of its table (docs/research/intro-sound.md, "One answer").
@Suite(.timeLimit(.minutes(1))) struct IntroSoundTests {
    private typealias Readings = IntroSound.Readings

    /// An intro is up with nothing in its way, then `change`.
    private func decide(_ change: (inout Readings) -> Void = { _ in }) -> IntroSound {
        var now = Readings()
        now.isUp = true
        now.volumeSilent = false
        change(&now)
        return IntroSound.decide(now)
    }

    private func answer(_ sound: IntroSound.Sound, felt: Bool = false, _ button: IntroSound.Button, taps: Bool = true, _ reason: IntroSound.Reason?) -> IntroSound {
        IntroSound(sound: sound, haptics: felt, button: button, openingTaps: taps, reason: reason)
    }

    @Test func noIntroIsNothingButTheOpeningsTaps() {
        #expect(decide { $0.isUp = false } == answer(.none, .hidden, nil))
        #expect(decide { $0.isUp = false; $0.choice = .off } == answer(.none, .hidden, taps: false, nil))
    }

    @Test func onIsHeardAndFelt() {
        #expect(decide() == answer(.playing, felt: true, .on, nil))
        #expect(decide { $0.choice = .on } == answer(.playing, felt: true, .on, nil))
    }

    /// Headphones pulled count as Off.
    @Test func offIsNeither() {
        for off: (inout Readings) -> Void in [{ $0.choice = .off }, { $0.unplugged = true }, { $0.choice = .on; $0.unplugged = true }] {
            #expect(decide(off) == answer(.faded, .off, taps: false, .muted))
        }
    }

    /// The button waits one look before it says Off; the sound does not.
    @Test func anotherAppReportedIsSilentWithTheButtonOff() {
        #expect(decide { $0.otherAudio = .reported } == answer(.none, .on, .otherAudio))
        #expect(decide { $0.otherAudio = .confirmed } == answer(.none, .off, .otherAudio))
        #expect(decide { $0.otherAudio = .confirmed }.waits)
    }

    @Test func theUsersOnWinsOverAReport() {
        #expect(decide { $0.otherAudio = .confirmed; $0.choice = .on } == answer(.playing, felt: true, .on, nil))
        #expect(decide { $0.otherAudio = .confirmed; $0.choice = .off } == answer(.faded, .off, taps: false, .muted))
    }

    /// A call, Siri, a page's sound, a failed engine: silent, still and no button, also over the
    /// user's own On. The opening's taps play.
    @Test func blockedHidesTheButtonAndNoChoiceWins() {
        let blocks: [((inout Readings) -> Void, IntroSound.Reason)] = [
            ({ $0.pageSound = true }, .pageAudio), ({ $0.interrupted = true }, .interrupted), ({ $0.call = true }, .interrupted), ({ $0.failed = true }, .failed),
        ]
        for (block, reason) in blocks {
            for choice in [nil, SoundtrackMusic.on] {
                let now = decide { block(&$0); $0.choice = choice; $0.otherAudio = .confirmed }
                #expect(now == answer(.none, .hidden, reason))
                #expect(now.waits)
            }
            #expect(decide { block(&$0); $0.choice = .off }.button == .hidden)
        }
    }

    @Test func awayKeepsTheButton() {
        #expect(decide { $0.active = false } == answer(.faded, .on, .inactive))
        #expect(decide { $0.active = false; $0.foreground = false } == answer(.none, .on, .inactive))
        #expect(decide { $0.active = false; $0.choice = .off } == answer(.faded, .off, taps: false, .muted))
    }

    @Test func volumeAtZeroIsNotFeltAndShowsOff() {
        #expect(decide { $0.volumeSilent = true } == answer(.playing, .volumeOff, .volume))
        // Not read yet: nothing felt, and the button does not flash Off.
        #expect(decide { $0.volumeSilent = nil } == answer(.playing, .on, .volume))
    }

    @Test func lowPowerModeOrHeatStopsOnlyTheHaptics() {
        #expect(decide { $0.resting = true } == answer(.playing, .on, taps: false, .resting))
    }

    // MARK: From the readings to the button: every intro, over what was measured on a phone

    /// Each intro's first cue: the first run, an update intro, Passport.
    private static let intros: [SoundtrackCue] = [.splash, .update(slide: 0, of: 3), .messages]

    @MainActor @Test(arguments: intros) func anIntroStartsWithSound(_ cue: SoundtrackCue) async {
        let intro = Intro(cue)
        await intro.until { $0.isRunning && $0.button == .on }
    }

    /// Another app keeps a silent stream open for good: iOS reports it as playing. The button is
    /// there, Off, and one tap plays; a second intro does not ask again.
    @MainActor @Test(arguments: intros) func aSilentStreamLeavesTheButtonAndATapPlays(_ cue: SoundtrackCue) async {
        let intro = Intro(cue, otherAudio: true)
        await intro.until { $0.button == .off }
        #expect(!intro.sound.isRunning && intro.sound.reason == .otherAudio)
        intro.soundtrack.toggleMusic()
        #expect(intro.sound.button == .on && intro.sound.isRunning)
        intro.run.end(.cut)
        await intro.until { $0.button == .hidden }
        intro.seen = []
        intro.run = intro.soundtrack.begin(.messages)
        await intro.until { $0.button == .on && $0.isRunning }
        #expect(!intro.seen.contains { $0.reason == .otherAudio })
    }

    /// The report ends by itself: the music comes in, and a short one never shows on the button.
    @MainActor @Test(arguments: intros) func aReportThatEndsBringsTheMusicIn(_ cue: SoundtrackCue) async {
        let intro = Intro(cue, otherAudio: true)
        await intro.until { $0.reason == .otherAudio }
        intro.heard.withLock { $0.otherAudio = false }
        await intro.until { $0.isRunning }
        #expect(!intro.seen.contains { $0.button == .off }, "\(intro.seen)")
    }

    /// A chat's video or a page takes the session and gives it back, twice.
    @MainActor @Test(arguments: intros) func aSessionTakenComesBack(_ cue: SoundtrackCue) async {
        let intro = Intro(cue)
        for _ in 0..<2 {
            await intro.until { $0.isRunning }
            intro.heard.withLock { $0.pageSound = true }
            NotificationCenter.default.post(name: PageAudio.began, object: nil)
            await intro.until { $0.reason == .pageAudio && $0.button == .hidden }
            intro.heard.withLock { $0.pageSound = false }
        }
        await intro.until { $0.isRunning && $0.button == .on }
    }

    @Test func pageAudioIsHeardWhileAnyoneIs() {
        let tab = UUID(), video = UUID()
        PageAudio.setHeard(true, by: tab)
        PageAudio.setHeard(true, by: video)
        PageAudio.setHeard(false, by: tab)
        #expect(PageAudio.isHeard)
        PageAudio.setHeard(false, by: video)
        #expect(!PageAudio.isHeard)
    }
}

private extension IntroSound {
    /// The music runs (at no level where the tests' process is not the active app).
    var isRunning: Bool { sound != .none }
}

/// A soundtrack with no engine, a run on it, and who else is heard, as a test says.
@MainActor private final class Intro {
    let soundtrack: Soundtrack
    var run: SoundtrackRun
    let heard: OSAllocatedUnfairLock<(otherAudio: Bool, pageSound: Bool)>
    var seen: [IntroSound] = []
    private var changed: CheckedContinuation<Void, Never>?

    var sound: IntroSound { soundtrack.sound }

    init(_ cue: SoundtrackCue, otherAudio: Bool = false) {
        let heard = OSAllocatedUnfairLock(initialState: (otherAudio: otherAudio, pageSound: false))
        self.heard = heard
        soundtrack = Soundtrack(mode: .silent, volume: SystemVolume(fake: 0.5), defaults: UserDefaults(suiteName: "intro-sound-\(UUID().uuidString)")!)
        soundtrack.standIn = { heard.withLock { $0 } }
        run = soundtrack.begin(cue)
        soundtrack.onSoundChange = { [weak self] sound in
            self?.seen.append(sound)
            self?.changed?.resume()
            self?.changed = nil
        }
    }

    /// Waits for the change that brings it (the suite's time limit is the timeout).
    func until(_ done: (IntroSound) -> Bool) async {
        while !done(sound) { await withCheckedContinuation { changed = $0 } }
    }
}
