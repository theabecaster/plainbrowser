import BrowserCore
import Foundation
import Observation
import PerfSignposts
#if canImport(UIKit)
import UIKit
#endif

/// The intro's background music (docs/research/intro-sound.md): a quiet bossa loop played by five
/// stems in sync. A screen begins a run, moves it to a cue on each slide and ends it; the music
/// follows the UI and the UI never waits for it. Everything audible happens off the main thread
/// (`SoundtrackPlayer`); this is only the main actor's face of it.
///
/// Nothing here runs unless a screen with music shows: `shared` is made on first use.
@MainActor
@Observable
public final class Soundtrack {
    public static let shared = Soundtrack()

    /// Off, running with no sound (UI tests), or on.
    public enum Mode: Sendable { case off, silent, on }

    /// Whether sound is coming out, and if not, why. (The Silent switch is not in it: iOS mutes
    /// ambient audio itself and tells the app nothing.)
    public private(set) var audibility = SoundtrackAudibility.off {
        didSet { if audibility != oldValue { onAudibilityChange?(audibility) } }
    }
    /// Runs on every change of `audibility` (the UI tests' log).
    @ObservationIgnored public var onAudibilityChange: ((SoundtrackAudibility) -> Void)?
    /// The one saved choice (owner, 2026-12-05): every glyph (onboarding, update intros,
    /// Passport) and Settings > Music > Sound change it, and it survives restarts.
    public private(set) var music: SoundtrackMusic

    /// Whether the music glyph shows: a run is on screen and the glyph can change what is heard.
    /// Not while the user's own audio or a page's sound has the run (it stays silent whatever
    /// the glyph says), nor once the sound is gone for the run (a failed engine, headphones
    /// pulled). Hidden then, never dimmed.
    public var canChooseMusic: Bool { Self.canChooseMusic(audibility) }

    nonisolated static func canChooseMusic(_ audibility: SoundtrackAudibility) -> Bool {
        switch audibility {
        case .off, .silent(.otherAudio), .silent(.pageAudio), .silent(.failed), .silent(.routeLost): false
        case .playing, .silent(_): true
        }
    }

    @ObservationIgnored private let mode: Mode
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let hub = SoundtrackEventHub()
    @ObservationIgnored private var messages: AsyncStream<SoundtrackPlayer.Message>.Continuation?
    @ObservationIgnored private var nextRun = 0
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    /// - Parameter mode: nil reads it from the launch: off when `FixedChoices.soundtrackEnabled`
    ///   is false and in isolated test runs, unless `-PlainSoundtrack silent` asks for the whole
    ///   engine with its output at zero (the test Macs stay quiet).
    public init(mode: Mode? = nil, defaults: UserDefaults = TestIsolation.defaults) {
        self.mode = mode ?? Self.launchMode(arguments: ProcessInfo.processInfo.arguments)
        self.defaults = defaults
        music = defaults.string(forKey: FixedChoices.soundtrackMusicKey).flatMap(SoundtrackMusic.init(rawValue:)) ?? .automatic
    }

    // MARK: The glyph

    /// The glyph's tap: Automatic or On to Off, Off to On (`SoundtrackMusic.next`).
    public func cycleMusic() {
        setMusic(music.next)
    }

    /// Sets and saves the choice (a glyph or Settings). A run on screen follows at once: Off
    /// fades the sound out and On fades it in (or starts it from bar 1 when the run had no
    /// sound), the clock and the haptic music running on.
    public func setMusic(_ music: SoundtrackMusic) {
        guard music != self.music else { return }
        self.music = music
        if music == .automatic {
            defaults.removeObject(forKey: FixedChoices.soundtrackMusicKey)
        } else {
            defaults.set(music.rawValue, forKey: FixedChoices.soundtrackMusicKey)
        }
        Signposts.signposter.emitEvent(Signposts.introMusicToggle, "\(music.rawValue, privacy: .public)")
        sendIfRunning(.event(.music(music)))
    }

    public nonisolated static func launchMode(arguments: [String]) -> Mode {
        guard FixedChoices.soundtrackEnabled else { return .off }
        guard TestIsolation.mode(for: arguments) != .off else { return .on }
        if let index = arguments.firstIndex(of: "-PlainSoundtrack"), index + 1 < arguments.count, arguments[index + 1] == "silent" {
            return .silent
        }
        return .off
    }

    /// Opens the music's files off the main thread, so the first note needs no disk. Call it
    /// once the first frame is on screen; `begin` does the same work if it was not called.
    public func prepare() {
        send(.prepare(owner: 0))
    }

    /// The same for a visit that may never play (a lobby dwell): `owner` is the visit's own
    /// number (not 0). Pair it with `releasePrepared` when the visit ends with no run.
    public func prepare(owner: Int) {
        send(.prepare(owner: owner))
    }

    /// `owner`'s visit ended with no run: the files close unless someone else needs them, so
    /// repeated short visits hold nothing. A run that began owns the files instead.
    public func releasePrepared(owner: Int) {
        sendIfRunning(.releasePrepared(owner: owner))
    }

    /// Starts a run of music on `cue`. Keep the run and end it from the exit the user takes.
    /// - Parameter pageAudioPlaying: a page is playing sound (it owns the audio session): the
    ///   run stays silent and touches nothing.
    public func begin(_ cue: SoundtrackCue, pageAudioPlaying: Bool = false) -> SoundtrackRun {
        nextRun += 1
        let run = SoundtrackRun(id: nextRun, messages: mode == .off ? nil : continuation())
        guard mode != .off else { return run }
        sendConditions()
        send(.begin(run: run.id, cue: cue, pageAudio: pageAudioPlaying))
        return run
    }

    /// A tab in any window started to play sound: the session is the page's now. The run goes
    /// silent and changes nothing from here on. (The web engine's `PageAudio.began` calls it.)
    public func pageAudioBegan() {
        sendIfRunning(.event(.pageAudioBegan))
    }

    /// Whatever is sounding goes at once, a ringing end included: a link (or another command)
    /// arrived and its page is the change. Does nothing when no music was ever started.
    public func cut() {
        sendIfRunning(.event(.cutAll))
    }

    isolated deinit {
        // The player's loop ends with its stream; it cuts what sounds and stops listening.
        messages?.finish()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    /// The clock and every transition, for a follower (`SoundtrackEvent`).
    public func events() -> AsyncStream<SoundtrackEvent> {
        hub.stream()
    }

    // MARK: The player

    private func send(_ message: SoundtrackPlayer.Message) {
        guard mode != .off else { return }
        continuation().yield(message)
    }

    /// Only to a player that exists: these never make one.
    private func sendIfRunning(_ message: SoundtrackPlayer.Message) {
        messages?.yield(message)
    }

    /// The player and its message stream, made on first use.
    private func continuation() -> AsyncStream<SoundtrackPlayer.Message>.Continuation {
        if let messages { return messages }
        let (stream, continuation) = AsyncStream.makeStream(of: SoundtrackPlayer.Message.self)
        messages = continuation
        let player = SoundtrackPlayer(silent: mode == .silent, hub: hub, inbox: continuation) { [weak self] audibility in
            Task { @MainActor in self?.audibility = audibility }
        }
        Task.detached { await player.run(stream) }
        observeApp()
        return continuation
    }

    // MARK: What the app is doing

    private func sendConditions() {
        send(.event(.music(music)))
        #if canImport(UIKit)
        let state = UIApplication.shared.applicationState
        send(.event(.foreground(state != .background)))
        send(.event(.active(state == .active)))
        send(.event(.voiceOver(FixedChoices.soundtrackSilentUnderVoiceOver && UIAccessibility.isVoiceOverRunning)))
        #endif
    }

    private func observeApp() {
        #if canImport(UIKit)
        func observe(_ name: Notification.Name, _ messages: @escaping @MainActor () -> [SoundtrackPlayer.Message]) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { for message in messages() { self?.send(message) } }
            })
        }
        observe(UIApplication.didBecomeActiveNotification) { [.event(.active(true))] }
        observe(UIApplication.willResignActiveNotification) { [.event(.active(false))] }
        observe(UIApplication.didEnterBackgroundNotification) { [.event(.foreground(false))] }
        // Their audio may have started or stopped while Plain was away.
        observe(UIApplication.willEnterForegroundNotification) { [.recheckOtherAudio, .event(.foreground(true))] }
        observe(PageAudio.began) { [.event(.pageAudioBegan)] }
        observe(UIAccessibility.voiceOverStatusDidChangeNotification) {
            [.event(.voiceOver(FixedChoices.soundtrackSilentUnderVoiceOver && UIAccessibility.isVoiceOverRunning))]
        }
        #endif
    }
}

/// One presentation's music (the intro, an update intro, one Passport sign-up). Made by
/// `Soundtrack.begin`.
///
/// End it once, from the exit taken: `.resolve` or `.fade` for the user's own exits, `.cut` for a
/// link arriving or the scene going away. After a resolve or a fade the ring-out belongs to the
/// soundtrack, so the screen may go away at once; only a `.cut` (or a new run) silences it early.
/// A run released without being ended is cut.
@MainActor
public final class SoundtrackRun {
    let id: Int
    private let messages: AsyncStream<SoundtrackPlayer.Message>.Continuation?

    init(id: Int, messages: AsyncStream<SoundtrackPlayer.Message>.Continuation?) {
        self.id = id
        self.messages = messages
    }

    deinit {
        messages?.yield(.event(.released(run: id)))
    }

    /// A slide change: the mix moves at once and a short figure lands on the next eighth note.
    /// A scene holds until the next move.
    public func move(to cue: SoundtrackCue) {
        messages?.yield(.event(.move(run: id, cue: cue)))
    }

    public func accent(_ accent: SoundtrackAccent) {
        messages?.yield(.event(.accent(run: id, accent)))
    }

    public func end(_ ending: SoundtrackEnding) {
        messages?.yield(.event(.end(run: id, ending)))
    }

    /// Silent over `fade` seconds with the clock running on (a place left for a page, the
    /// keyboard up): `rejoin` brings the same music back where it has got to.
    public func hold(fade: TimeInterval) {
        messages?.yield(.event(.hold(run: id, true, fade: fade)))
    }

    public func rejoin(fade: TimeInterval) {
        messages?.yield(.event(.hold(run: id, false, fade: fade)))
    }
}
