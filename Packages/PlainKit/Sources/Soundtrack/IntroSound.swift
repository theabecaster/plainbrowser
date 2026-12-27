import BrowserCore
import Foundation

/// The music button's choice, for the music and the haptic music together: one for onboarding,
/// every update intro and Passport, held for the app's session only and never saved (owner,
/// 2026-12-05).
public enum SoundtrackMusic: String, Sendable, Equatable {
    /// Heard, also over audio another app is reported to play.
    case on
    /// Neither heard nor felt.
    case off
}

/// What an intro sounds, feels and shows right now (docs/research/intro-sound.md, "One answer").
/// `decide` is the only place that says so: the music, the haptic music, the opening's taps and
/// the music button read its answer and keep no state of their own about it.
public struct IntroSound: Sendable, Equatable {
    public enum Sound: Sendable, Equatable {
        /// The music does not run.
        case none
        /// It runs on at no level and comes back where it is (Off, or an alert over Plain). It is
        /// never started for Off.
        case faded
        case playing
    }

    public enum Button: Sendable, Equatable {
        case hidden, on, off
        /// Shows Off for the device's volume at zero: a tap opens the volume slider.
        case volumeOff
    }

    /// Why the haptic music is not felt, and unless it is `volume` or `resting`, why the music is
    /// not heard.
    public enum Reason: String, Sendable {
        /// A page, a chat's video, Listen to Page or dictation has the sound.
        case pageAudio
        /// A call, Siri, an alarm.
        case interrupted
        /// The audio engine or a file failed.
        case failed
        /// iOS reports that another app plays.
        case otherAudio
        /// Low Power Mode or a hot phone.
        case resting
        /// The device's volume is at zero, or not read yet.
        case volume
        /// The button is off, or headphones were pulled.
        case muted
        /// Plain is not in front.
        case inactive
    }

    public var sound = Sound.none
    public var haptics = false
    public var button = Button.hidden
    /// The opening's own taps: played over another app's audio and in a call (owner, 2026-12-24).
    public var openingTaps = true
    /// nil: heard and felt, or no intro is up.
    public var reason: Reason?

    /// Silent for something that can end without a word: it is looked at again
    /// (`FixedChoices.soundtrackLook`).
    var waits: Bool {
        switch reason {
        case .pageAudio, .interrupted, .failed, .otherAudio: true
        default: false
        }
    }

    /// Everything the answer is made from, each as it was last read. None outlives its cause.
    struct Readings: Sendable, Equatable {
        enum OtherAudio: Sendable, Equatable {
            case none
            /// Reported for less than one look: the music waits, the button does not change yet.
            case reported
            case confirmed
        }

        /// An intro is up, or its end rings out.
        var isUp = false
        var foreground = true
        var active = true
        var pageSound = false
        var interrupted = false
        /// A call is going on (`CallWatch`), whatever the interruption's notices say.
        var call = false
        var failed = false
        var otherAudio = OtherAudio.none
        /// The user's choice in this session; nil until the button is tapped.
        var choice: SoundtrackMusic?
        /// Headphones were pulled: Off until the button is tapped, so nothing jumps to the speaker.
        var unplugged = false
        /// The device's volume is at zero; nil before the first reading.
        var volumeSilent: Bool?
        /// Low Power Mode or a hot phone.
        var resting = false

        var isOff: Bool { choice == .off || unplugged }

        /// Any thread.
        mutating func readDevice() {
            let process = ProcessInfo.processInfo, heat = process.thermalState
            resting = FixedChoices.introHapticsOffInLowPower && process.isLowPowerModeEnabled
                || FixedChoices.introHapticsOffAtSeriousThermal && (heat == .serious || heat == .critical)
        }
    }

    static func decide(_ now: Readings) -> IntroSound {
        var answer = IntroSound()
        answer.openingTaps = !now.isOff && !now.resting
        guard now.isUp else { return answer }

        let blocked: Reason? = now.pageSound ? .pageAudio : now.interrupted || now.call ? .interrupted : now.failed ? .failed : nil
        // Only a report: the user's own On wins over it.
        let others = now.otherAudio != .none && now.choice == nil && !now.unplugged
        answer.reason = blocked
            ?? (others ? .otherAudio
                : now.resting ? .resting
                : now.volumeSilent != false ? .volume
                : now.isOff ? .muted
                : now.active && now.foreground ? nil : .inactive)
        answer.haptics = answer.reason == nil

        if blocked == nil, !others, now.foreground {
            answer.sound = now.active && !now.isOff ? .playing : .faded
        }
        if blocked == nil {
            let off = now.isOff || others && now.otherAudio == .confirmed
            answer.button = off ? .off : now.volumeSilent == true ? .volumeOff : .on
        }
        return answer
    }
}
