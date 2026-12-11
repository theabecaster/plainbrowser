import Foundation

/// Listen to Page's state machine (docs/decisions.md, "Listen to Page"). Every input (the user's
/// taps, the lock screen's and AirPods' commands, the voice's progress, the audio session's
/// interruptions) is an `Event`; the answer is the `Command`s the player runs. Pure, so every
/// path is tested on macOS with fakes.
public struct ListenRules: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        /// Nothing to read: no voice, no audio session, nothing on the lock screen.
        case idle
        /// The page's text is being read (off the main thread) before the first word.
        case preparing
        case playing
        case paused(PauseReason)
    }

    public enum PauseReason: Sendable, Equatable {
        /// The user paused (in Plain, on the lock screen, on AirPods), or something that never
        /// resumes by itself: headphones pulled, a page that began to play sound.
        case user
        /// The system took the audio (a call, Siri, an alarm). Playing again follows its
        /// recommendation; until it gives one, the user can play.
        case interruption
    }

    public enum Event: Sendable, Equatable {
        /// The user started Listen on a page whose text is still being read.
        case request
        /// The text is ready: read it from sentence `at`.
        case prepared(ListenScript, at: Int)
        /// The page had no text to read, or reading it failed.
        case prepareFailed
        /// The voice began sentence `index` (it only reports ones it was given).
        case began(Int)
        /// The voice spoke the last sentence.
        case reachedEnd
        case play, pause, toggle
        case skipForward, skipBack
        case setSpeed(Double)
        /// The system took the session (a call, Siri, an alarm).
        case interruptionBegan
        /// The system gave it back, saying whether playing again is right.
        case interruptionEnded(shouldResume: Bool)
        /// The audio's way out went (headphones pulled): never on to the speaker by surprise.
        case routeLost
        /// A page began to play sound: it gets the audio, as another app would.
        case pageAudioBegan
        /// The audio session could not be had, or the voice failed.
        case failed
        /// The user stopped, or the page went (its tab closed, it navigated away).
        case stop
    }

    public enum Command: Sendable, Equatable {
        /// Take the audio session (spoken audio, playback): before the first word.
        case activateSession
        /// Give it back, telling other apps they may play again.
        case deactivateSession
        /// A page's sound took the session: forget it without deactivating it (that would stop
        /// the page), and let go of the lock screen's commands (the page's player has them now).
        case releaseSession
        /// Speak from sentence `from` at `speed` (whatever was speaking stops first).
        case speak(from: Int, speed: Double)
        /// Stop the voice where it is; playing again starts that sentence over.
        case silence
        /// The lock screen's Now Playing, and Plain's own control, show the current state.
        case publish
        /// Nothing about the page is left on the lock screen; the remote commands go.
        case clearNowPlaying
    }

    public private(set) var phase = Phase.idle
    public private(set) var script: ListenScript?
    /// The sentence being spoken, or the one playing starts from.
    public private(set) var index = 0
    public private(set) var speed: Double
    /// The session was taken and not yet given back (it outlives a page replaced by another).
    public private(set) var holdsSession = false
    /// A pause asked for before the first word (the user's, a call, headphones pulled): the text
    /// still arrives, and the voice then waits instead of speaking.
    public private(set) var pendingPause: PauseReason?

    public init(speed: Double = FixedChoices.listenDefaultSpeed) {
        self.speed = FixedChoices.listenSpeeds.contains(speed) ? speed : FixedChoices.listenDefaultSpeed
    }

    public var isActive: Bool { phase != .idle }
    public var isPlaying: Bool { phase == .playing || (phase == .preparing && pendingPause == nil) }

    public mutating func handle(_ event: Event) -> [Command] {
        switch event {
        case .request:
            // A second Listen (another page) replaces the first: its voice stops at once.
            let wasSpeaking = phase != .idle
            phase = .preparing
            script = nil
            index = 0
            pendingPause = nil
            return wasSpeaking ? [.silence, .publish] : [.publish]

        case let .prepared(script, at):
            guard phase == .preparing else { return [] }
            guard !script.isEmpty else { return end() }
            self.script = script
            index = script.sentences.indices.contains(at) ? at : 0
            if let pause = pendingPause {
                // Paused before the first word: nothing is taken until the user plays.
                pendingPause = nil
                phase = .paused(pause)
                return [.publish]
            }
            phase = .playing
            holdsSession = true
            return [.activateSession, .speak(from: index, speed: speed), .publish]

        case .prepareFailed:
            return phase == .preparing ? end() : []

        case let .began(sentence):
            guard phase == .playing, let script, script.sentences.indices.contains(sentence) else { return [] }
            index = sentence
            return [.publish]

        case .reachedEnd:
            guard phase == .playing else { return [] }
            return end()

        case .play:
            if phase == .preparing, pendingPause != nil {
                pendingPause = nil
                return [.publish]
            }
            guard case .paused = phase, script != nil else { return [] }
            phase = .playing
            holdsSession = true
            return [.activateSession, .speak(from: index, speed: speed), .publish]

        case .pause:
            switch phase {
            case .playing:
                phase = .paused(.user)
                return [.silence, .publish]
            case .paused(.interruption):
                // The user's pause wins over the system's later "resume".
                phase = .paused(.user)
                return [.publish]
            case .preparing:
                guard pendingPause != .user else { return [] }
                pendingPause = .user
                return [.publish]
            case .idle, .paused(.user):
                return []
            }

        case .toggle:
            switch phase {
            case .playing: return handle(.pause)
            case .paused: return handle(.play)
            case .preparing:
                guard pendingPause == nil else { pendingPause = nil; return [.publish] }
                return handle(.pause)
            case .idle: return []
            }

        case .skipForward:
            guard let script, phase == .playing || isPaused else { return [] }
            guard let next = script.nextParagraph(after: index) else {
                // Past the last paragraph there is nothing left to read.
                return phase == .playing ? end() : []
            }
            index = next
            return phase == .playing ? [.speak(from: index, speed: speed), .publish] : [.publish]

        case .skipBack:
            guard let script, phase == .playing || isPaused else { return [] }
            index = script.previousParagraph(before: index)
            return phase == .playing ? [.speak(from: index, speed: speed), .publish] : [.publish]

        case let .setSpeed(value):
            guard FixedChoices.listenSpeeds.contains(value), value != speed else { return [] }
            speed = value
            // The sentence being spoken starts over at the new pace, so the change is heard now.
            return phase == .playing ? [.speak(from: index, speed: speed), .publish] : [.publish]

        case .interruptionBegan:
            if phase == .preparing {
                guard pendingPause == nil else { return [] }
                pendingPause = .interruption
                return [.publish]
            }
            guard phase == .playing else { return [] }
            phase = .paused(.interruption)
            return [.silence, .publish]

        case let .interruptionEnded(shouldResume):
            if phase == .preparing, pendingPause == .interruption {
                pendingPause = shouldResume ? nil : .user
                return [.publish]
            }
            guard phase == .paused(.interruption) else { return [] }
            guard shouldResume else {
                phase = .paused(.user)
                return [.publish]
            }
            return handle(.play)

        case .routeLost, .pageAudioBegan:
            // A page's sound has the session now: Listen lets go of it, and takes it again on Play.
            let release: [Command] = event == .pageAudioBegan && holdsSession ? [.releaseSession] : []
            if event == .pageAudioBegan { holdsSession = false }
            switch phase {
            case .playing:
                phase = .paused(.user)
                return [.silence] + release + [.publish]
            case .preparing:
                // A replaced page's session and commands go too.
                pendingPause = .user
                return release + [.publish]
            case .paused(.interruption):
                // A pause the system made becomes the user's: it never resumes by itself now.
                phase = .paused(.user)
                return release + [.publish]
            case .paused(.user):
                return release.isEmpty ? [] : release + [.publish]
            case .idle:
                return []
            }

        case .failed, .stop:
            return phase == .idle ? [] : end()
        }
    }

    private var isPaused: Bool {
        if case .paused = phase { return true }
        return false
    }

    /// Back to nothing: the voice stops, the session goes back to other apps, the lock screen
    /// forgets the page.
    private mutating func end() -> [Command] {
        let hadSession = holdsSession
        phase = .idle
        script = nil
        index = 0
        holdsSession = false
        pendingPause = nil
        return hadSession ? [.silence, .deactivateSession, .clearNowPlaying, .publish] : [.silence, .publish]
    }
}
