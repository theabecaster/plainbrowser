import BrowserCore
import Foundation
#if canImport(UIKit)
import UIKit
#endif
#if os(iOS)
import CoreHaptics
#endif

/// The intro's music, felt: haptics made from the soundtrack's own notes. It follows the
/// soundtrack's clock and its answer (`IntroSound`), so the music button turns both off and on
/// together, and it steps aside for Plain's UI haptics.
///
/// This is only the main actor's face of it; everything felt happens off the main thread
/// (`HapticCompanionPlayer`). A screen calls `begin` beside `Soundtrack.begin` and `end` beside
/// `SoundtrackRun.end`.
@MainActor
public final class HapticCompanion {
    public static let shared = HapticCompanion(mode: launchMode(arguments: ProcessInfo.processInfo.arguments), soundtrack: .shared, backend: nil)

    /// Off, running with a recorder instead of an engine (UI tests), on, or on with a log of every
    /// engine call.
    public enum Mode: Sendable, Equatable { case off, fake, live, liveLog }

    /// What the recorder or the engine did, one line each (`fake` and `liveLog` only).
    public var onLog: (@MainActor (String) -> Void)?

    private let mode: Mode
    private let soundtrack: Soundtrack?
    private let backend: HapticBackend?
    private var messages: AsyncStream<HapticCompanionPlayer.Message>.Continuation?
    private var forwarder: Task<Void, Never>?
    private var observers: [any NSObjectProtocol] = []
    private var isLive = false
    /// The run now: calls that name an older one do nothing.
    private var run = 0
    private var sheet = false
    private var keyboard = false

    /// - Parameters:
    ///   - soundtrack: nil: the caller feeds `receive` (tests).
    ///   - backend: nil: the recorder for `fake`, the Taptic Engine otherwise.
    init(mode: Mode, soundtrack: Soundtrack?, backend: HapticBackend?) {
        self.mode = mode
        self.soundtrack = soundtrack
        self.backend = backend
    }

    isolated deinit {
        // The player's loop ends with its stream; it stops and releases the engine.
        messages?.finish()
        forwarder?.cancel()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    /// Off in isolated test runs, unless `-PlainIntroHaptics fake` asks for a recorder in place of
    /// the engine, or `-PlainIntroHaptics live-log` for the real engine with a log.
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

    // MARK: A run of music

    /// Finds out, off the main thread, whether this device can play. Call it once the first frame
    /// is on screen.
    public func prepare() {
        send(.prepare)
    }

    /// A run of music begins: call it just before `Soundtrack.begin`.
    /// - Returns: the run's token, for `end`.
    @discardableResult
    public func begin() -> Int {
        run += 1
        guard mode != .off else { return run }
        isLive = true
        observeKeyboard()
        send(.event(.begin))
        return run
    }

    /// Call it beside `SoundtrackRun.end`, with the same ending. What plays stops at once; after a
    /// resolve one pluck lands on the ending's chord, which `.cut` retires too.
    /// - Parameter run: the token `begin` gave. An older run's end does nothing. nil: whatever run
    ///   there is.
    public func end(_ ending: SoundtrackEnding, run token: Int? = nil) {
        if let token, token != run { return }
        messages?.yield(.event(.end(ending)))
        guard isLive else { return }
        isLive = false
        (sheet, keyboard) = (false, false)
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
    }

    /// The music is quiet for a moment, so the UI haptic is felt alone. The UI haptic is never
    /// delayed for it.
    public func uiHapticPlayed() {
        messages?.yield(.event(.uiHaptic(at: HostClock.seconds(forTicks: HostClock.now))))
    }

    /// Quiet while a sheet is up over the step.
    /// - Parameter run: the token `begin` gave; an older run's sheet does nothing.
    public func setSheetUp(_ up: Bool, run token: Int? = nil) {
        if let token, token != run { return }
        guard isLive, sheet != up else { return }
        sheet = up
        send(.event(.covered(sheet || keyboard)))
    }

    // MARK: The player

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
        // The recorder stands in for a Taptic Engine only where a device has one: not on an iPad.
        if mode == .fake, UIDevice.current.userInterfaceIdiom != .phone { made.supportsHaptics = { false } }
        #endif
        let backend = backend ?? made
        let player = HapticCompanionPlayer(backend: backend, inbox: continuation)
        Task.detached { await player.run(stream) }
        if let soundtrack {
            // Straight to the player's queue: the main thread is not in the music's path.
            let events = soundtrack.events()
            forwarder = Task.detached {
                for await event in events { continuation.yield(.event(.soundtrack(event))) }
            }
        }
        return continuation
    }

    /// The keyboard plays its own key haptics, which Plain cannot observe: quiet while it is up.
    /// Only during the run: the keyboard that rises as the intro ends must not swallow the ending's
    /// pluck.
    private func observeKeyboard() {
        #if canImport(UIKit)
        guard observers.isEmpty else { return }
        func observe(_ name: Notification.Name, up: Bool) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isLive else { return }
                    self.keyboard = up
                    self.send(.event(.covered(self.sheet || up)))
                }
            })
        }
        observe(UIResponder.keyboardWillShowNotification, up: true)
        observe(UIResponder.keyboardWillHideNotification, up: false)
        #endif
    }
}
