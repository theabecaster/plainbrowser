import BrowserCore
import Foundation

/// How a run of music ends.
public enum SoundtrackEnding: Sendable, Equatable {
    /// A completion (Let's Go, Done): the stems fade and the ending chord lands and rings out.
    case resolve
    /// Any other way out (Skip, Not Now): a fade, no chord.
    case fade
    /// A link arriving, the scene going away: silent at once.
    case cut
}

/// A one-shot that is not a slide change.
public enum SoundtrackAccent: Sendable, Equatable {
    /// The Passport print's stamp. Lands at once, off the grid.
    case stamp
}

/// The music glyph's choice, for the music and the haptic music together: one for onboarding,
/// every update intro and Passport, held for the app's session only and never saved (owner,
/// 2026-12-05: "by default play unless user toggles it, and it shouldn't save its state on
/// restart; this simplifies the music thing").
public enum SoundtrackMusic: String, Sendable, Equatable, CaseIterable {
    /// The default: heard whether the ringer is on or off (a `.playback` session mixed with
    /// others). Still silent under the user's own audio or a page's sound.
    case on
    /// Never heard or felt. The music's clock still runs.
    case off

    /// The glyph's tap.
    public var toggled: SoundtrackMusic { self == .on ? .off : .on }
}

/// Whether sound is coming out, and if not, why.
public enum SoundtrackAudibility: Sendable, Equatable {
    public enum Reason: String, Sendable {
        /// The music glyph is off. The clock still runs.
        case muted
        /// The user's own audio is playing.
        case otherAudio
        /// Plain is not in front (an alert, the app switcher, the background).
        case inactive
        /// A call, Siri, an alarm.
        case interrupted
        /// Headphones were pulled. The clock still runs.
        case routeLost
        /// A page is playing sound: it owns the audio session.
        case pageAudio
        /// The engine or a file failed. The clock still runs.
        case failed
    }
    /// No run.
    case off
    case playing
    case silent(Reason)
}

/// Why a transport stopped.
public enum SoundtrackStopReason: String, Sendable {
    case ended, replaced, otherAudio, inactive, interrupted, routeLost, pageAudio, failed, routeChanged
    /// The music glyph changed what runs (the clock alone, or with sound): a new transport
    /// follows at once.
    case music
}

/// The soundtrack's decisions, with no audio and no clock in it: events in, commands out
/// (docs/research/intro-sound.md §6, "Conditions"). The player owns one and does what it says.
///
/// A *run* is one presentation's music. While it is live, a *transport* (the clock, with or
/// without sound) runs whenever the conditions allow; each transport has its own generation.
struct SoundtrackRules: Sendable {
    /// What runs: nothing, the clock alone (followers such as haptics may still play), or the
    /// clock with sound.
    enum Mode: Sendable, Equatable {
        case none, clock, audio
        var rank: Int {
            switch self {
            case .none: 0
            case .clock: 1
            case .audio: 2
            }
        }
    }

    enum Phase: Sendable, Equatable {
        case idle
        case live(run: Int, cue: SoundtrackCue)
        /// A resolve or a fade is playing out. Owned here, not by the screen that asked.
        case ending(run: Int)
    }

    struct Conditions: Sendable, Equatable {
        var foreground = true
        var active = true
        var interrupted = false
        /// A call is going on (`CallWatch`), whatever the interruption's notices say.
        var call = false
        /// The music glyph's choice.
        var music = SoundtrackMusic.on
        // Each holds until what set it is over.
        var otherAudio = false
        var routeLost = false
        var pageAudio = false
        var failed = false
    }

    enum Event: Sendable, Equatable {
        case begin(run: Int, cue: SoundtrackCue, otherAudio: Bool, pageAudio: Bool)
        case move(run: Int, cue: SoundtrackCue)
        case accent(run: Int, SoundtrackAccent)
        case end(run: Int, SoundtrackEnding)
        /// The run's owner went away without ending it.
        case released(run: Int)
        /// Whatever is sounding goes at once, also a ringing end (a link arrived).
        case cutAll
        /// The fade or the ending's ring is over.
        case endingFinished(generation: Int)
        case foreground(Bool)
        case active(Bool)
        case interrupted(Bool)
        /// A call began (it rings, or is dialled) or the last one ended.
        case call(Bool)
        /// Read again on a return from the background.
        case otherAudio(Bool)
        case routeLost
        /// Another output came (the headphones again).
        case routeBack
        case pageAudioBegan
        /// No page sounds any more.
        case pageAudioEnded
        /// Try the sound again after a failure.
        case retry
        /// The engine or a file failed for this transport.
        case failed(generation: Int)
        /// The engine stopped itself for a new route or rate.
        case configurationChanged(generation: Int)
        /// The music glyph changed.
        case music(SoundtrackMusic)
        /// The run's owner holds it (true: silent over `fade` seconds, the clock running on) or
        /// lets it back in.
        case hold(run: Int, Bool, fade: Double)
    }

    enum Fade: Sendable, Equatable {
        /// 60 ms: silent at once, with no click.
        case cut
        /// The user's audio began (`soundtrackOtherAudioFade`).
        case quick
        /// A link or a page takes over (`soundtrackTakeoverFade`).
        case takeover
    }

    enum Command: Sendable, Equatable {
        case start(generation: Int, audio: Bool, cue: SoundtrackCue, ducked: Bool, music: SoundtrackMusic)
        case scene(SoundtrackCue)
        case accent(SoundtrackAccent)
        case duck(Bool)
        /// The music glyph changed while the sound runs: the sound fades out (off) or back in, the
        /// clock running on.
        case music(SoundtrackMusic)
        /// The mixer to zero (true) or back over `fade` seconds; the clock and the players run on.
        case hold(Bool, fade: Double)
        /// Fade the stems (and for a resolve, land the ending), then report `endingFinished`.
        case finish(SoundtrackEnding)
        case stop(SoundtrackStopReason, Fade)
    }

    private(set) var phase = Phase.idle
    private(set) var conditions = Conditions()
    private(set) var mode = Mode.none
    private(set) var generation = 0
    private(set) var ducked = false
    /// The run's owner holds it: a transport that starts meanwhile starts silent.
    private(set) var held = false
    /// How often the sound failed in this run.
    private var failures = 0

    /// The sound failed and may be tried again.
    var awaitsRetry: Bool {
        guard case .live = phase else { return false }
        return conditions.failed && failures <= FixedChoices.soundtrackFailureRetries
    }

    var audibility: SoundtrackAudibility {
        guard phase != .idle else { return .off }
        let c = conditions
        if c.pageAudio { return .silent(.pageAudio) }
        if c.otherAudio { return .silent(.otherAudio) }
        if c.interrupted || c.call { return .silent(.interrupted) }
        if !c.foreground || !c.active { return .silent(.inactive) }
        if c.failed { return .silent(.failed) }
        if c.routeLost { return .silent(.routeLost) }
        // After the reasons that hold for the run, so the glyph hides when nothing it says can
        // be heard.
        if c.music == .off { return .silent(.muted) }
        return mode == .audio ? .playing : .silent(.inactive)
    }

    private var wanted: Mode {
        let c = conditions
        if !c.foreground || c.interrupted || c.call || c.otherAudio || c.pageAudio { return .none }
        if c.failed || c.routeLost { return .clock }
        // Off: no sound to make. A run that has its sound keeps it, faded to nothing, so the
        // clock runs on unbroken.
        if c.music == .off { return mode == .audio ? .audio : .clock }
        return .audio
    }

    private var stopReason: SoundtrackStopReason {
        let c = conditions
        if c.pageAudio { return .pageAudio }
        if c.otherAudio { return .otherAudio }
        if c.interrupted || c.call { return .interrupted }
        if !c.foreground { return .inactive }
        if c.failed { return .failed }
        if c.routeLost { return .routeLost }
        return .ended
    }

    mutating func handle(_ event: Event) -> [Command] {
        let commands = decide(event)
        // A transport that starts under a hold (back from the background, another app's audio
        // over) starts silent and keeps the clock: the owner lets it back in.
        guard held, let start = commands.lastIndex(where: { if case .start = $0 { true } else { false } }) else { return commands }
        return Array(commands[...start]) + [.hold(true, fade: 0)] + commands[(start + 1)...]
    }

    private mutating func decide(_ event: Event) -> [Command] {
        switch event {
        case let .begin(run, cue, otherAudio, pageAudio):
            var commands: [Command] = []
            if mode != .none { commands.append(.stop(.replaced, .cut)) }
            mode = .none
            held = false
            phase = .live(run: run, cue: cue)
            conditions.otherAudio = otherAudio
            conditions.pageAudio = pageAudio
            conditions.routeLost = false
            conditions.failed = false
            failures = 0
            return commands + reconcile()

        case let .move(run, cue):
            guard case .live(run, let current) = phase, cue != current else { return [] }
            phase = .live(run: run, cue: cue)
            return mode == .none ? [] : [.scene(cue)]

        case let .accent(run, accent):
            guard case .live(run, _) = phase, mode != .none else { return [] }
            return [.accent(accent)]

        case let .end(run, ending):
            switch phase {
            case .live(run, _):
                if mode == .none {
                    phase = .idle
                    return []
                }
                if ending == .cut { return stopAll(.ended, fade: .takeover) }
                phase = .ending(run: run)
                return [.finish(ending)]
            case .ending(run):
                // Only upward: a cut silences a ringing end; a second resolve or fade does nothing.
                return ending == .cut ? stopAll(.ended, fade: .takeover) : []
            default:
                return []
            }

        case let .released(run):
            // After an ending began, the ring-out is not the owner's to cut.
            guard case .live(run, _) = phase else { return [] }
            return stopAll(.ended)

        case .cutAll:
            return phase == .idle ? [] : stopAll(.ended, fade: .takeover)

        case let .endingFinished(finished):
            guard case .ending = phase, finished == generation else { return [] }
            return stopAll(.ended)

        case let .foreground(value):
            conditions.foreground = value
            // Back in front: an interruption that never reported its end is over.
            if value { conditions.interrupted = false }
            return conditionsChanged()
        case let .active(value):
            conditions.active = value
            // Active again (a lock and unlock that kept Plain in memory, Siri gone): an
            // interruption that never reported its end is over too. Nothing a lock does can leave
            // the run with no way back. A call is no such guess: it says itself when it is over.
            if value { conditions.interrupted = false }
            return conditionsChanged()
        case let .interrupted(value):
            conditions.interrupted = value
            return conditionsChanged()
        case let .call(value):
            conditions.call = value
            // The interruption it made is over with it, reported or not.
            if !value { conditions.interrupted = false }
            return conditionsChanged()
        case let .otherAudio(value):
            // Theirs began: silent. Theirs ended (the player asks while it is silent, and on a
            // return to the front): the music comes back with its fade-in. "Not playing" while
            // the music runs changes nothing.
            guard phase != .idle, value || mode == .none else { return [] }
            conditions.otherAudio = value
            return conditionsChanged()
        case .routeLost:
            guard phase != .idle else { return [] }
            conditions.routeLost = true
            return conditionsChanged()
        case .pageAudioBegan:
            guard phase != .idle else { return [] }
            conditions.pageAudio = true
            return conditionsChanged()
        case .pageAudioEnded:
            guard conditions.pageAudio else { return [] }
            conditions.pageAudio = false
            return conditionsChanged()
        case .routeBack:
            guard conditions.routeLost else { return [] }
            conditions.routeLost = false
            return soundIsBack()
        case .retry:
            guard awaitsRetry else { return [] }
            conditions.failed = false
            return soundIsBack()
        case let .failed(failed):
            guard failed == generation, mode == .audio else { return [] }
            conditions.failed = true
            failures += 1
            return conditionsChanged()
        case let .configurationChanged(changed):
            guard changed == generation, mode == .audio, case let .live(_, cue) = phase else {
                // During an ending there is nothing to rebuild for: let it go.
                if changed == generation, mode == .audio, case .ending = phase { return stopAll(.routeChanged) }
                return []
            }
            generation += 1
            ducked = wantsDuck
            // Rebuilt from bar 1: with the music off there is no sound to rebuild.
            let audio = conditions.music != .off
            mode = audio ? .audio : .clock
            return [.stop(.routeChanged, .cut), .start(generation: generation, audio: audio, cue: cue, ducked: ducked, music: conditions.music)]

        case let .music(music):
            guard music != conditions.music else { return [] }
            conditions.music = music
            // Sound that runs follows at once (its level); the rest is a change of mode like any
            // other.
            var commands: [Command] = mode == .audio && phase != .idle ? [.music(music)] : []
            // An ending rings on as it is (louder or quieter, never restarted).
            guard case .live = phase else { return commands }
            commands += reconcile(reason: .music)
            return commands

        case let .hold(run, value, fade):
            guard case .live(run, _) = phase, value != held else { return [] }
            held = value
            return mode == .none ? [] : [.hold(value, fade: fade)]
        }
    }

    private var wantsDuck: Bool { !conditions.active }

    private mutating func stopAll(_ reason: SoundtrackStopReason, fade: Fade = .cut) -> [Command] {
        let commands: [Command] = mode == .none ? [] : [.stop(reason, fade)]
        mode = .none
        phase = .idle
        held = false
        return commands
    }

    /// The clock ran alone and may sound again: a new transport follows at once, which is not the
    /// run's end for whoever follows the music.
    private mutating func soundIsBack() -> [Command] {
        guard case .live = phase else { return conditionsChanged() }
        return reconcile(reason: .routeChanged)
    }

    private mutating func conditionsChanged() -> [Command] {
        switch phase {
        case .idle:
            return []
        case .live:
            return reconcile()
        case .ending:
            // An ending does not restart or change its kind: it rings on, ducks, or goes. It goes
            // only when the conditions want less than it has (never for more: the glyph turned
            // on over a clock-only ending lets it ring out as it is).
            if wanted.rank < mode.rank { return stopAll(stopReason) }
            return duckIfNeeded()
        }
    }

    /// Brings the transport to what the conditions want. Any change of mode is a stop and, when
    /// something should run, a fresh start from bar 1 with a new generation.
    private mutating func reconcile(reason given: SoundtrackStopReason? = nil) -> [Command] {
        guard case let .live(_, cue) = phase else { return [] }
        let wanted = wanted
        guard wanted != mode else { return duckIfNeeded() }
        var commands: [Command] = []
        if mode != .none {
            let reason = given ?? stopReason
            commands.append(.stop(reason, reason == .otherAudio ? .quick : .cut))
        }
        mode = wanted
        if wanted != .none {
            generation += 1
            ducked = wantsDuck
            commands.append(.start(generation: generation, audio: wanted == .audio, cue: cue, ducked: ducked, music: conditions.music))
        }
        return commands
    }

    private mutating func duckIfNeeded() -> [Command] {
        guard mode != .none, wantsDuck != ducked else { return [] }
        ducked = wantsDuck
        return [.duck(ducked)]
    }
}
