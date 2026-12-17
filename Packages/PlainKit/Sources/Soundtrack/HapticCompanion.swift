import BrowserCore
import Foundation
import Observation
import PerfSignposts
#if canImport(UIKit)
import UIKit
#endif
#if os(iOS)
import CoreHaptics
#endif

/// The intro's music, felt (docs/research/intro-haptics.md): a haptic companion made from the
/// soundtrack's own notes. The bass is felt as short plucks, the cross-stick as light taps, each
/// slide change's figure as four rising taps. It follows the soundtrack's clock and its glyph:
/// the music glyph turns the music and the haptic music off and on together (owner,
/// 2026-12-05: one control), and it always steps aside for Plain's UI haptics.
///
/// Everything felt happens off the main thread (`HapticCompanionPlayer`); this is only the main
/// actor's face of it: whether it can play, and the calls a screen with music makes. A screen
/// calls `begin` beside `Soundtrack.begin` and `end` beside `SoundtrackRun.end`.
///
/// Nothing here runs unless a screen with music shows: `shared` is made on first use.
@MainActor
@Observable
public final class HapticCompanion {
    public static let shared = HapticCompanion()

    /// Off, running with a recorder instead of an engine (UI tests), on, or on with a log of
    /// every engine call (the device proofs).
    public enum Mode: Sendable, Equatable { case off, fake, live, liveLog }

    /// Whether the companion can play on this screen now. False with no Taptic Engine, in Low
    /// Power Mode, on a hot phone, while the user's own audio or a page's sound plays, after the
    /// engine failed, and outside a run.
    public private(set) var isAvailable = false
    /// What the recorder or the engine did, one line each (`fake` and `liveLog` only).
    @ObservationIgnored public var onLog: (@MainActor (String) -> Void)?

    @ObservationIgnored private let mode: Mode
    @ObservationIgnored private let soundtrack: Soundtrack?
    @ObservationIgnored private let backend: HapticBackend?
    /// The device's output volume: at zero the haptic music stops (nothing is heard to follow).
    @ObservationIgnored private let volume: SystemVolume?
    @ObservationIgnored private var messages: AsyncStream<HapticCompanionPlayer.Message>.Continuation?
    @ObservationIgnored private var forwarder: Task<Void, Never>?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    @ObservationIgnored private var conditions = HapticCompanionRules.Conditions()
    /// A run of music is on screen (between `begin` and `end`).
    @ObservationIgnored private var isLive = false
    /// The run now: calls that name an older one do nothing.
    @ObservationIgnored private var run = 0
    /// The hardware, the score and the engine allow it (reported by the player).
    @ObservationIgnored private var canPlay = false
    @ObservationIgnored private var injected: Set<String> = []
    /// The soundtrack's audibility: the user's own audio or a page's sound keeps the run still.
    @ObservationIgnored var audibility = SoundtrackAudibility.off {
        didSet { followHearing() }
    }
    /// The volume is followed (once, at the first run).
    @ObservationIgnored private var tracksVolume = false

    /// The app's companion: its mode read from the launch, following `Soundtrack.shared`.
    public convenience init() {
        let arguments = ProcessInfo.processInfo.arguments
        self.init(mode: Self.launchMode(arguments: arguments), soundtrack: .shared, backend: nil, volume: .shared)
        #if DEBUG
        if let index = arguments.firstIndex(of: "-PlainIntroHapticsInject"), index + 1 < arguments.count {
            injected = Set(arguments[index + 1].split(separator: ",").map(String.init))
        }
        #endif
    }

    /// - Parameters:
    ///   - soundtrack: the music to follow, its clock and its glyph. nil: the caller feeds
    ///     `receive`, `audibility` and `followMusic` (tests).
    ///   - backend: nil: the recorder for `fake`, the Taptic Engine otherwise.
    ///   - volume: the device's output volume; nil: always heard (tests).
    init(mode: Mode, soundtrack: Soundtrack?, backend: HapticBackend?, volume: SystemVolume? = nil) {
        self.mode = mode
        self.soundtrack = soundtrack
        self.backend = backend
        self.volume = volume
        conditions.on = soundtrack?.music != .off
    }

    isolated deinit {
        // The player's loop ends with its stream; it stops and releases the engine.
        messages?.finish()
        forwarder?.cancel()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    /// Off when `FixedChoices.introHapticsEnabled` is false and in isolated test runs, unless
    /// `-PlainIntroHaptics fake` asks for the whole companion with a recorder in place of the
    /// engine, or `-PlainIntroHaptics live-log` for the real engine with a log (device proofs).
    public nonisolated static func launchMode(arguments: [String]) -> Mode {
        guard FixedChoices.introHapticsEnabled else { return .off }
        guard TestIsolation.mode(for: arguments) != .off else { return .live }
        guard let index = arguments.firstIndex(of: "-PlainIntroHaptics"), index + 1 < arguments.count else { return .off }
        switch arguments[index + 1] {
        case "fake": return .fake
        case "live-log": return .liveLog
        default: return .off
        }
    }

    // MARK: The glyph

    /// The music glyph's choice (`Soundtrack.music`): off fades the haptic music out with the
    /// sound (`soundtrackMuteFade`), then stops it; on brings it back in on the fade-in.
    var followsOn: Bool { conditions.on }

    func followMusic(_ music: SoundtrackMusic) {
        let on = music == .on
        guard on != conditions.on else { return }
        conditions.on = on
        if messages != nil { sendConditions() } else { refresh() }
    }

    // MARK: A run of music

    /// Finds out, off the main thread, whether this device can play, so the glyph is there with
    /// the first slide. Call it once the first frame is on screen; `begin` does the same work.
    public func prepare() {
        send(.prepare)
    }

    /// A run of music begins: call it just before `Soundtrack.begin`.
    /// - Returns: the run's token, for `end`.
    /// - Parameter profile: how strong the run may be felt.
    @discardableResult
    public func begin(profile: HapticProfile = .intro) -> Int {
        run += 1
        guard mode != .off else { return run }
        isLive = true
        observeApp()
        readConditions()
        trackVolume()
        conditions.heard = isHeard
        send(.event(.begin))
        if profile != .intro { send(.event(.profile(profile))) }
        sendConditions()
        refresh()
        return run
    }

    /// The run ended: call it beside `SoundtrackRun.end`, with the same ending. What plays stops
    /// at once; after a resolve one pluck lands on the ending's chord. `.cut` also retires that.
    /// - Parameter run: the token `begin` gave. An older run's end does nothing to the run now.
    ///   nil: whatever run there is (a link arrived, the scene went away).
    public func end(_ ending: SoundtrackEnding, run token: Int? = nil) {
        if let token, token != run { return }
        messages?.yield(.event(.end(ending)))
        guard isLive || !observers.isEmpty else { return }
        isLive = false
        conditions.sheet = false
        conditions.keyboard = false
        refresh()
        guard ending == .resolve else {
            removeObservers()
            return
        }
        // The ending's pluck still follows the glyph, Low Power and heat: the observers stay
        // until it has played.
        let ended = run
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(FixedChoices.introHapticsEndingWait + 1.5))
            guard let self, self.run == ended, !self.isLive else { return }
            self.removeObservers()
        }
    }

    private func removeObservers() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
    }

    /// A UI haptic played: the music is quiet for a moment, so the UI haptic is felt alone.
    /// (FeatureUI wires `Haptic.observe` to it; the UI haptic is never delayed for it.)
    public func uiHapticPlayed() {
        messages?.yield(.event(.uiHaptic(at: HostClock.seconds(forTicks: HostClock.now))))
    }

    /// A sheet of Plain's went up over the step, or came down: quiet while it is up.
    /// - Parameter run: the token `begin` gave; an older run's sheet does nothing to the run now.
    public func setSheetUp(_ up: Bool, run token: Int? = nil) {
        if let token, token != run { return }
        guard isLive, conditions.sheet != up else { return }
        conditions.sheet = up
        sendConditions()
    }

    // MARK: The player

    /// An event of the soundtrack's (the forwarder's, and the tests').
    func receive(_ event: SoundtrackEvent) {
        send(.event(.soundtrack(event)))
    }

    /// Everything sent so far has been handled, and what that made the player report (tests).
    func settle() async {
        guard let messages else { return }
        for _ in 0..<3 {
            await withCheckedContinuation { messages.yield(.settled($0)) }
            await Task.yield()
        }
    }

    private func send(_ message: HapticCompanionPlayer.Message) {
        guard mode != .off else { return }
        continuation().yield(message)
    }

    /// The player, its message stream and the soundtrack's events, made on first use.
    private func continuation() -> AsyncStream<HapticCompanionPlayer.Message>.Continuation {
        if let messages { return messages }
        let (stream, continuation) = AsyncStream.makeStream(of: HapticCompanionPlayer.Message.self)
        messages = continuation
        var log: (@Sendable (String) -> Void)?
        if mode == .fake || mode == .liveLog {
            log = { [weak self] line in
                Task { @MainActor in self?.onLog?(line) }
            }
        }
        var made = mode == .fake ? HapticBackend.recording(HapticRecording(log: log)) : HapticBackend.engine(log: log)
        #if canImport(UIKit)
        // The recorder stands in for a Taptic Engine only where a device has one: an iPad in a
        // UI test shows no glyph, as a real one.
        if mode == .fake, UIDevice.current.userInterfaceIdiom != .phone { made.supportsHaptics = { false } }
        #endif
        let backend = backend ?? made
        let player = HapticCompanionPlayer(backend: backend, inbox: continuation) { [weak self] canPlay in
            Task { @MainActor in
                self?.canPlay = canPlay
                self?.refresh()
            }
        }
        Task.detached { await player.run(stream) }
        if let soundtrack {
            // Straight to the player's queue: the main thread is not in the music's path.
            let events = soundtrack.events()
            forwarder = Task.detached {
                for await event in events { continuation.yield(.event(.soundtrack(event))) }
            }
            trackAudibility(of: soundtrack)
            trackMusic(of: soundtrack)
        }
        return continuation
    }

    // MARK: Heard

    /// The music can be heard: the device's volume is above zero and the sound is not lost.
    /// (The user's own audio and a page's sound stop the run itself.)
    private var isHeard: Bool {
        if let volume, !volume.isAudible { return false }
        return audibility != .silent(.routeLost) && audibility != .silent(.failed)
    }

    private func followHearing() {
        let heard = isHeard
        if heard != conditions.heard {
            conditions.heard = heard
            if messages != nil {
                sendConditions()
                return
            }
        }
        refresh()
    }

    private func trackVolume() {
        guard let volume, !tracksVolume else { return }
        tracksVolume = true
        volume.start()
        followVolume(volume)
    }

    private func followVolume(_ volume: SystemVolume) {
        withObservationTracking {
            _ = volume.isAudible
        } onChange: { [weak self, weak volume] in
            Task { @MainActor in
                guard let self, let volume else { return }
                self.followVolume(volume)
            }
        }
        followHearing()
    }

    private func trackMusic(of soundtrack: Soundtrack) {
        let music = withObservationTracking {
            soundtrack.music
        } onChange: { [weak self, weak soundtrack] in
            Task { @MainActor in
                guard let self, let soundtrack else { return }
                self.trackMusic(of: soundtrack)
            }
        }
        followMusic(music)
    }

    private func trackAudibility(of soundtrack: Soundtrack) {
        audibility = withObservationTracking {
            soundtrack.audibility
        } onChange: { [weak self, weak soundtrack] in
            Task { @MainActor in
                guard let self, let soundtrack else { return }
                self.trackAudibility(of: soundtrack)
            }
        }
    }

    private func refresh() {
        let silentForTheRun = audibility == .silent(.otherAudio) || audibility == .silent(.pageAudio)
        let available = mode != .off && isLive && canPlay && !silentForTheRun
            && !(FixedChoices.introHapticsOffInLowPower && conditions.lowPower)
            && !(FixedChoices.introHapticsOffAtSeriousThermal && conditions.hot)
        if available != isAvailable { isAvailable = available }
    }

    // MARK: What the device is doing

    private func sendConditions() {
        send(.event(.conditions(conditions)))
        refresh()
    }

    private func readConditions() {
        let process = ProcessInfo.processInfo
        conditions.lowPower = process.isLowPowerModeEnabled || injected.contains("lowPower")
        conditions.hot = process.thermalState == .serious || process.thermalState == .critical || injected.contains("serious")
    }

    private func observeApp() {
        guard observers.isEmpty else { return }
        func observe(_ name: Notification.Name, _ change: @escaping @MainActor (HapticCompanion) -> Void) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    change(self)
                    self.sendConditions()
                }
            })
        }
        observe(.NSProcessInfoPowerStateDidChange) { $0.readConditions() }
        observe(ProcessInfo.thermalStateDidChangeNotification) { $0.readConditions() }
        #if canImport(UIKit)
        // The keyboard plays its own key haptics, which Plain cannot observe: quiet while it is up.
        // Only during the run: the keyboard that rises as the intro ends (the search field's) is
        // not being typed on yet, and must not swallow the ending's pluck.
        observe(UIResponder.keyboardWillShowNotification) { if $0.isLive { $0.conditions.keyboard = true } }
        observe(UIResponder.keyboardWillHideNotification) { if $0.isLive { $0.conditions.keyboard = false } }
        #endif
    }
}
