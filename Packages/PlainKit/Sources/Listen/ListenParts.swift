import BrowserCore
import Foundation

// The player's three seams (docs/decisions.md, "Listen to Page"): the voice, the audio session
// and the lock screen. The app uses the system's (`SystemSpeech`, `SystemListenSession`,
// `SystemNowPlaying`); tests and UI captures use fakes, so no test ever makes a sound or touches
// the lock screen.

/// What the voice reports: only for sentences it was given in its last `speak`.
public enum ListenSpeechEvent: Sendable, Equatable {
    case began(Int)
    case reachedEnd
    case failed
}

/// The voice: speaks a script's sentences in order from one of them, one after another.
@MainActor public protocol ListenSpeaking: AnyObject {
    var onEvent: ((ListenSpeechEvent) -> Void)? { get set }
    /// Speaks `script` from sentence `index` at the voice's `rate` (`AVSpeechUtterance.rate`)
    /// in the voice `voice` (an identifier; nil: the system's own). Whatever was speaking stops.
    func speak(_ script: ListenScript, from index: Int, rate: Float, voice: String?)
    /// Stops at once. Nothing it was speaking reports after this.
    func silence()
}

/// What the audio session reports.
public enum ListenAudioEvent: Sendable, Equatable {
    case interruptionBegan
    case interruptionEnded(shouldResume: Bool)
    case routeLost
    /// The media services restarted: the voice and the session are gone.
    case reset
}

/// The audio session: spoken audio, playback, taken before the first word and given back at the
/// end. Its calls can block, so they never run on the main thread.
public protocol ListenAudioSession: AnyObject, Sendable {
    /// Called on the main thread.
    func setEventHandler(_ handler: @escaping @MainActor @Sendable (ListenAudioEvent) -> Void)
    /// The session's current claim, taken (on the main thread) when a call is queued.
    func ticket() -> Int
    /// A page's sound took the session: every call holding an older ticket does nothing, even one
    /// already on its way to the session's queue.
    func revoke()
    /// Activates unless `ticket` was revoked; false when it was, or when the session refused.
    func activate(_ ticket: Int) async -> Bool
    func deactivate(_ ticket: Int) async
}

/// What the lock screen, Control Center and AirPods show and send.
public struct ListenNowPlayingInfo: Sendable, Equatable {
    public var title: String
    public var artist: String?
    public var elapsed: Double
    public var duration: Double
    /// The speed while playing, 0 while paused.
    public var rate: Double
    public var speed: Double

    public init(title: String, artist: String?, elapsed: Double, duration: Double, rate: Double, speed: Double) {
        self.title = title
        self.artist = artist
        self.elapsed = elapsed
        self.duration = duration
        self.rate = rate
        self.speed = speed
    }
}

/// The lock screen's commands, as Plain's own control has them.
public enum ListenRemoteCommand: Sendable, Equatable {
    case play, pause, toggle, skipForward, skipBack
    case speed(Double)
}

@MainActor public protocol ListenNowPlaying: AnyObject {
    /// Called on the main thread with each command while info is shown.
    var onCommand: ((ListenRemoteCommand) -> Void)? { get set }
    func show(_ info: ListenNowPlayingInfo)
    /// Nothing about the page is left, and the commands stop answering.
    func clear()
    /// Another player (a page's sound) has the lock screen: the commands stop answering, and
    /// what it shows is left alone.
    func release()
}
