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

/// Why a transport stopped.
public enum SoundtrackStopReason: String, Sendable {
    case ended, replaced, otherAudio, inactive, interrupted, routeLost, pageAudio, failed, routeChanged
}

/// The soundtrack's decisions, with no audio and no clock in it: events in, commands out
/// (docs/research/intro-sound.md §6). The player owns one and does what it says. Whether there is
/// sound is `IntroSound.decide`'s answer; this keeps its readings and brings the transport to it.
///
/// A *run* is one presentation's music. While it is live, a *transport* (the clock and its sound)
/// runs whenever the answer allows; each transport has its own generation.
struct SoundtrackRules: Sendable {
    enum Phase: Sendable, Equatable {
        case idle
        case live(run: Int, cue: SoundtrackCue)
        /// A resolve or a fade is playing out. Owned here, not by the screen that asked.
        case ending(run: Int)
    }

    enum Event: Sendable, Equatable {
        case begin(run: Int, cue: SoundtrackCue)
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
        /// Who else is heard now. `due`: the look that comes `soundtrackLook` after a silence
        /// began: another app still reported is believed, and a failed engine is tried again.
        case look(otherAudio: Bool, pageSound: Bool, due: Bool)
        case routeLost
        /// The engine or a file failed for this transport.
        case failed(generation: Int)
        /// The engine stopped itself for a new route or rate.
        case configurationChanged(generation: Int)
        /// The music button was tapped.
        case music(SoundtrackMusic)
        case volume(silent: Bool)
        /// Low Power Mode or the phone's heat changed: read again.
        case device
    }

    enum Fade: Sendable, Equatable {
        /// 60 ms: silent at once, with no click.
        case cut
        /// The user's audio began (`soundtrackOtherAudioFade`).
        case quick
        /// A link takes over (`soundtrackTakeoverFade`).
        case takeover
    }

    enum Command: Sendable, Equatable {
        case start(generation: Int, cue: SoundtrackCue, ducked: Bool)
        case scene(SoundtrackCue)
        case accent(SoundtrackAccent)
        case duck(Bool)
        /// The sound fades out (Off) or back in, the clock running on.
        case mute(Bool)
        /// Fade the stems (and for a resolve, land the ending), then report `endingFinished`.
        case finish(SoundtrackEnding)
        case stop(SoundtrackStopReason, Fade)
    }

    private(set) var phase = Phase.idle {
        didSet { readings.isUp = phase != .idle }
    }
    private(set) var readings = IntroSound.Readings()
    /// A transport runs.
    private(set) var running = false
    private(set) var generation = 0
    private var ducked = false
    private var muted = false

    var answer: IntroSound { IntroSound.decide(readings) }

    mutating func handle(_ event: Event) -> [Command] {
        switch event {
        case let .begin(run, cue):
            let commands: [Command] = running ? [.stop(.replaced, .cut)] : []
            running = false
            readings.failed = false
            phase = .live(run: run, cue: cue)
            return commands + reconcile()

        case let .move(run, cue):
            guard case .live(run, let current) = phase, cue != current else { return [] }
            phase = .live(run: run, cue: cue)
            return running ? [.scene(cue)] : []

        case let .accent(run, accent):
            guard case .live(run, _) = phase, running else { return [] }
            return [.accent(accent)]

        case let .end(run, ending):
            switch phase {
            case .live(run, _):
                guard running, ending != .cut else { return stopAll(.ended, fade: .takeover) }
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
            return stopAll(.ended, fade: .takeover)

        case let .endingFinished(finished):
            guard case .ending = phase, finished == generation else { return [] }
            return stopAll(.ended)

        case let .foreground(value):
            readings.foreground = value
            // Back in front: an interruption that never reported its end is over.
            if value { readings.interrupted = false }
        case let .active(value):
            readings.active = value
            // Active again (a lock and unlock that kept Plain in memory, Siri gone): the same.
            // A call is no such guess: it says itself when it is over.
            if value { readings.interrupted = false }
        case let .interrupted(value):
            readings.interrupted = value
        case let .call(value):
            readings.call = value
            // The interruption it made is over with it, reported or not.
            if !value { readings.interrupted = false }
        case let .look(otherAudio, pageSound, due):
            readings.pageSound = pageSound
            if !otherAudio {
                readings.otherAudio = .none
            } else if readings.otherAudio == .none || phase == .idle {
                readings.otherAudio = .reported
            } else if due {
                readings.otherAudio = .confirmed
            }
            if due {
                readings.failed = false
                // Its end is not always reported: in front, with no call and nothing else heard,
                // the start is tried again. The session refuses it while it is still taken.
                if readings.active, readings.foreground, !readings.call, !otherAudio { readings.interrupted = false }
            }
        case .routeLost:
            guard phase != .idle else { return [] }
            readings.unplugged = true
            // At once: the sound must not jump to the speaker.
            if case .ending = phase { return stopAll(.routeLost) }
            return stop(.routeLost)
        case let .failed(failed):
            guard running, failed == generation else { return [] }
            readings.failed = true
        case let .configurationChanged(changed):
            guard running, changed == generation else { return [] }
            // During an ending there is nothing to rebuild for: let it go.
            if case .ending = phase { return stopAll(.routeChanged) }
            return stop(.routeChanged) + reconcile()
        case let .music(choice):
            readings.choice = choice
            readings.unplugged = false
        case let .volume(silent):
            readings.volumeSilent = silent
        case .device:
            readings.readDevice()
        }
        return reconcile()
    }

    private mutating func stop(_ reason: SoundtrackStopReason, _ fade: Fade = .cut) -> [Command] {
        guard running else { return [] }
        running = false
        return [.stop(reason, fade)]
    }

    private mutating func stopAll(_ reason: SoundtrackStopReason, fade: Fade = .cut) -> [Command] {
        phase = .idle
        return stop(reason, fade)
    }

    /// Brings the transport to the answer: stopped, started from bar 1 with a new generation, or
    /// running on at another level. An ending is never started again.
    private mutating func reconcile() -> [Command] {
        guard phase != .idle else { return [] }
        let answer = answer
        if answer.sound == .none {
            let reason = answer.waits ? answer.reason.flatMap { SoundtrackStopReason(rawValue: $0.rawValue) } : nil
            if case .ending = phase { phase = .idle }
            return stop(reason ?? .inactive, reason == .otherAudio ? .quick : .cut)
        }
        guard running else {
            guard case let .live(_, cue) = phase, !readings.isOff else { return [] }
            running = true
            generation += 1
            ducked = !readings.active
            muted = false
            return [.start(generation: generation, cue: cue, ducked: ducked)]
        }
        var commands: [Command] = []
        if ducked == readings.active {
            ducked.toggle()
            commands.append(.duck(ducked))
        }
        if muted != readings.isOff {
            muted.toggle()
            commands.append(.mute(muted))
        }
        return commands
    }
}
