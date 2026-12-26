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

    /// What an intro sounds, feels and shows now. (The ringer does not matter: the session is
    /// `.playback`, mixed with others.)
    public private(set) var sound = IntroSound() {
        didSet { if sound != oldValue { onSoundChange?(sound) } }
    }
    /// Runs on every change of `sound` (the UI tests' log).
    @ObservationIgnored public var onSoundChange: ((IntroSound) -> Void)?
    /// The player's readings, and the user's choice, which is made here.
    @ObservationIgnored private(set) var readings = IntroSound.Readings()

    /// Whether the opening's taps may play, read now: they come before the first run.
    var openingTaps: Bool {
        var now = readings
        now.readDevice()
        return IntroSound.decide(now).openingTaps
    }

    /// This launch has music: false only in isolated test runs.
    public var hasMusic: Bool { mode != .off }

    @ObservationIgnored private let mode: Mode
    @ObservationIgnored private let volume: SystemVolume
    /// Unit tests, before the first run (`SoundtrackPlayer.standIn`).
    @ObservationIgnored var standIn: SoundtrackPlayer.StandIn?
    @ObservationIgnored private let hub = SoundtrackEventHub()
    @ObservationIgnored private var messages: AsyncStream<SoundtrackPlayer.Message>.Continuation?
    @ObservationIgnored private var nextRun = 0
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    /// - Parameter mode: nil reads it from the launch: off when `FixedChoices.soundtrackEnabled`
    ///   is false and in isolated test runs, unless `-PlainSoundtrack silent` asks for the whole
    ///   engine with its output at zero (the test Macs stay quiet).
    public init(mode: Mode? = nil, volume: SystemVolume = .shared, defaults: UserDefaults = TestIsolation.defaults) {
        self.mode = mode ?? Self.launchMode(arguments: ProcessInfo.processInfo.arguments)
        self.volume = volume
        Self.forgetSavedChoices(in: defaults)
    }

    /// The music's and the haptic music's choices were saved until 2026-12-05; now neither is.
    /// Whatever an earlier build stored is deleted.
    nonisolated static let retiredKeys = ["PlainIntroMusic", "PlainIntroHapticsOff"]

    nonisolated static func forgetSavedChoices(in defaults: UserDefaults) {
        for key in retiredKeys where defaults.object(forKey: key) != nil { defaults.removeObject(forKey: key) }
    }

    // MARK: The button

    /// The music button's tap: Off to On, and any other face to Off. The button follows at once; a
    /// run on screen fades its sound and the haptic music out or in with it (or starts from bar 1
    /// where it had no sound). Held for the app's session only.
    public func toggleMusic() {
        let choice: SoundtrackMusic = IntroSound.decide(readings).button == .off || readings.isOff ? .on : .off
        readings.choice = choice
        readings.unplugged = false
        sound = IntroSound.decide(readings)
        Signposts.signposter.emitEvent(Signposts.introMusicToggle, "\(choice.rawValue, privacy: .public)")
        send(.event(.music(choice)))
    }

    /// The player's news. The choice is this side's: a tap may be on its way to the player.
    private func received(_ new: IntroSound.Readings) {
        let choice = readings.choice
        readings = new
        if new.choice != choice {
            readings.choice = choice
            readings.unplugged = false
        }
        sound = IntroSound.decide(readings)
    }

    public nonisolated static func launchMode(arguments: [String]) -> Mode {
        guard FixedChoices.soundtrackEnabled else { return .off }
        #if DEBUG
        // Debug builds: `-PlainSoundtrack off` keeps a launch that is not isolated silent (a
        // device test that needs the real app, such as real pushes, at night).
        if let index = arguments.firstIndex(of: "-PlainSoundtrack"), index + 1 < arguments.count, arguments[index + 1] == "off" {
            return .off
        }
        #endif
        guard TestIsolation.mode(for: arguments) != .off else { return .on }
        if let index = arguments.firstIndex(of: "-PlainSoundtrack"), index + 1 < arguments.count, arguments[index + 1] == "silent" {
            return .silent
        }
        return .off
    }

    /// Opens the music's files off the main thread, so the first note needs no disk. Call it
    /// once the first frame is on screen; `begin` does the same work if it was not called.
    public func prepare() {
        send(.prepare)
    }

    /// Starts a run of music on `cue`. Keep the run and end it from the exit the user takes.
    public func begin(_ cue: SoundtrackCue) -> SoundtrackRun {
        nextRun += 1
        let run = SoundtrackRun(id: nextRun, messages: mode == .off ? nil : continuation())
        guard mode != .off else { return run }
        sendConditions()
        send(.begin(run: run.id, cue: cue))
        return run
    }

    /// Whatever is sounding goes at once, a ringing end included: a link (or another command)
    /// arrived and its page is the change. Does nothing when no music was ever started.
    public func cut() {
        messages?.yield(.event(.cutAll))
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

    /// The player and its message stream, made on first use.
    private func continuation() -> AsyncStream<SoundtrackPlayer.Message>.Continuation {
        if let messages { return messages }
        let (stream, continuation) = AsyncStream.makeStream(of: SoundtrackPlayer.Message.self)
        messages = continuation
        let player = SoundtrackPlayer(silent: mode == .silent, standIn: standIn, hub: hub, inbox: continuation) { [weak self] readings in
            Task { @MainActor in self?.received(readings) }
        }
        Task.detached { await player.run(stream) }
        observeApp()
        volume.onChange = { [weak self] volume in self?.send(.event(.volume(silent: volume.isSilent))) }
        if volume.level != nil { continuation.yield(.event(.volume(silent: volume.isSilent))) }
        volume.start()
        return continuation
    }

    // MARK: What the app is doing

    private func sendConditions() {
        #if canImport(UIKit)
        send(.voiceOver(UIAccessibility.isVoiceOverRunning))
        let state = UIApplication.shared.applicationState
        send(.event(.foreground(state != .background)))
        send(.event(.active(state == .active)))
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
        observe(UIApplication.willEnterForegroundNotification) { [.look, .event(.foreground(true))] }
        observe(UIAccessibility.voiceOverStatusDidChangeNotification) { [.voiceOver(UIAccessibility.isVoiceOverRunning)] }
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
}
